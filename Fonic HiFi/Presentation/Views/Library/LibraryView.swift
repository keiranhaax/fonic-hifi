//
//  LibraryView.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import Combine
import OSLog
import SwiftUI

@MainActor
struct LibraryView: View {
    enum LibraryTab: String, CaseIterable {
        case tracks = "Tracks"
        case albums = "Albums"
        case artists = "Artists"
        case playlists = "Playlists"

        var icon: String {
            switch self {
            case .tracks: "music.note"
            case .albums: "square.stack"
            case .artists: "person.2"
            case .playlists: "music.note.list"
            }
        }

        var loadingDescription: String {
            switch self {
            case .tracks: "Loading tracks…"
            case .albums: "Loading albums…"
            case .artists: "Loading artists…"
            case .playlists: "Loading playlists…"
            }
        }

        var section: LibraryViewModel.Section {
            switch self {
            case .tracks: .tracks
            case .albums: .albums
            case .artists: .artists
            case .playlists: .playlists
            }
        }
    }

    @StateObject private var viewModel: LibraryViewModel
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.dataManager) private var dataManager
    @Environment(\.showingNowPlaying) private var showingNowPlaying
    @Environment(\.artworkService) private var artworkService
    @Environment(\.themePalette) private var theme
    @Environment(\.quickActions) private var quickActions

    @Namespace private var albumZoomNamespace

    @AppStorage(LibraryLayoutPreferenceKey.viewModeTracks)
    private var tracksViewModeRaw = LibraryViewMode.standard.rawValue
    @AppStorage(LibraryLayoutPreferenceKey.viewModeAlbums)
    private var albumsViewModeRaw = LibraryViewMode.standard.rawValue
    @AppStorage(LibraryLayoutPreferenceKey.viewModeArtists)
    private var artistsViewModeRaw = LibraryViewMode.standard.rawValue
    @AppStorage(LibraryLayoutPreferenceKey.viewModePlaylists)
    private var playlistsViewModeRaw = LibraryViewMode.standard.rawValue

    @AppStorage(LibraryLayoutPreferenceKey.gridColumnsTracks)
    private var tracksGridColumns = 4
    @AppStorage(LibraryLayoutPreferenceKey.gridColumnsAlbums)
    private var albumsGridColumns = 4
    @AppStorage(LibraryLayoutPreferenceKey.gridColumnsArtists)
    private var artistsGridColumns = 4
    @AppStorage(LibraryLayoutPreferenceKey.gridColumnsPlaylists)
    private var playlistsGridColumns = 4

    @State private var selectedTab = LibraryTab.tracks
    @State private var searchText = ""
    @State private var selectedTrack: TrackEntity?
    @State private var selectedAlbum: AlbumEntity?
    @State private var selectedArtist: ArtistEntity?
    @State private var selectedPlaylist: PlaylistEntity?
    @State private var searchTask: Task<Void, Never>?
    @State private var showingErrorAlert = false

    init(viewModel: LibraryViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    static func loadingOverlayMessage(
        selectedTab: LibraryTab,
        phase: LibraryViewModel.LoadPhase
    ) -> String? {
        guard phase == .initial else { return nil }
        return selectedTab.loadingDescription
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Library View", selection: $selectedTab) {
                    ForEach(LibraryTab.allCases, id: \.self) { tab in
                        Label(tab.rawValue, systemImage: tab.icon)
                            .tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, DesignTokens.Spacing.small)

                ZStack {
                    content
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if shouldShowEmptyState {
                        EmptyLibraryView {
                            quickActions?.select(.importMusic)
                        }
                        .disabled(quickActions?.availability.isImportDisabled ?? true)
                    }
                }
            }
            .navigationTitle("Library")
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    moreMenu
                }
            }
            .navigationDestination(item: $selectedAlbum) { album in
                AlbumDetailView(
                    album: viewModel.albums.first(where: { $0.id == album.id }) ?? album,
                    viewModel: viewModel,
                    onPlayTrack: playTrack,
                    onPlayAlbum: playAlbum
                )
                .navigationTransition(.zoom(sourceID: album.id, in: albumZoomNamespace))
            }
        }
        .searchable(text: $searchText, prompt: "Search \(selectedTab.rawValue)")
        .sheet(item: $selectedTrack) { track in
            TrackEntityDetailView(track: track)
        }
        .sheet(item: $selectedArtist) { artist in
            ArtistEntityDetailView(
                artist: viewModel.artists.first(where: { $0.id == artist.id }) ?? artist,
                viewModel: viewModel, onPlayTrack: playTrack, onPlayAlbum: playAlbum
            )
        }
        .sheet(item: $selectedPlaylist) { playlist in
            PlaylistEntityDetailView(playlist: playlist)
        }
        .overlay(alignment: .center) {
            if let loadingMessage {
                LoadingOverlay(message: loadingMessage, isShowing: true)
            }
        }
        .alert(
            "Unable to Load Library",
            isPresented: $showingErrorAlert,
            presenting: viewModel.lastError
        ) { _ in
            Button("Dismiss", role: .cancel) {
                viewModel.resetErrors()
            }
        } message: { error in
            Text(error.errorDescription ?? "An unknown error occurred")
        }
        .onChange(of: selectedTab) { oldValue, newValue in
            searchTask?.cancel()
            viewModel.cancelRequest(for: oldValue.section)
            Task { @MainActor in
                await refresh(for: newValue)
            }
        }
        .onChange(of: searchText) { _, newValue in
            viewModel.cancelRequest(for: selectedTab.section)
            scheduleSearchRefresh(for: newValue)
        }
        .onReceive(viewModel.$lastError) { error in
            showingErrorAlert = error != nil
        }
        .onReceive(libraryRevisionPublisher) { _ in
            searchTask?.cancel()
            Task { @MainActor in
                await refresh(for: selectedTab, resetExisting: false)
            }
        }
        .task {
            await ensureInitialLoad()
        }
        .onDisappear {
            searchTask?.cancel()
            viewModel.cancelRequest(for: selectedTab.section)
        }
    }

    /// Trailing "More" menu: sorting and layout options plus the global quick
    /// actions, following the system Files-style merged-menu pattern.
    private var moreMenu: some View {
        Menu {
            sortAndViewOptions

            if let quickActions {
                Divider()

                QuickActionsMenuItems(context: quickActions)
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More")
        .accessibilityHint("Sorting, layout, and library actions")
        .accessibilityIdentifier("LibraryMoreMenu")
    }

    @ViewBuilder
    private var sortAndViewOptions: some View {
        Section("Sort") {
            Picker("Sort", selection: Binding(
                get: { viewModel.currentSort(for: selectedTab.section) },
                set: { newSort in
                    Task { @MainActor in
                        await viewModel.setSort(newSort, for: selectedTab.section)
                    }
                }
            )) {
                ForEach(
                    LibrarySortOption.options(for: selectedTab.section.librarySection),
                    id: \.self
                ) { option in
                    Text(option.displayName).tag(option)
                }
            }
        }

        Section("View") {
            Picker("View", selection: Binding(
                get: { viewMode(for: selectedTab.section) },
                set: { setViewMode($0, for: selectedTab.section) }
            )) {
                ForEach(LibraryViewMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        TabView(selection: $selectedTab) {
            sectionPage(for: .tracks)
                .tag(LibraryTab.tracks)
            sectionPage(for: .albums)
                .tag(LibraryTab.albums)
            sectionPage(for: .artists)
                .tag(LibraryTab.artists)
            sectionPage(for: .playlists)
                .tag(LibraryTab.playlists)
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
    }

    @ViewBuilder
    private func sectionPage(for tab: LibraryTab) -> some View {
        switch tab {
        case .tracks:
            if viewMode(for: .tracks) == .artwork {
                tracksMosaicSection
            } else {
                tracksSection
            }
        case .albums:
            if viewMode(for: .albums) == .artwork {
                albumsMosaicSection
            } else {
                albumsSection
            }
        case .artists:
            if viewMode(for: .artists) == .artwork {
                artistsMosaicSection
            } else {
                artistsSection
            }
        case .playlists:
            if viewMode(for: .playlists) == .artwork {
                playlistsMosaicSection
            } else {
                playlistsSection
            }
        }
    }

    private var tracksSection: some View {
        List {
            ForEach(Array(viewModel.tracks.enumerated()), id: \.element.id) { index, track in
                TrackEntityRow(
                    track: track,
                    onPlay: { playTrack(track) },
                    onInfo: { selectedTrack = track }
                )
                .onAppear {
                    loadNextPage(for: .tracks, index: index)
                }
            }

            if viewModel.loadPhase(for: .tracks) == .pagination {
                LoadingListRow()
            }
        }
        .listStyle(.plain)
    }

    private var albumsSection: some View {
        ScrollView {
            LazyVGrid(
                columns: [
                    GridItem(
                        .adaptive(
                            minimum: DesignTokens.Grid.adaptiveMinimum,
                            maximum: DesignTokens.Grid.adaptiveMaximum
                        ),
                        spacing: DesignTokens.Grid.spacing
                    ),
                ],
                spacing: 20
            ) {
                ForEach(Array(viewModel.albums.enumerated()), id: \.element.id) { index, album in
                    Button {
                        selectedAlbum = album
                    } label: {
                        AlbumEntityTile(album: album)
                    }
                        .buttonStyle(.plain)
                        .matchedTransitionSource(id: album.id, in: albumZoomNamespace)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Open album \(album.title) by \(album.albumArtist)")
                        .onAppear {
                            loadNextPage(for: .albums, index: index)
                        }
                }
            }
            .padding()

            if viewModel.loadPhase(for: .albums) == .pagination {
                ProgressView()
                    .padding(.vertical, DesignTokens.Spacing.xLarge)
            }
        }
    }

    private var artistsSection: some View {
        List {
            ForEach(Array(viewModel.artists.enumerated()), id: \.element.id) { index, artist in
                Button {
                    selectedArtist = artist
                } label: {
                    ArtistEntityRow(artist: artist)
                }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Open artist \(artist.name)")
                    .onAppear {
                        loadNextPage(for: .artists, index: index)
                    }
            }

            if viewModel.loadPhase(for: .artists) == .pagination {
                LoadingListRow()
            }
        }
        .listStyle(.plain)
    }

    private var playlistsSection: some View {
        List {
            ForEach(Array(viewModel.playlists.enumerated()), id: \.element.id) { index, playlist in
                Button {
                    selectedPlaylist = playlist
                } label: {
                    PlaylistEntityRow(playlist: playlist)
                }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Open playlist \(playlist.name)")
                    .onAppear {
                        loadNextPage(for: .playlists, index: index)
                    }
            }

            if viewModel.loadPhase(for: .playlists) == .pagination {
                LoadingListRow()
            }
        }
        .listStyle(.plain)
    }

    private var tracksMosaicSection: some View {
        LibraryArtworkMosaicView(
            items: viewModel.tracks,
            columns: columnsBinding(for: .tracks),
            playCount: { $0.playCount },
            tileLabel: { "Play \($0.title) by \($0.artist)" },
            onLoadNextPage: { loadNextPage(for: .tracks, index: $0) },
            isPaginating: viewModel.loadPhase(for: .tracks) == .pagination
        ) { track, size in
            Button {
                playTrack(track)
            } label: {
                LazyArtworkView(
                    trackId: track.id,
                    size: mosaicArtworkSize(size),
                    cornerRadius: 0,
                    placeholderIcon: "music.note"
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var albumsMosaicSection: some View {
        LibraryArtworkMosaicView(
            items: viewModel.albums,
            columns: columnsBinding(for: .albums),
            playCount: { $0.playCount },
            tileLabel: { "Open album \($0.title) by \($0.albumArtist)" },
            onLoadNextPage: { loadNextPage(for: .albums, index: $0) },
            isPaginating: viewModel.loadPhase(for: .albums) == .pagination
        ) { album, size in
            Button {
                selectedAlbum = album
            } label: {
                LazyArtworkView(
                    albumTitle: album.title,
                    albumArtist: album.albumArtist,
                    size: mosaicArtworkSize(size),
                    cornerRadius: 0,
                    placeholderIcon: "square.stack"
                )
            }
            .buttonStyle(.plain)
            .matchedTransitionSource(id: album.id, in: albumZoomNamespace)
        }
    }

    private var artistsMosaicSection: some View {
        LibraryArtworkMosaicView(
            items: viewModel.artists,
            columns: columnsBinding(for: .artists),
            playCount: { $0.playCount },
            tileLabel: { "Open artist \($0.name)" },
            onLoadNextPage: { loadNextPage(for: .artists, index: $0) },
            isPaginating: viewModel.loadPhase(for: .artists) == .pagination
        ) { artist, size in
            Button {
                selectedArtist = artist
            } label: {
                LazyArtworkView(artistId: artist.id, size: mosaicArtworkSize(size), cornerRadius: 0)
            }
            .buttonStyle(.plain)
        }
    }

    private var playlistsMosaicSection: some View {
        LibraryArtworkMosaicView(
            items: viewModel.playlists,
            columns: columnsBinding(for: .playlists),
            playCount: { _ in 0 },
            tileLabel: { "Open playlist \($0.name)" },
            onLoadNextPage: { loadNextPage(for: .playlists, index: $0) },
            isPaginating: viewModel.loadPhase(for: .playlists) == .pagination
        ) { playlist, size in
            Button {
                selectedPlaylist = playlist
            } label: {
                RoundedRectangle(cornerRadius: 0, style: .continuous)
                    .fill(Color.blue.opacity(0.2))
                    .overlay {
                        Image(systemName: "music.note.list")
                            .font(.system(size: min(mosaicArtworkSize(size) * 0.3, 48)))
                            .foregroundStyle(.blue)
                    }
            }
            .buttonStyle(.plain)
        }
    }

    private func viewMode(for section: LibraryViewModel.Section) -> LibraryViewMode {
        let rawValue: String
        switch section {
        case .tracks:
            rawValue = tracksViewModeRaw
        case .albums:
            rawValue = albumsViewModeRaw
        case .artists:
            rawValue = artistsViewModeRaw
        case .playlists:
            rawValue = playlistsViewModeRaw
        }
        return LibraryViewMode(rawValue: rawValue) ?? .standard
    }

    private func setViewMode(_ mode: LibraryViewMode, for section: LibraryViewModel.Section) {
        switch section {
        case .tracks:
            tracksViewModeRaw = mode.rawValue
        case .albums:
            albumsViewModeRaw = mode.rawValue
        case .artists:
            artistsViewModeRaw = mode.rawValue
        case .playlists:
            playlistsViewModeRaw = mode.rawValue
        }
    }

    private func columnsBinding(for section: LibraryViewModel.Section) -> Binding<Int> {
        switch section {
        case .tracks:
            Binding(
                get: { max(2, min(6, tracksGridColumns)) },
                set: { tracksGridColumns = max(2, min(6, $0)) }
            )
        case .albums:
            Binding(
                get: { max(2, min(6, albumsGridColumns)) },
                set: { albumsGridColumns = max(2, min(6, $0)) }
            )
        case .artists:
            Binding(
                get: { max(2, min(6, artistsGridColumns)) },
                set: { artistsGridColumns = max(2, min(6, $0)) }
            )
        case .playlists:
            Binding(
                get: { max(2, min(6, playlistsGridColumns)) },
                set: { playlistsGridColumns = max(2, min(6, $0)) }
            )
        }
    }

    private func mosaicArtworkSize(_ size: CGSize) -> CGFloat {
        max(size.width, size.height)
    }

    private var shouldShowEmptyState: Bool {
        guard selectedLoadPhase == .idle else { return false }

        switch selectedTab {
        case .tracks: return viewModel.tracks.isEmpty
        case .albums: return viewModel.albums.isEmpty
        case .artists: return viewModel.artists.isEmpty
        case .playlists: return viewModel.playlists.isEmpty
        }
    }

    private var loadingMessage: String? {
        Self.loadingOverlayMessage(
            selectedTab: selectedTab,
            phase: selectedLoadPhase
        )
    }

    private var selectedLoadPhase: LibraryViewModel.LoadPhase {
        viewModel.loadPhase(for: selectedTab.section)
    }

    private var libraryRevisionPublisher: AnyPublisher<UInt64, Never> {
        guard let dataManager else {
            return Empty(completeImmediately: false).eraseToAnyPublisher()
        }
        return dataManager.$libraryRevision
            .dropFirst()
            .eraseToAnyPublisher()
    }

    private func ensureInitialLoad() async {
        await refresh(for: selectedTab, resetExisting: false)
        await viewModel.ensureStatisticsLoaded()
    }

    private func refresh(for tab: LibraryTab, resetExisting: Bool = true) async {
        let query = normalized(searchText)
        await viewModel.refresh(section: tab.section, query: query)
        if resetExisting {
            selectedTrack = nil
            selectedAlbum = nil
            selectedArtist = nil
            selectedPlaylist = nil
        }
    }

    private func loadNextPage(for section: LibraryViewModel.Section, index: Int) {
        let query = normalized(searchText)
        Task { @MainActor in
            await viewModel.loadNextPageIfNeeded(
                section: section,
                currentItemIndex: index,
                query: query
            )
        }
    }

    /// The facade replaces the queue only once the chosen track has started, so
    /// a failed start leaves the previous queue matching the audible track.
    private func playAlbum(_ tracks: [TrackEntity], shuffled: Bool) {
        guard let startIndex = shuffled ? tracks.indices.randomElement() : tracks.indices.first else { return }
        let first = tracks[startIndex]
        Task {
            let artwork = await artworkService?.artwork(for: first.id)
            var collection = tracks.map { $0.asTrackRepresentation() }
            collection[startIndex] = first.asTrackRepresentation(artwork: artwork)
            showingNowPlaying.wrappedValue = true
            do {
                try await audioEngine.playCollection(collection, startIndex: startIndex, shuffled: shuffled)
            } catch is CancellationError {
                return
            } catch {
                Log.logger(.library).error("Failed to play collection: \(error.localizedDescription, privacy: .private)")
                audioEngine.reportPlaybackControlError(error)
                if audioEngine.currentTrack == nil {
                    showingNowPlaying.wrappedValue = false
                }
            }
        }
    }

    /// The facade publishes the new current track only once playback starts; a
    /// failure keeps the prior track, so Now Playing closes only when nothing
    /// is left to show. A superseded request leaves the UI to the newer one.
    private func playTrack(_ track: TrackEntity) {
        Task {
            let artwork = await artworkService?.artwork(for: track.id)
            let playableTrack = track.asTrackRepresentation(artwork: artwork)
            showingNowPlaying.wrappedValue = true
            do {
                try await audioEngine.play(track: playableTrack)
            } catch is CancellationError {
                return
            } catch {
                Log.logger(.library).error("Failed to play track: \(error.localizedDescription, privacy: .private)")
                audioEngine.reportPlaybackControlError(error)
                if audioEngine.currentTrack == nil {
                    showingNowPlaying.wrappedValue = false
                }
            }
        }
    }

    private func scheduleSearchRefresh(for text: String) {
        searchTask?.cancel()
        let tab = selectedTab
        searchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await refresh(for: tab)
        }
    }

    private func normalized(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct TrackEntityRow: View {
    @Environment(\.locale) private var locale
    let track: TrackEntity
    let onPlay: () -> Void
    let onInfo: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    LazyArtworkView(trackId: track.id, size: 56, cornerRadius: 8)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(track.title)
                            .font(.headline)
                            .lineLimit(2)

                        Text(verbatim: LocalizedFormatters.artistAlbum(
                            artist: track.artist,
                            album: track.album,
                            locale: locale
                        ))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        HStack(spacing: 12) {
                            Label(track.qualityDescription, systemImage: "waveform")
                            Label(track.formattedDuration, systemImage: "clock")
                            Label(track.formattedFileSize, systemImage: "internaldrive")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Play \(track.title) by \(track.artist)")
            .accessibilityHint("Plays this track")

            Button {
                onInfo()
            } label: {
                Image(systemName: "info.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Track information for \(track.title)")
        }
        .padding(.vertical, 6)
    }
}

private struct AlbumEntityTile: View {
    let album: AlbumEntity

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                LazyArtworkView(
                    albumTitle: album.title,
                    albumArtist: album.albumArtist,
                    size: geometry.size.width,
                    cornerRadius: 12,
                    placeholderIcon: "square.stack"
                )
                .shadow(radius: 4)
            }
            .aspectRatio(1, contentMode: .fit)

            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(2)

                Text(album.albumArtist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if let year = album.year {
                    Text(String(year))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct ArtistEntityRow: View {
    @Environment(\.locale) private var locale
    let artist: ArtistEntity

    var body: some View {
        HStack(spacing: 12) {
            LazyArtworkView(artistId: artist.id, size: 48, cornerRadius: 24)

            VStack(alignment: .leading, spacing: 4) {
                Text(artist.name)
                    .font(.body)
                    .lineLimit(1)

                HStack(spacing: 12) {
                    Label {
                        Text(verbatim: LocalizedFormatters.albumCount(
                            artist.albumCount,
                            locale: locale
                        ))
                    } icon: {
                        Image(systemName: "square.stack")
                    }
                    Label {
                        Text(verbatim: LocalizedFormatters.trackCount(
                            artist.trackCount,
                            locale: locale
                        ))
                    } icon: {
                        Image(systemName: "music.note")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }
}

private struct PlaylistEntityRow: View {
    @Environment(\.locale) private var locale
    let playlist: PlaylistEntity

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.blue.opacity(0.2))
                .frame(width: 48, height: 48)
                .overlay(
                    Image(systemName: "music.note.list")
                        .foregroundStyle(.blue)
                )

            VStack(alignment: .leading, spacing: 4) {
                Text(playlist.name)
                    .font(.body)
                    .lineLimit(1)

                if let description = playlist.description, !description.isEmpty {
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Text(verbatim: LocalizedFormatters.trackCount(
                    playlist.trackCount,
                    locale: locale
                ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }
}

private struct LoadingListRow: View {
    var body: some View {
        HStack {
            Spacer()
            ProgressView()
            Spacer()
        }
        .padding(.vertical, 12)
    }
}

private struct TrackEntityDetailView: View {
    let track: TrackEntity
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        Spacer()
                        LazyArtworkView(trackId: track.id, size: 200, cornerRadius: 12)
                        Spacer()
                    }
                    .padding(.horizontal, 40)

                    detailSection(title: "Info") {
                        LibraryDetailRow(label: "Title", value: track.title)
                        LibraryDetailRow(label: "Artist", value: track.artist)
                        LibraryDetailRow(label: "Album", value: track.album)
                        if let genre = track.genre {
                        LibraryDetailRow(label: "Genre", value: genre)
                        }
                        if let year = track.year {
                        LibraryDetailRow(label: "Year", value: String(year))
                        }
                    }

                    detailSection(title: "Technical") {
                        LibraryDetailRow(label: "Format", value: track.audioFormat)
                        LibraryDetailRow(label: "Duration", value: track.formattedDuration)
                        LibraryDetailRow(
                            label: "Sample Rate",
                            value: LocalizedFormatters.sampleRate(
                                track.sampleRate,
                                locale: locale
                            )
                        )
                        LibraryDetailRow(label: "Bit Depth", value: "\(track.bitDepth)-bit")
                        LibraryDetailRow(label: "Channels", value: channelDescription)
                        LibraryDetailRow(label: "File Size", value: track.formattedFileSize)
                    }
                }
                .padding(.vertical)
            }
            .navigationTitle("Track Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func detailSection(title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
                .padding(.horizontal)
            VStack(spacing: 12) {
                content()
            }
            .padding(.horizontal)
        }
    }

    private var channelDescription: String {
        track.channels == 2 ? "Stereo" : "\(track.channels) channels"
    }
}

private struct PlaylistEntityDetailView: View {
    let playlist: PlaylistEntity
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dataManager) private var dataManager

    var body: some View {
        NavigationStack {
            Group {
                if let trackDataActor = dataManager?.trackDataActor {
                    PlaylistEditorView(
                        playlist: playlist,
                        store: trackDataActor
                    )
                } else {
                    ContentUnavailableView(
                        "Playlist Unavailable",
                        systemImage: "music.note.list",
                        description: Text("Playlist storage is unavailable.")
                    )
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct LibraryDetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .leading)

            Text(value)
                .font(.subheadline)
                .multilineTextAlignment(.leading)
        }
    }
}

/// Empty library state
struct EmptyLibraryView: View {
    let onImport: () -> Void

    @Environment(\.themePalette) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isBreathing = false

    var body: some View {
        VStack(spacing: 20) {
            ZStack {
                RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium, style: .continuous)
                    .fill(theme.accent.opacity(0.16))
                    .frame(width: 108, height: 108)
                    .rotationEffect(.degrees(-8))
                    .offset(x: -10, y: 4)

                RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium, style: .continuous)
                    .fill(theme.accent.opacity(0.28))
                    .frame(width: 108, height: 108)
                    .rotationEffect(.degrees(7))
                    .offset(x: 8, y: -4)

                RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium, style: .continuous)
                    .fill(theme.accent)
                    .frame(width: 96, height: 96)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: 42, weight: .medium))
                            .foregroundStyle(.white)
                    }
            }
            .scaleEffect(reduceMotion ? 1 : (isBreathing ? 1.03 : 0.97))
            .animation(
                reduceMotion ? nil : .easeInOut(duration: 1.8).repeatForever(autoreverses: true),
                value: isBreathing
            )
            .accessibilityHidden(true)
            .onAppear {
                guard !reduceMotion else { return }
                isBreathing = true
            }

            Text("Your Library is Empty")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Import music to get started")
                .font(.body)
                .foregroundStyle(.secondary)

            Button("Import Music", systemImage: "square.and.arrow.down", action: onImport)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(theme.accent)
                .frame(minHeight: 44)
                .accessibilityIdentifier("LibraryEmptyStateImportButton")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Loading overlay for long operations
struct LoadingOverlay: View {
    let message: String
    let isShowing: Bool

    var body: some View {
        if isShowing {
            ZStack {
                Color.black.opacity(0.4)
                    .ignoresSafeArea()

                VStack(spacing: DesignTokens.Spacing.large) {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle())
                        .scaleEffect(1.5)

                    Text(message)
                        .font(.headline)
                        .foregroundColor(.primary)
                }
                .padding(DesignTokens.Spacing.xLarge)
                .background(Color(UIColor.systemBackground))
                .cornerRadius(DesignTokens.CornerRadius.medium)
                .shadow(radius: 10)
            }
            .transition(.opacity)
            .animation(.easeInOut(duration: DesignTokens.Animation.standardFadeDuration), value: isShowing)
        }
    }
}
