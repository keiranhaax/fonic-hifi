//
//  SearchView.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import Combine
import OSLog
import SwiftData
import SwiftUI

enum StandardSearchFailure: Equatable {
    case serviceUnavailable(query: String)
    case requestFailed(query: String)

    var query: String {
        switch self {
        case let .serviceUnavailable(query), let .requestFailed(query):
            query
        }
    }

    var title: String {
        switch self {
        case .serviceUnavailable:
            "Search Unavailable"
        case .requestFailed:
            "Search Failed"
        }
    }

    var message: String {
        switch self {
        case .serviceUnavailable:
            "Your library isn't available to search right now. Try again."
        case .requestFailed:
            "Fonic HiFi couldn't search your library. Try again."
        }
    }
}

struct StandardSearchPresentationState: Equatable {
    private(set) var failure: StandardSearchFailure?

    mutating func beginSearch() {
        failure = nil
    }

    mutating func recordUnavailable(query: String) {
        failure = .serviceUnavailable(query: query)
    }

    mutating func recordFailure(query: String) {
        failure = .requestFailed(query: query)
    }

    mutating func recordSuccess() {
        failure = nil
    }
}

/// Main search interface for Fonic HiFi
@MainActor
struct SearchView: View {
    @Binding var searchText: String
    @EnvironmentObject private var audioService: AudioEngineFacade
    @Environment(\.dataManager) private var dataManager
    @Environment(\.artworkService) private var artworkService
    @Environment(\.performanceMonitor) private var performanceMonitor
    @StateObject private var viewModel: LibraryViewModel
    @State private var searchTask: Task<Void, Never>?
    @State private var pageTasks: [LibraryViewModel.Section: Task<Void, Never>] = [:]
    @State private var isSearching = false
    @State private var standardSearchPresentation = StandardSearchPresentationState()
    @State private var recentSearches: [RecentSearchData] = []
    @State private var selectedAlbum: Album?
    @State private var selectedArtist: Artist?
    @State private var selectedPlaylist: Playlist?
    @State private var collectionUnavailable = false
    @State private var observedLibraryRevision: UInt64?
    @State private var isVisible = false

    private let logger = Log.logger(.search)

