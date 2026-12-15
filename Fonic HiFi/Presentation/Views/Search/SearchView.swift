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
            String(localized: "Search Unavailable", comment: "Search failure title when the library cannot be reached")
        case .requestFailed:
            String(localized: "Search Failed", comment: "Search failure title when the query failed")
        }
    }

    var message: String {
        switch self {
        case .serviceUnavailable:
            String(
                localized: "Your library isn't available to search right now. Try again.",
                comment: "Search failure message when the library cannot be reached"
            )
        case .requestFailed:
            String(localized: "Fonic HiFi couldn't search your library. Try again.", comment: "Search failure message")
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewModel: LibraryViewModel
    @State private var searchTask: Task<Void, Never>?
    @State private var pageTasks: [LibraryViewModel.Section: Task<Void, Never>] = [:]
    @State private var isSearching = false
    @State private var standardSearchPresentation = StandardSearchPresentationState()
    @State private var recentSearches: [RecentSearchData] = []
    @Namespace private var albumZoomNamespace
    @State private var selectedAlbum: Album?
    @State private var selectedArtist: Artist?
    @State private var selectedPlaylist: PlaylistEntity?
    @State private var trackRequest: Task<Void, Never>?
    @State private var collectionUnavailable = false
    @State private var recentSearchesClearFailed = false
    @State private var observedLibraryRevision: UInt64?
    @State private var isVisible = false
    /// The last finished search, kept on screen while the next one runs so
    /// typing never blanks the list.
    @State private var heldResults: HeldSearchResults?
    /// A submitted query whose search had not finished; it becomes a recent
    /// search once its results arrive.
    @State private var pendingRecentQuery: String?

    private let logger = Log.logger(.search)

    init(searchText: Binding<String>, viewModel: LibraryViewModel) {
        _searchText = searchText
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    private var searchResults: SearchResults {
        SearchResults(tracks: viewModel.tracks, albums: viewModel.albums, artists: viewModel.artists, playlists: viewModel.playlists)
    }

    /// Live results, or the previous ones while a newer search is running.
    private var displayedResults: HeldSearchResults {
        HeldSearchResults.displayed(
            live: searchResults,
            liveQueries: loadedQueries,
            held: heldResults,
            isSearching: isSearching
        )
    }

    /// The query each section's current rows were loaded with.
    private var loadedQueries: [LibraryViewModel.Section: String] {
        var queries: [LibraryViewModel.Section: String] = [:]
        for section in LibraryViewModel.Section.allCases {
            queries[section] = viewModel.query(for: section)
        }
        return queries
    }

    /// Which of the screen's states is showing. A change from one to another fades.
    private enum ContentState: Equatable {
        case prompt, recents, failure, noResults, results, searching
    }

    /// Mirrors the branches of `body`.
    private var contentState: ContentState {
        if searchText.isEmpty { return recentSearches.isEmpty ? .prompt : .recents }
        let hasResults = !displayedResults.results.isEmpty
        if standardSearchPresentation.failure != nil, !hasResults { return .failure }
        if !hasResults, !isSearching { return .noResults }
        return hasResults ? .results : .searching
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
                    .transition(.opacity)
                } else {
                    RecentSearchesView(
                        recentSearches: recentSearches,
                        canClear: dataManager?.mutationPolicy == .normal,
                        onSelectSearch: { query in
                            searchText = query
                        },
                        onClearSearches: {
                            Task { await clearRecentSearches() }
                        }
                    )
                    .transition(.opacity)
                }
            } else if let standardSearchFailure = standardSearchPresentation.failure, displayedResults.results.isEmpty {
                StandardSearchFailureView(failure: standardSearchFailure) {
                    scheduleSearch(standardSearchFailure.query)
                }
                .transition(.opacity)
            } else if displayedResults.results.isEmpty, !isSearching {
                ContentUnavailableView.search(text: searchText)
                    .transition(.opacity)
            } else if !displayedResults.results.isEmpty {
                // Show search results
                let displayed = displayedResults
                let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                SearchResultsListView(
                    viewModel: viewModel,
                    results: displayed.results,
                    isRefreshing: displayed.isHeld || (isSearching && displayed.queries.values.contains { $0 != query }),
                    onTrackSelected: { track in
                        guard let query = displayed.query(for: .tracks) else { return }
                        recordRecentSearch(query)
                        playTrackResults(from: track.id, query: query)
                    },
                    albumZoomNamespace: albumZoomNamespace,
                    onAlbumSelected: { album in
                        recordRecentSearch(displayed.query(for: .albums))
                        openCollection(fetch: { try dataManager?.album(id: album.id) }, selection: $selectedAlbum)
                    },
                    onArtistSelected: { artist in
                        recordRecentSearch(displayed.query(for: .artists))
                        openCollection(fetch: { try dataManager?.artist(id: artist.id) }, selection: $selectedArtist)
                    },
                    onPlaylistSelected: { playlist in
                        recordRecentSearch(displayed.query(for: .playlists))
                        selectedPlaylist = playlist
                    },
                    onLoadMore: loadMore,
                    failure: standardSearchPresentation.failure,
                    onRetry: { scheduleSearch(searchText) }
                )
                .transition(.opacity)
            } else {
                // Show loading state
                ProgressView("Searching…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            }
        }
        .animation(
            reduceMotion ? nil : .easeOut(duration: DesignTokens.Animation.quickFadeDuration),
            value: contentState
        )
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
                .navigationTransition(.zoom(sourceID: album.id, in: albumZoomNamespace))
        }
        .sheet(item: $selectedArtist) { artist in
            ArtistDetailView(artist: artist, onPlay: playAlbum, onShuffle: shuffleAlbum)
        }
        .sheet(item: $selectedPlaylist) { playlist in
            NavigationStack {
                PlaylistEntityDetailView(playlist: playlist)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { selectedPlaylist = nil }
                        }
                    }
                    .trackActionsHost()
            }
            .sheetFeedback()
        }
        .alert("Collection Unavailable", isPresented: $collectionUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This item could not be opened. Refresh your search and try again.")
        }
        .alert("Couldn't Clear Recent Searches", isPresented: $recentSearchesClearFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your recent searches weren't cleared. Try again.")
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
            trackRequest?.cancel()
            searchTask?.cancel()
            searchTask = nil
            cancelPageTasks()
            for section in LibraryViewModel.Section.allCases { viewModel.cancelRequest(for: section) }
        }
        // Outermost, as when the root view applied it, so the sheets above stay
        // inside the searchable content.
        .searchable(text: $searchText, placement: .toolbar, prompt: Text("Search Library"))
        // Recents hold what the listener searched for, not every typing pause.
        // The submit action has to wrap the searchable modifier to receive it.
        .onSubmit(of: .search) {
            recordRecentSearchWhenFinished(searchText)
        }
    }

    private var libraryRevisionPublisher: AnyPublisher<UInt64, Never> {
        guard let dataManager else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return dataManager.$libraryRevision.eraseToAnyPublisher()
    }

    private func scheduleSearch(_ query: String) {
        trackRequest?.cancel()
        searchTask?.cancel()
        cancelPageTasks()
        standardSearchPresentation.beginSearch()
        if query.isEmpty {
            viewModel.clearSearch()
            heldResults = nil
            pendingRecentQuery = nil
            isSearching = false
            // Refresh so searches recorded this session appear immediately.
            searchTask = Task {
                await loadRecentSearches()
            }
            return
        }

        // The current results stay up until the new ones commit.
        let shown = displayedResults
        if !shown.results.isEmpty {
            heldResults = HeldSearchResults(queries: shown.queries, results: shown.results, isHeld: true)
        }
        isSearching = true
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await performSearch(query)
        }
    }

    private func performSearch(_ query: String) async {
        guard dataManager != nil else {
            guard query == searchText else { return }
            standardSearchPresentation.recordUnavailable(query: query)
            isSearching = false
            return
        }

        let start = ContinuousClock.now
        await viewModel.search(query)
        guard !Task.isCancelled, query == searchText else { return }
        isSearching = false
        heldResults = nil
        if viewModel.lastError != nil {
            standardSearchPresentation.recordFailure(query: query)
            return
        }
        standardSearchPresentation.recordSuccess()
        if pendingRecentQuery == query {
            pendingRecentQuery = nil
            if !searchResults.isEmpty { recordRecentSearch(query) }
        }
        let elapsed = start.duration(to: .now).components
        await performanceMonitor?.recordSearchLatency(
            Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
            resultCount: searchResults.totalCount
        )
    }

    /// A submitted query becomes a recent search once it has results; one
    /// still running is recorded when it finishes.
    private func recordRecentSearchWhenFinished(_ query: String) {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if !isSearching, query == searchText, !searchResults.isEmpty {
            recordRecentSearch(query)
        } else {
            pendingRecentQuery = query
        }
    }

    private func recordRecentSearch(_ query: String?) {
        let trimmed = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let dataManager else { return }
        Task {
            do {
                try await dataManager.addRecentSearch(trimmed)
            } catch {
                logger.error("Recent search could not be saved: \(error.localizedDescription, privacy: .private)")
            }
        }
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

    /// Empties the list only once the stored history is gone. A failed delete
    /// leaves the entries on screen, since the next load would bring them back.
    private func clearRecentSearches() async {
        guard let dataManager else { return }
        do {
            try await dataManager.clearRecentSearches()
            recentSearches = []
        } catch {
            logger.error("Recent searches could not be cleared: \(error.localizedDescription, privacy: .private)")
            recentSearchesClearFailed = true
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
        guard let startIndex = tracks.indices.filter({ tracks[$0].isAvailable }).randomElement()
            ?? tracks.indices.randomElement() else { return }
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

    private func playTrackResults(from trackID: UUID, query: String) {
        let shuffled = audioService.queueManager.shuffleMode.isActive
        trackRequest?.cancel()
        trackRequest = Task {
            do {
                let tracks = try await viewModel.tracksForSearchPlayback(query: query)
                try Task.checkCancellation()
                guard let index = tracks.firstIndex(where: { $0.id == trackID && $0.isAvailable }) else {
                    throw PlaylistPlaybackFailure.trackUnavailable
                }
                let artwork = await artworkService?.artwork(for: trackID)
                try Task.checkCancellation()
                guard let collection = TrackEntityCollectionPlayback.playableCollection(
                    tracks, startIndex: index, startArtwork: artwork
                ) else { throw PlaylistPlaybackFailure.trackUnavailable }
                try await audioService.playCollection(collection, startIndex: index, shuffled: shuffled)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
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

/// Results with the query each section was loaded with; `isHeld` marks the
/// previous results shown while a newer search runs.
struct HeldSearchResults: Equatable {
    let queries: [LibraryViewModel.Section: String]
    let results: SearchResults
    let isHeld: Bool

    /// The query that loaded `section`'s rows, recorded when one is opened.
    /// Sections commit separately, so each keeps its own.
    func query(for section: LibraryViewModel.Section) -> String? {
        queries[section]
    }

    /// The previous results stay up while a newer search has nothing yet;
    /// once it finishes, even with no results, its own results show.
    static func displayed(
        live: SearchResults,
        liveQueries: [LibraryViewModel.Section: String],
        held: HeldSearchResults?,
        isSearching: Bool
    ) -> HeldSearchResults {
        if isSearching, live.isEmpty, let held {
            return held
        }
        return HeldSearchResults(queries: liveQueries, results: live, isHeld: false)
    }
}

private struct SearchResultsListView: View {
    @ObservedObject var viewModel: LibraryViewModel
    let results: SearchResults
    /// The rows are the previous search's while a newer one runs; paging
    /// waits for the new results.
    let isRefreshing: Bool
    let onTrackSelected: (TrackEntity) -> Void
    let albumZoomNamespace: Namespace.ID
    let onAlbumSelected: (AlbumEntity) -> Void
    let onArtistSelected: (ArtistEntity) -> Void
    let onPlaylistSelected: (PlaylistEntity) -> Void
    let onLoadMore: (LibraryViewModel.Section) -> Void
    let failure: StandardSearchFailure?
    let onRetry: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// True once a refresh has run long enough to mark the rows as stale.
    @State private var showsStale = false
    /// Advances on a track tap, for the same light tick the Library and
    /// Favorites give on the shared row.
    @State private var trackPlayTaps = 0

    var body: some View {
        List {
            // Tracks section
            if !results.tracks.isEmpty {
                Section("Tracks") {
                    ForEach(results.tracks) { track in
                        SearchTrackRow(track: track) {
                            trackPlayTaps += 1
                            onTrackSelected(track)
                        }
                    }
                    loadMore(.tracks, title: "Load more tracks")
                }
            }

            // Albums section
            if !results.albums.isEmpty {
                Section("Albums") {
                    ForEach(results.albums) { album in
                        Button { onAlbumSelected(album) } label: {
                            AlbumRowView(album: album, albumZoomNamespace: albumZoomNamespace)
                        }
                        .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Open album \(album.title) by \(album.albumArtist)")
                    }
                    loadMore(.albums, title: "Load more albums")
                }
            }

            // Artists section
            if !results.artists.isEmpty {
                Section("Artists") {
                    ForEach(results.artists) { artist in
                        Button { onArtistSelected(artist) } label: {
                            SearchArtistRow(artist: artist)
                        }
                        .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Open artist \(artist.name)")
                    }
                    loadMore(.artists, title: "Load more artists")
                }
            }

            // Playlists section
            if !results.playlists.isEmpty {
                Section("Playlists") {
                    ForEach(results.playlists) { playlist in
                        Button { onPlaylistSelected(playlist) } label: {
                            PlaylistSearchRowView(playlist: playlist)
                        }
                        .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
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
            } else if !isRefreshing, LibraryViewModel.Section.allCases.contains(where: { viewModel.loadPhase(for: $0) == .initial }) {
                ProgressView("Searching…")
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, DesignTokens.Spacing.large, for: .scrollContent)
        .hapticFeedback(.impact(weight: .light), trigger: trackPlayTaps)
        // The previous search's rows dim while a newer search runs, and the
        // spinner sits at the top, where it shows without scrolling.
        .animation(reduceMotion ? nil : DesignTokens.Animation.metadata) { list in
            list.opacity(isRefreshing ? 0.65 : 1)
        }
        .overlay(alignment: .top) {
            if showsStale {
                ProgressView()
                    .padding(DesignTokens.Spacing.medium)
                    .glassSurface(cornerRadius: DesignTokens.CornerRadius.medium)
                    .padding(.top, DesignTokens.Spacing.small)
                    .accessibilityLabel(Text("Searching…"))
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(
            reduceMotion ? nil : .easeOut(duration: DesignTokens.Animation.quickFadeDuration),
            value: showsStale
        )
        // Delay only the spinner so short refreshes do not flash.
        .task(id: isRefreshing) {
            guard isRefreshing else {
                showsStale = false
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            showsStale = true
        }
    }

    @ViewBuilder
    private func loadMore(_ section: LibraryViewModel.Section, title: LocalizedStringKey) -> some View {
        if isRefreshing {
            EmptyView()
        } else if viewModel.loadPhase(for: section) == .pagination {
            ProgressView("Loading more results…")
        } else if viewModel.hasMoreResults(in: section) {
            Button(title) { onLoadMore(section) }
                .frame(minHeight: 44)
                .accessibilityIdentifier("SearchLoadMore-\(section)")
        }
    }
}

// MARK: - Supporting Row Views

/// A track result as the Library's two-line artwork row, so a mixed result
/// list shows covers rather than album track numbers. An unavailable file
/// uses the same row, dimmed and marked, and does not play when tapped.
private struct SearchTrackRow: View {
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.trackActionsPresenter) private var presenter
    let track: TrackEntity
    let onPlay: () -> Void

    var body: some View {
        TrackEntityRow(
            track: track,
            playback: TrackRowPlaybackState(
                isCurrent: audioEngine.currentTrack?.id == track.id,
                isPlaying: audioEngine.isPlaying
            ),
            onPlay: onPlay,
            onInfo: { presenter?.showInfo(TrackDetailPresentation(track: track)) },
            showsAvailability: true
        )
        .contextMenu {
            TrackActionsMenu(track: TrackActionTarget(track))
        }
    }
}

private struct AlbumRowView: View {
    let album: AlbumEntity
    let albumZoomNamespace: Namespace.ID

    var body: some View {
        HStack(spacing: 12) {
            LazyArtworkView(albumId: album.id, size: 50, cornerRadius: 8)
                .matchedTransitionSource(id: album.id, in: albumZoomNamespace)

            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.body)
                Text(album.albumArtist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        // The whole row is the button's target, including the space after the text.
        .contentShape(.rect)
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
        .contentShape(.rect)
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
                // The same 50 points as the album and artist covers, so the
                // text of every section starts at one edge.
                .frame(width: 50, height: 50)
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
        .contentShape(.rect)
    }
}

// MARK: - Recent Searches View

private struct RecentSearchesView: View {
    let recentSearches: [RecentSearchData]
    let canClear: Bool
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
                    .disabled(!canClear)
                    .accessibilityIdentifier("ClearRecentSearches")
                }
            }
        }
        .listStyle(.plain)
    }
}