    init(searchText: Binding<String>, viewModel: LibraryViewModel) {
        _searchText = searchText
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    private var searchResults: SearchResults {
        SearchResults(tracks: viewModel.tracks, albums: viewModel.albums, artists: viewModel.artists, playlists: viewModel.playlists)
    }

    var body: some View {
        Group {
            if searchText.isEmpty {
                if recentSearches.isEmpty {
                    ContentUnavailableView(
                        "Search your library",
                        systemImage: "magnifyingglass",
                        description: Text("Find tracks, albums, artists, and playlists")
                    )
                } else {
                    RecentSearchesView(
                        recentSearches: recentSearches,
                        onSelectSearch: { query in
                            searchText = query
                        },
                        onClearSearches: {
                            Task {
                                try? await dataManager?.clearRecentSearches()
                                recentSearches = []
                            }
                        }
                    )
                }
            } else if let standardSearchFailure = standardSearchPresentation.failure, searchResults.isEmpty {
                StandardSearchFailureView(failure: standardSearchFailure) {
                    scheduleSearch(standardSearchFailure.query)
                }
            } else if searchResults.isEmpty, !isSearching {
                ContentUnavailableView.search(text: searchText)
            } else if !searchResults.isEmpty {
                // Show search results
                SearchResultsListView(
                    viewModel: viewModel,
                    onTrackSelected: playTrackResults,
                    onAlbumSelected: { album in
                        openCollection(fetch: { try dataManager?.album(id: album.id) }, selection: $selectedAlbum)
                    },
                    onArtistSelected: { artist in
                        openCollection(fetch: { try dataManager?.artist(id: artist.id) }, selection: $selectedArtist)
                    },
                    onPlaylistSelected: { playlist in
                        openCollection(fetch: { try dataManager?.playlist(id: playlist.id) }, selection: $selectedPlaylist)
                    },
                    onLoadMore: loadMore,
                    failure: standardSearchPresentation.failure,
                    onRetry: { scheduleSearch(searchText) }
                )
            } else {
                // Show loading state
                ProgressView("Searching...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Search")
        .toolbarTitleDisplayMode(.inlineLarge)
        .onChange(of: searchText) { _, newValue in
            scheduleSearch(newValue)
        }
        .onReceive(libraryRevisionPublisher) { revision in
            guard isVisible, observedLibraryRevision != revision else { return }
            observedLibraryRevision = revision
            if !searchText.isEmpty { scheduleSearch(searchText) }
        }
        .sheet(item: $selectedAlbum) { album in
            AlbumSheetView(album: album, onPlay: playAlbum, onShuffle: shuffleAlbum)
        }
        .sheet(item: $selectedArtist) { artist in
            ArtistDetailView(artist: artist, onTrackTap: playTrack, onPlay: playAlbum, onShuffle: shuffleAlbum)
        }
        .sheet(item: $selectedPlaylist) { playlist in
            NavigationStack {
                PlaylistDetailView(playlist: playlist, showsDismissButton: true)
            }
        }
        .alert("Collection Unavailable", isPresented: $collectionUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This item could not be opened. Refresh your search and try again.")
        }
        .task {
            isVisible = true
            let revision = dataManager?.libraryRevision
            let libraryChanged = observedLibraryRevision != revision
            observedLibraryRevision = revision
            // Load recent searches on appear
            await loadRecentSearches()
            guard !Task.isCancelled else { return }
            if !searchText.isEmpty, searchResults.isEmpty || isSearching || libraryChanged { scheduleSearch(searchText) }
        }
        .onDisappear {
            isVisible = false
            searchTask?.cancel()
            searchTask = nil
            cancelPageTasks()
            for section in LibraryViewModel.Section.allCases { viewModel.cancelRequest(for: section) }
        }
    }

    private var libraryRevisionPublisher: AnyPublisher<UInt64, Never> {
        guard let dataManager else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return dataManager.$libraryRevision.eraseToAnyPublisher()
    }

    private func scheduleSearch(_ query: String) {
        searchTask?.cancel()
        cancelPageTasks()
        viewModel.clearSearch()
        standardSearchPresentation.beginSearch()
        if query.isEmpty {
            isSearching = false
            // Refresh so searches recorded this session appear immediately.
            searchTask = Task {
                await loadRecentSearches()
            }
            return
        }

        isSearching = true
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await performSearch(query)
        }
    }

    private func performSearch(_ query: String) async {
        guard let dataManager else {
            guard query == searchText else { return }
            standardSearchPresentation.recordUnavailable(query: query)
            isSearching = false
            return
        }

        let start = ContinuousClock.now
        await viewModel.search(query)
        guard !Task.isCancelled, query == searchText else { return }
        isSearching = false
        if viewModel.lastError != nil {
            standardSearchPresentation.recordFailure(query: query)
            return
        }
        standardSearchPresentation.recordSuccess()
        let elapsed = start.duration(to: .now).components
        await performanceMonitor?.recordSearchLatency(
            Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
            resultCount: searchResults.totalCount
        )
        guard !Task.isCancelled, query == searchText else { return }
        if searchResults.totalCount > 0 { try? await dataManager.addRecentSearch(query) }
    }

    private func loadMore(_ section: LibraryViewModel.Section) {
        let query = searchText
        pageTasks[section]?.cancel()
        pageTasks[section] = Task {
            await viewModel.loadNextPageIfNeeded(section: section, currentItemIndex: .max, query: query)
            guard !Task.isCancelled, query == searchText else { return }
            if viewModel.lastError != nil { standardSearchPresentation.recordFailure(query: query) }
        }
    }

    private func cancelPageTasks() {
        for task in pageTasks.values { task.cancel() }
        pageTasks.removeAll()
    }

    private func loadRecentSearches() async {
        guard let dataManager else { return }
        do {
            recentSearches = try await dataManager.getRecentSearches()
        } catch {
            logger.error("Failed to load recent searches: \(error.localizedDescription, privacy: .private)")
            recentSearches = []
        }
    }

    private func openCollection<Item>(fetch: () throws -> Item?, selection: Binding<Item?>) {
        do {
            guard let item = try fetch() else {
                collectionUnavailable = true
                return
            }
            selection.wrappedValue = item
        } catch {
            logger.error("Search collection could not be opened: \(error.localizedDescription, privacy: .private)")
            collectionUnavailable = true
        }
    }

    /// "Play" entry points always play in collection order.
    private func playAlbum(_ tracks: [Track], startIndex: Int) {
        guard tracks.indices.contains(startIndex) else { return }
        playCollection(tracks, startIndex: startIndex, shuffled: false)
    }

    /// "Shuffle" starts the shuffled traversal at the chosen track.
    private func shuffleAlbum(_ tracks: [Track]) {
        guard let startIndex = tracks.indices.randomElement() else { return }
        playCollection(tracks, startIndex: startIndex, shuffled: true)
    }

    /// The facade replaces the queue only once the chosen track has started.
    /// Playback stays in Search; the mini player shows the new track.
    private func playCollection(_ tracks: [Track], startIndex: Int, shuffled: Bool) {
        Task {
            do {
                try await audioService.playCollection(tracks, startIndex: startIndex, shuffled: shuffled)
            } catch is CancellationError {
                return
            } catch {
                logger.error("Search collection playback failed: \(error.localizedDescription, privacy: .private)")
                audioService.reportPlaybackControlError(error)
            }
        }
    }

    /// A track result plays the loaded results from that row, keeping the
    /// listener's shuffle choice, so the rest of the list follows it.
    private func playTrackResults(from index: Int) {
        let results = viewModel.tracks
        guard results.indices.contains(index) else { return }
        let shuffled = audioService.queueManager.shuffleMode.isActive
        Task {
            let artwork = await artworkService?.artwork(for: results[index].id)
            guard let collection = TrackEntityCollectionPlayback.playableCollection(
                results,
                startIndex: index,
                startArtwork: artwork
            ) else {
                logger.info("Unavailable track selection ignored")
                return
            }
            do {
                try await audioService.playCollection(collection, startIndex: index, shuffled: shuffled)
            } catch is CancellationError {
                return
            } catch {
                logger.error("Search track playback failed: \(error.localizedDescription, privacy: .private)")
                audioService.reportPlaybackControlError(error)
            }
        }
    }

    private func playTrack(_ track: Track) {
        Task {
            do {
                try await audioService.play(track: track)
            } catch is CancellationError {
                // A newer playback request superseded this one.
                return
            } catch {
                logger.error("Search track playback failed: \(error.localizedDescription, privacy: .private)")
                audioService.reportPlaybackControlError(error)
            }
        }
    }
}

private struct StandardSearchFailureView: View {
    let failure: StandardSearchFailure
    let onRetry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(failure.title, systemImage: "exclamationmark.magnifyingglass")
        } description: {
            Text(failure.message)
        } actions: {
            Button("Try Again", action: onRetry)
                .buttonStyle(.borderedProminent)
        }
        .accessibilityIdentifier("StandardSearchError")
    }
}

// MARK: - Search Results List View

private struct SearchResultsListView: View {
    @ObservedObject var viewModel: LibraryViewModel
    let onTrackSelected: (Int) -> Void
    let onAlbumSelected: (AlbumEntity) -> Void
    let onArtistSelected: (ArtistEntity) -> Void
    let onPlaylistSelected: (PlaylistEntity) -> Void
    let onLoadMore: (LibraryViewModel.Section) -> Void
    let failure: StandardSearchFailure?
    let onRetry: () -> Void

    var body: some View {
        List {
            // Tracks section
            if !viewModel.tracks.isEmpty {
                Section("Tracks") {
                    ForEach(Array(viewModel.tracks.enumerated()), id: \.element.id) { index, track in
                        TrackRowView(track: track) { onTrackSelected(index) }
                    }
                    loadMore(.tracks, title: "Load more tracks")
                }
            }

            // Albums section
            if !viewModel.albums.isEmpty {
                Section("Albums") {
                    ForEach(viewModel.albums) { album in
                        Button { onAlbumSelected(album) } label: {
                            AlbumRowView(album: album)
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Open album \(album.title) by \(album.albumArtist)")
                    }
                    loadMore(.albums, title: "Load more albums")
                }
            }

            // Artists section
            if !viewModel.artists.isEmpty {
                Section("Artists") {
                    ForEach(viewModel.artists) { artist in
                        Button { onArtistSelected(artist) } label: {
                            SearchArtistRow(artist: artist)
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Open artist \(artist.name)")
                    }
                    loadMore(.artists, title: "Load more artists")
                }
            }

            // Playlists section
            if !viewModel.playlists.isEmpty {
                Section("Playlists") {
                    ForEach(viewModel.playlists) { playlist in
                        Button { onPlaylistSelected(playlist) } label: {
                            PlaylistSearchRowView(playlist: playlist)
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Open playlist \(playlist.name)")
                    }
                    loadMore(.playlists, title: "Load more playlists")
                }
            }

            if let failure {
                Section {
                    Text(failure.message)
                    Button("Try Again", action: onRetry)
                        .frame(minHeight: 44)
                }
            } else if LibraryViewModel.Section.allCases.contains(where: { viewModel.loadPhase(for: $0) == .initial }) {
                ProgressView("Searching…")
            }
        }
        .listStyle(.plain)
    }

    @ViewBuilder
    private func loadMore(_ section: LibraryViewModel.Section, title: LocalizedStringKey) -> some View {
        if viewModel.loadPhase(for: section) == .pagination {
            ProgressView("Loading more results…")
        } else if viewModel.hasMoreResults(in: section) {
            Button(title) { onLoadMore(section) }
                .frame(minHeight: 44)
                .accessibilityIdentifier("SearchLoadMore-\(section)")
        }
    }
}

// MARK: - Supporting Row Views

private struct AlbumRowView: View {
    let album: AlbumEntity

    var body: some View {
        HStack(spacing: 12) {
            LazyArtworkView(albumId: album.id, size: 50, cornerRadius: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.body)
                Text(album.albumArtist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

private struct SearchArtistRow: View {
    let artist: ArtistEntity

    var body: some View {
        HStack(spacing: 12) {
            LazyArtworkView(artistId: artist.id, size: 50, cornerRadius: 25)

            Text(artist.name)
                .font(.body)
            Spacer()
        }
    }
}

private struct PlaylistSearchRowView: View {
    let playlist: PlaylistEntity
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: playlist.systemIcon ?? "music.note.list")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 40, height: 40)
                .background(.tint.opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                    .font(.body)
                Text(verbatim: LocalizedFormatters.trackCount(playlist.trackCount, locale: locale))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

// MARK: - Recent Searches View

private struct RecentSearchesView: View {
    let recentSearches: [RecentSearchData]
    let onSelectSearch: (String) -> Void
    let onClearSearches: () -> Void

    var body: some View {
        List {
            Section {
                ForEach(recentSearches) { search in
                    Button {
                        onSelectSearch(search.query)
                    } label: {
                        HStack {
                            Image(systemName: "clock")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(search.query)
                            Spacer()
                        }
                    }
                    .foregroundStyle(.primary)
                }
            } header: {
                HStack {
                    Text("Recent Searches")
                    Spacer()
                    Button("Clear") {
                        onClearSearches()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("ClearRecentSearches")
                }
            }
        }
        .listStyle(.plain)
    }
}
