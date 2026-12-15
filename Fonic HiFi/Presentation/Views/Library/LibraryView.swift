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

        var title: LocalizedStringResource {
            switch self {
            case .tracks: "Tracks"
            case .albums: "Albums"
            case .artists: "Artists"
            case .playlists: "Playlists"
            }
        }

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
            case .tracks: String(localized: "Loading tracks…")
            case .albums: String(localized: "Loading albums…")
            case .artists: String(localized: "Loading artists…")
            case .playlists: String(localized: "Loading playlists…")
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

    /// What the selected section shows in place of an empty list.
    enum ContentState: Equatable {
        case content
        case loading
        case failed(message: String)
        case noSearchResults(query: String)
        case emptySection(LibraryTab)
        case emptyLibrary
    }

    @StateObject private var viewModel: LibraryViewModel
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.dataManager) private var dataManager
    @Environment(\.artworkService) private var artworkService
    @Environment(\.quickActions) private var quickActions
    @Environment(\.queueFeedback) private var queueFeedback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Namespace private var albumZoomNamespace
    @Namespace private var albumLayoutNamespace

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
    @State private var showingFavorites = false
    @State private var renamingPlaylist: PlaylistManagementTarget?
    @State private var deletingPlaylist: PlaylistManagementTarget?
    @State private var searchTask: Task<Void, Never>?
    /// Counts taps that start a track, so each one ticks at once while the
    /// track list and the cover are still being fetched.
    @State private var trackPlayTaps = 0
    @State private var sortChanges = 0

    private let logger = Log.logger(.library)

    /// The view model is built once per Library identity: `StateObject`
    /// evaluates its autoclosure only the first time, so the root view's
    /// passes do not allocate and discard view models.
    init(repository: LibraryRepository) {
        _viewModel = StateObject(
            wrappedValue: LibraryViewModel(
                repository: repository,
                sortPreferences: LibrarySortPreferences(defaults: .standard)
            )
        )
    }

    /// The blocking loading card shows only for a section's first load. A
    /// refresh replaces what is on screen in place, including an empty
    /// section's empty state, so returning to the tab does not flash it.
    static func loadingOverlayMessage(
        selectedTab: LibraryTab,
        phase: LibraryViewModel.LoadPhase,
        isSectionEmpty: Bool,
        hasLoaded: Bool
    ) -> String? {
        guard phase == .initial, isSectionEmpty, !hasLoaded else { return nil }
        return selectedTab.loadingDescription
    }

    /// Chooses what an empty section shows. The whole-library empty state is
    /// reserved for a library with no tracks at all; an empty search or an
    /// empty section says so instead of offering to import music.
    ///
    /// - Parameters:
    ///   - searchQuery: The query the section's items were loaded with.
    ///   - libraryTrackCount: The library's track count, when statistics
    ///     have loaded.
    ///   - hasLoaded: Whether a first page has committed. A section whose
    ///     first request was cancelled has proved nothing about being empty;
    ///     a loaded empty section keeps its empty state while it refreshes.
    static func contentState(
        for tab: LibraryTab,
        isSectionEmpty: Bool,
        failure: LibraryViewModelError?,
        searchQuery: String?,
        libraryTrackCount: Int?,
        hasLoaded: Bool
    ) -> ContentState {
        guard isSectionEmpty else { return .content }
        guard hasLoaded || failure != nil else { return .loading }
        if let failure {
            return .failed(message: failure.errorDescription ?? String(localized: "An unknown error occurred"))
        }
        if let searchQuery {
            return .noSearchResults(query: searchQuery)
        }
        // Until statistics load, an unfiltered empty track list is itself
        // proof that the library has no music.
        let libraryIsEmpty = libraryTrackCount.map { $0 == 0 } ?? (tab == .tracks)
        return libraryIsEmpty ? .emptyLibrary : .emptySection(tab)
    }

    var body: some View {
        NavigationStack {
            libraryContent
                .navigationTitle("Library")
                .toolbarTitleDisplayMode(.inlineLarge)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        // The root accent tint would color the glyph; toolbar
                        // glyphs stay neutral like the system back button.
                        moreMenu
                            .tint(.primary)
                    }
                }
                .navigationDestination(item: $selectedAlbum) { album in
                    AlbumDetailView(
                        album: viewModel.albums.first(where: { $0.id == album.id }) ?? album,
                        viewModel: viewModel,
                        onPlayTracks: playTracks,
                        onPlayAlbum: playAlbum
                    )
                    .navigationTransition(.zoom(sourceID: album.id, in: albumZoomNamespace))
                }
                .navigationDestination(item: $selectedArtist) { artist in
                    ArtistEntityDetailView(
                        artist: viewModel.artists.first(where: { $0.id == artist.id }) ?? artist,
                        viewModel: viewModel,
                        onPlayTracks: playTracks,
                        onPlayAlbum: playAlbum
                    )
                }
                .navigationDestination(item: $selectedPlaylist) { playlist in
                    PlaylistEntityDetailView(playlist: playlist)
                }
                .navigationDestination(isPresented: $showingFavorites) {
                    if let dataManager {
                        FavoriteTracksView(dataManager: dataManager)
                    }
                }
        }
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("Search \(Text(selectedTab.title))"))
        .sheet(item: $selectedTrack) { track in
            TrackDetailView(track: track)
        }
        // Track menus here and in pushed album and artist pages present
        // Add to Playlist and Track Info from this host.
        .trackActionsHost()
        // The data manager bumps the library revision after each change, which
        // refreshes the list in place.
        .playlistManagement(renaming: $renamingPlaylist, deleting: $deletingPlaylist)
        .environment(\.libraryPlaylistsDidChange, { [viewModel] in
            Task { await viewModel.reload(section: .playlists) }
        })
        // The selection clears now, before the refetch: a detail or Track
        // Info opened while the fetch runs must not be dismissed when it lands.
        .onChange(of: selectedTab) { oldValue, newValue in
            searchTask?.cancel()
            viewModel.cancelRequest(for: oldValue.section)
            clearSelection()
            Task { @MainActor in
                await refreshInBackground(for: newValue)
            }
        }
        .onChange(of: searchText) { _, newValue in
            viewModel.cancelRequest(for: selectedTab.section)
            clearSelection()
            scheduleSearchRefresh(for: newValue)
        }
        // The publisher fires before the new value is stored, so the refresh
        // uses the delivered revision rather than reading the data manager.
        .onReceive(libraryRevisionPublisher) { revision in
            searchTask?.cancel()
            Task { @MainActor in
                await refreshInBackground(for: selectedTab, libraryRevision: revision)
                await viewModel.reloadStatistics()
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

    /// The paged sections with their state overlays. The section switcher sits
    /// in a safe-area bar, so every page scrolls under it with the system
    /// scroll edge effect; pushed detail views cover all of it.
    private var libraryContent: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                // The stack gives the empty, failed and content states
                // somewhere to cross-fade.
                ZStack {
                    contentStateView
                }
                .animation(stateChangeAnimation, value: contentState)
            }
            .overlay {
                LoadingOverlay(
                    message: loadingMessage ?? selectedTab.loadingDescription,
                    isShowing: loadingMessage != nil
                )
            }
            .safeAreaBar(edge: .top) {
                sectionPicker
            }
    }

    private var sectionPicker: some View {
        Picker("Library View", selection: $selectedTab) {
            ForEach(LibraryTab.allCases, id: \.self) { tab in
                Label(tab.title, systemImage: tab.icon)
                    .tag(tab)
            }
        }
        .pickerStyle(.tabs)
        .hapticFeedback(.selection, trigger: selectedTab)
        .padding(.horizontal)
        .padding(.vertical, DesignTokens.Spacing.small)
    }

    @ViewBuilder
    private var contentStateView: some View {
        switch contentState {
        case .content, .loading:
            EmptyView()
        case let .failed(message):
            ContentUnavailableView {
                Label("Unable to Load Library", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") {
                    retrySelectedSection()
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("LibraryRetryButton")
            }
        case let .noSearchResults(query):
            ContentUnavailableView.search(text: query)
        case let .emptySection(tab):
            LibrarySectionEmptyView(tab: tab, quickActions: quickActions, isLibraryReadOnly: isLibraryReadOnly) {
                showingFavorites = true
            }
        case .emptyLibrary:
            EmptyLibraryView(importUnavailableReason: isLibraryReadOnly ? RecoveryActionReason.importUnavailable : nil) {
                quickActions?.select(.importMusic)
            }
            .disabled(quickActions?.availability.isImportDisabled ?? true)
        }
    }

    /// Trailing "More" menu: sorting and layout options plus the global quick
    /// actions, following the system Files-style merged-menu pattern.
    private var moreMenu: some View {
        Menu {
            sortAndViewOptions

            // Reachable in every section and view mode, including an empty
            // playlist list.
            Button("Favorites", systemImage: "heart") {
                showingFavorites = true
            }
            .accessibilityIdentifier("LibraryFavoritesMenuItem")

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
        let options = LibrarySortOption.options(for: selectedTab.section.librarySection)
        if options.count > 1 {
            Section("Sort") {
                Picker("Sort", selection: Binding(
                    get: { viewModel.currentSort(for: selectedTab.section) },
                    set: { newSort in
                        let section = selectedTab.section
                        guard newSort != viewModel.currentSort(for: section) else { return }
                        Task {
                            await viewModel.setSort(newSort, for: section)
                            if viewModel.contentIdentity(for: section)?.sort == newSort {
                                sortChanges += 1
                            }
                        }
                    }
                )) {
                    ForEach(options, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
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

            // Density without a pinch, for VoiceOver, Switch Control and
            // one-handed use.
            if viewMode(for: selectedTab.section) == .artwork {
                Picker("Columns", systemImage: "square.grid.3x3", selection: columnsBinding(for: selectedTab.section)) {
                    ForEach(LibraryMosaicColumns.range, id: \.self) { count in
                        Text("\(count) Columns").tag(count)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("LibraryMosaicColumnsPicker")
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
        .hapticFeedback(.impact(weight: .light), trigger: trackPlayTaps)
        .hapticFeedback(.selection, trigger: sortChanges)
    }

    /// The fade for a section's sort, view mode and empty or failed state.
    private var stateChangeAnimation: Animation? {
        reduceMotion ? nil : .smooth(duration: DesignTokens.Animation.quickFadeDuration)
    }

    /// One page of the pager. The stack is where a sort or view-mode change
    /// cross-fades: the section's list is replaced inside the page, and each
    /// list keeps the identity it had. Reduce Motion swaps without the fade.
    private func sectionPage(for tab: LibraryTab) -> some View {
        ZStack {
            sectionContent(for: tab)
        }
        .animation(
            tab == .albums && !reduceMotion ? DesignTokens.Animation.expansion : stateChangeAnimation,
            value: viewMode(for: tab.section)
        )
        .animation(stateChangeAnimation, value: viewModel.contentIdentity(for: tab.section))
    }

    @ViewBuilder
    private func sectionContent(for tab: LibraryTab) -> some View {
        switch tab {
        case .tracks:
            if viewMode(for: .tracks) == .artwork {
                tracksMosaicSection.transition(.opacity)
            } else {
                tracksSection.transition(.opacity)
            }
        case .albums:
            if viewMode(for: .albums) == .artwork {
                albumsMosaicSection.transition(.opacity)
            } else {
                albumsSection.transition(.opacity)
            }
        case .artists:
            if viewMode(for: .artists) == .artwork {
                artistsMosaicSection.transition(.opacity)
            } else {
                artistsSection.transition(.opacity)
            }
        case .playlists:
            if viewMode(for: .playlists) == .artwork {
                playlistsMosaicSection.transition(.opacity)
            } else {
                playlistsSection.transition(.opacity)
            }
        }
    }

    private var tracksSection: some View {
        List {
            ForEach(Array(viewModel.tracks.enumerated()), id: \.element.id) { index, track in
                TrackEntityRow(
                    track: track,
                    playback: TrackRowPlaybackState(
                        isCurrent: audioEngine.currentTrack?.id == track.id,
                        isPlaying: audioEngine.isPlaying
                    ),
                    onPlay: { playLibraryTracks(startingAt: track.id) },
                    onInfo: { selectedTrack = track },
                    showsAvailability: true
                )
                .contextMenu {
                    trackActions(for: track)
                }
                .swipeActions(edge: .leading) {
                    Button {
                        playNext(track)
                    } label: {
                        Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    .tint(.accentColor)
                    // Second, so a full swipe stays Play Next.
                    if !isLibraryReadOnly {
                        Button {
                            toggleFavorite(track)
                        } label: {
                            Label(
                                track.isFavorite ? "Unfavorite" : "Favorite",
                                systemImage: track.isFavorite ? "heart.slash" : "heart"
                            )
                        }
                        .tint(.pink)
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button {
                        addToQueue(track)
                    } label: {
                        Label("Add to Queue", systemImage: "text.badge.plus")
                    }
                }
                .onAppear {
                    loadNextPage(for: .tracks, index: index)
                }
            }

            paginationFooter(for: .tracks)
        }
        .listStyle(.plain)
        // A track removed from the library slides out instead of vanishing.
        .animation(reduceMotion ? nil : .snappy, value: viewModel.tracks.count)
        .id(viewModel.contentIdentity(for: .tracks))
    }

    @ViewBuilder
    private func trackActions(for track: TrackEntity) -> some View {
        Button("Play", systemImage: "play.fill") {
            playLibraryTracks(startingAt: track.id)
        }
        .disabled(!track.isAvailable)
        TrackActionsMenu(track: TrackActionTarget(track))
    }

    private var albumsSection: some View {
        ScrollView {
            LazyVGrid(
                columns: dynamicTypeSize.isAccessibilitySize ? [GridItem(.flexible())] : [
                    GridItem(
                        .adaptive(
                            minimum: DesignTokens.Grid.adaptiveMinimum,
                            maximum: DesignTokens.Grid.adaptiveMaximum
                        ),
                        spacing: DesignTokens.Grid.spacing,
                        // Covers line up across a row even when the titles
                        // below them wrap to different heights.
                        alignment: .top
                    ),
                ],
                spacing: 20
            ) {
                ForEach(Array(viewModel.albums.enumerated()), id: \.element.id) { index, album in
                    Button {
                        selectedAlbum = album
                    } label: {
                        AlbumEntityTile(
                            album: album,
                            albumZoomNamespace: albumZoomNamespace,
                            albumLayoutNamespace: albumLayoutNamespace
                        )
                    }
                        .buttonStyle(PlaybackPressStyle(pressedScale: 0.98))
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Open album \(album.title) by \(album.albumArtist)")
                        .onAppear {
                            loadNextPage(for: .albums, index: index)
                        }
                        .id(index)
                }
            }
            .scrollTargetLayout()
            .padding()

            if viewModel.loadPhase(for: .albums) == .pagination {
                ProgressView()
                    .padding(.vertical, DesignTokens.Spacing.xLarge)
            } else if let failure = paginationFailure(for: .albums) {
                LoadMoreFailureRow(message: failure) {
                    retry(.albums)
                }
                .padding(.horizontal)
            }
        }
        .modifier(AlbumScrollFeedback())
        .id(viewModel.contentIdentity(for: .albums))
    }

    private var artistsSection: some View {
        List {
            ForEach(Array(viewModel.artists.enumerated()), id: \.element.id) { index, artist in
                Button {
                    selectedArtist = artist
                } label: {
                    ArtistEntityRow(artist: artist)
                }
                    .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
                    .modifier(LibraryListRowInsets())
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Open artist \(artist.name)")
                    .onAppear {
                        loadNextPage(for: .artists, index: index)
                    }
            }

            paginationFooter(for: .artists)
        }
        .listStyle(.plain)
        .id(viewModel.contentIdentity(for: .artists))
    }

    private var playlistsSection: some View {
        List {
            if showsFavoritesEntry {
                favoritesEntryButton
                    .modifier(LibraryListRowInsets())
            }

            ForEach(Array(viewModel.playlists.enumerated()), id: \.element.id) { index, playlist in
                Button {
                    selectedPlaylist = playlist
                } label: {
                    PlaylistEntityRow(playlist: playlist)
                }
                    .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
                    .modifier(LibraryListRowInsets())
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Open playlist \(playlist.name)")
                    .contextMenu {
                        playlistActions(for: playlist)
                    }
                    .swipeActions(edge: .trailing) {
                        if canEditPlaylists {
                            Button(role: .destructive) {
                                deletingPlaylist = PlaylistManagementTarget(playlist)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            Button {
                                renamingPlaylist = PlaylistManagementTarget(playlist)
                            } label: {
                                Label("Rename", systemImage: "pencil")
                            }
                        }
                    }
                    .onAppear {
                        loadNextPage(for: .playlists, index: index)
                    }
            }

            paginationFooter(for: .playlists)
        }
        .listStyle(.plain)
        .id(viewModel.contentIdentity(for: .playlists))
    }

    /// Favorites leads the playlists in both view modes, and only while the
    /// section shows the unfiltered list.
    private var showsFavoritesEntry: Bool {
        viewModel.query(for: .playlists) == nil && !viewModel.playlists.isEmpty
    }

    private var favoritesEntryButton: some View {
        Button {
            showingFavorites = true
        } label: {
            FavoritesEntryRow()
        }
        .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
        .accessibilityLabel("Open Favorites")
    }

    /// A failed next page under a mosaic, shown as the lists and the album
    /// grid show it.
    @ViewBuilder
    private func mosaicFooter(for section: LibraryViewModel.Section) -> some View {
        if let failure = paginationFailure(for: section) {
            LoadMoreFailureRow(message: failure) {
                retry(section)
            }
            .padding(.horizontal)
        }
    }

    @ViewBuilder
    private func paginationFooter(for section: LibraryViewModel.Section) -> some View {
        if viewModel.loadPhase(for: section) == .pagination {
            LoadingListRow()
        } else if let failure = paginationFailure(for: section) {
            LoadMoreFailureRow(message: failure) {
                retry(section)
            }
        }
    }

    private var tracksMosaicSection: some View {
        LibraryArtworkMosaicView(
            items: viewModel.tracks,
            columns: columnsBinding(for: .tracks),
            playCount: { $0.playCount },
            tileLabel: { String(localized: "Play \($0.title) by \($0.artist)") },
            onLoadNextPage: { loadNextPage(for: .tracks, index: $0) },
            isPaginating: viewModel.loadPhase(for: .tracks) == .pagination,
            footer: { mosaicFooter(for: .tracks) }
        ) { track, size in
            Button {
                playLibraryTracks(startingAt: track.id)
            } label: {
                LazyArtworkView(
                    trackId: track.id,
                    size: mosaicArtworkSize(size),
                    cornerRadius: 0,
                    placeholderIcon: "music.note"
                )
                .frame(width: size.width, height: size.height)
                .overlay(alignment: .bottomLeading) {
                    if size.width >= 90 {
                        Text(track.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(size.width >= 140 ? 2 : 1)
                            .padding(DesignTokens.Spacing.xSmall)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.black.opacity(0.68))
                            .accessibilityHidden(true)
                    }
                }
            }
            .buttonStyle(PlaybackPressStyle(pressedScale: 0.98))
            .disabled(!track.isAvailable)
            .contextMenu {
                trackActions(for: track)
            }
        }
        .id(viewModel.contentIdentity(for: .tracks))
    }

    private var albumsMosaicSection: some View {
        LibraryArtworkMosaicView(
            items: viewModel.albums,
            columns: columnsBinding(for: .albums),
            playCount: { $0.playCount },
            tileLabel: { String(localized: "Open album \($0.title) by \($0.albumArtist)") },
            onLoadNextPage: { loadNextPage(for: .albums, index: $0) },
            isPaginating: viewModel.loadPhase(for: .albums) == .pagination,
            tracksAlbumRows: true,
            footer: { mosaicFooter(for: .albums) }
        ) { album, size in
            Button {
                selectedAlbum = album
            } label: {
                LazyArtworkView(
                    albumId: album.id,
                    size: mosaicArtworkSize(size),
                    cornerRadius: 0,
                    placeholderIcon: "square.stack"
                )
                .matchedTransitionSource(id: album.id, in: albumZoomNamespace)
                .matchedGeometryEffect(id: album.id, in: albumLayoutNamespace, properties: .position)
            }
            .buttonStyle(PlaybackPressStyle(pressedScale: 0.98))
        }
        .modifier(AlbumScrollFeedback())
        .id(viewModel.contentIdentity(for: .albums))
    }

    private var artistsMosaicSection: some View {
        LibraryArtworkMosaicView(
            items: viewModel.artists,
            columns: columnsBinding(for: .artists),
            playCount: { $0.playCount },
            tileLabel: { String(localized: "Open artist \($0.name)") },
            onLoadNextPage: { loadNextPage(for: .artists, index: $0) },
            isPaginating: viewModel.loadPhase(for: .artists) == .pagination,
            footer: { mosaicFooter(for: .artists) }
        ) { artist, size in
            Button {
                selectedArtist = artist
            } label: {
                LazyArtworkView(artistId: artist.id, size: mosaicArtworkSize(size), cornerRadius: 0)
            }
            .buttonStyle(PlaybackPressStyle(pressedScale: 0.98))
        }
        .id(viewModel.contentIdentity(for: .artists))
    }

    private var playlistsMosaicSection: some View {
        LibraryArtworkMosaicView(
            items: viewModel.playlists,
            columns: columnsBinding(for: .playlists),
            playCount: { _ in 0 },
            tileLabel: { String(localized: "Open playlist \($0.name)") },
            onLoadNextPage: { loadNextPage(for: .playlists, index: $0) },
            isPaginating: viewModel.loadPhase(for: .playlists) == .pagination,
            header: {
                if showsFavoritesEntry {
                    favoritesEntryButton
                        .padding(.horizontal)
                        .padding(.vertical, DesignTokens.Spacing.small)
                }
            },
            footer: { mosaicFooter(for: .playlists) }
        ) { playlist, size in
            Button {
                selectedPlaylist = playlist
            } label: {
                PlaylistMosaicTile(name: playlist.name, side: mosaicArtworkSize(size))
            }
            .buttonStyle(PlaybackPressStyle(pressedScale: 0.98))
            .contextMenu {
                playlistActions(for: playlist)
            }
        }
        .id(viewModel.contentIdentity(for: .playlists))
    }

    /// Recovery mode opens an empty store that cannot be changed.
    private var isLibraryReadOnly: Bool {
        dataManager?.mutationPolicy == .readOnly
    }

    private var canEditPlaylists: Bool {
        dataManager?.mutationPolicy == .normal
    }

    @ViewBuilder
    private func playlistActions(for playlist: PlaylistEntity) -> some View {
        PlaylistManagementMenuItems(
            target: PlaylistManagementTarget(playlist),
            isEnabled: canEditPlaylists,
            renaming: $renamingPlaylist,
            deleting: $deletingPlaylist
        )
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
                get: { LibraryMosaicColumns.clamped(tracksGridColumns) },
                set: { tracksGridColumns = LibraryMosaicColumns.clamped($0) }
            )
        case .albums:
            Binding(
                get: { LibraryMosaicColumns.clamped(albumsGridColumns) },
                set: { albumsGridColumns = LibraryMosaicColumns.clamped($0) }
            )
        case .artists:
            Binding(
                get: { LibraryMosaicColumns.clamped(artistsGridColumns) },
                set: { artistsGridColumns = LibraryMosaicColumns.clamped($0) }
            )
        case .playlists:
            Binding(
                get: { LibraryMosaicColumns.clamped(playlistsGridColumns) },
                set: { playlistsGridColumns = LibraryMosaicColumns.clamped($0) }
            )
        }
    }

    private func mosaicArtworkSize(_ size: CGSize) -> CGFloat {
        max(size.width, size.height)
    }

    private var contentState: ContentState {
        Self.contentState(
            for: selectedTab,
            isSectionEmpty: isSectionEmpty(selectedTab.section),
            failure: viewModel.error(for: selectedTab.section),
            searchQuery: viewModel.query(for: selectedTab.section),
            libraryTrackCount: viewModel.statistics?.trackCount,
            hasLoaded: viewModel.hasLoaded(selectedTab.section)
        )
    }

    private func isSectionEmpty(_ section: LibraryViewModel.Section) -> Bool {
        switch section {
        case .tracks: viewModel.tracks.isEmpty
        case .albums: viewModel.albums.isEmpty
        case .artists: viewModel.artists.isEmpty
        case .playlists: viewModel.playlists.isEmpty
        }
    }

    /// A failed request for a section that already shows items: its next
    /// page, or a refresh of the items on screen. A failed first page of an
    /// empty section is shown by the section's error state instead.
    private func paginationFailure(for section: LibraryViewModel.Section) -> String? {
        guard !isSectionEmpty(section), let failure = viewModel.error(for: section) else { return nil }
        return failure.errorDescription
    }

    private var loadingMessage: String? {
        Self.loadingOverlayMessage(
            selectedTab: selectedTab,
            phase: selectedLoadPhase,
            isSectionEmpty: isSectionEmpty(selectedTab.section),
            hasLoaded: viewModel.hasLoaded(selectedTab.section)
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

    /// Runs each time the tab appears. The shown items stay while the section
    /// is fetched again in the background.
    private func ensureInitialLoad() async {
        await refreshInBackground(for: selectedTab)
        await viewModel.ensureStatisticsLoaded()
    }

    /// Never touches the selection: anything the listener opens while the
    /// fetch runs stays open when it lands.
    private func refreshInBackground(for tab: LibraryTab, libraryRevision: UInt64? = nil) async {
        await viewModel.refreshInBackground(
            section: tab.section,
            query: normalized(searchText),
            libraryRevision: libraryRevision ?? dataManager?.libraryRevision ?? 0
        )
    }

    private func clearSelection() {
        selectedTrack = nil
        selectedAlbum = nil
        selectedArtist = nil
        selectedPlaylist = nil
    }

    private func retrySelectedSection() {
        retry(selectedTab.section)
    }

    private func retry(_ section: LibraryViewModel.Section) {
        Task { @MainActor in
            await viewModel.retry(section: section)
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

    /// Play and Shuffle for an album or artist.
    private func playAlbum(_ tracks: [TrackEntity], shuffled: Bool) {
        playCollection(tracks, request: PlaylistPlaybackRequest(startTrackID: nil, shuffled: shuffled))
    }

    /// A row tap plays the list it was tapped in, in its shown order, from that
    /// track onward, as playlists do; playback continues past the chosen track
    /// instead of appending it to the old queue.
    private func playTracks(_ tracks: [TrackEntity], startingAt trackID: UUID) {
        playCollection(tracks, request: PlaylistPlaybackRequest(startTrackID: trackID, shuffled: audioEngine.queueManager.shuffleMode.isActive))
    }

    /// A tap in the Tracks list plays the whole list in its current search and
    /// sort, not only the pages loaded so far, so playback does not end at
    /// the last loaded row.
    private func playLibraryTracks(startingAt trackID: UUID) {
        trackPlayTaps += 1
        Task {
            let tracks: [TrackEntity]
            do {
                tracks = try await viewModel.allTracksForPlayback()
            } catch is CancellationError {
                return
            } catch {
                logger.error("Failed to load the track list for playback: \(error.localizedDescription, privacy: .private)")
                audioEngine.reportPlaybackControlError(error)
                return
            }
            playCollection(tracks, request: PlaylistPlaybackRequest(startTrackID: trackID, shuffled: audioEngine.queueManager.shuffleMode.isActive))
        }
    }

    /// The facade replaces the queue only once the chosen track has started, so
    /// a failed start leaves the previous queue matching the audible track. A
    /// superseded request leaves the transport to the newer one. Playback
    /// starts in place; the mini player picks it up.
    private func playCollection(_ tracks: [TrackEntity], request: PlaylistPlaybackRequest) {
        LibraryCollectionPlayback.play(tracks, request: request, audioEngine: audioEngine, artworkService: artworkService)
    }

    private func playNext(_ track: TrackEntity) {
        QueueCommands.playNext(track.asTrackRepresentation(), audioEngine: audioEngine, feedback: queueFeedback)
    }

    private func addToQueue(_ track: TrackEntity) {
        QueueCommands.addToQueue([track.asTrackRepresentation()], audioEngine: audioEngine, feedback: queueFeedback)
    }

    /// The same change and confirmation as the track menu's favorite item.
    /// The revision bump reloads the list, which moves the row's heart.
    private func toggleFavorite(_ track: TrackEntity) {
        Task { @MainActor in
            await TrackFavorites.setAndConfirm(
                !track.isFavorite,
                trackID: track.id,
                title: track.title,
                dataManager: dataManager,
                audioEngine: audioEngine,
                feedback: queueFeedback
            )
        }
    }

    private func scheduleSearchRefresh(for text: String) {
        searchTask?.cancel()
        let tab = selectedTab
        searchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await refreshInBackground(for: tab)
        }
    }

    private func normalized(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// The Library's sort names, localized here because the sort options belong
/// to the domain layer.
extension LibrarySortOption {
    var title: LocalizedStringResource {
        switch self {
        case .titleAscending: "Title"
        case .artistAscending: "Artist"
        case .recentlyAdded: "Recently Added"
        case .recentlyPlayed: "Recently Played"
        case .mostPlayed: "Most Played"
        }
    }
}

/// The queue a Library collection plays: every track in its shown order, with
/// the starting track carrying its artwork for the lock screen and mini player.
enum LibraryCollectionPlayback {
    static func queue(for tracks: [TrackEntity], startIndex: Int, artwork: Data?) -> [Track] {
        tracks.enumerated().map { index, track in
            track.asTrackRepresentation(artwork: index == startIndex ? artwork : nil)
        }
    }

    /// Plays `tracks` through the facade, which replaces the queue only once
    /// the chosen track has started, so a failed start leaves the previous
    /// queue matching the audible track. A superseded request leaves the
    /// transport to the newer one. Playback starts in place; the mini player
    /// picks it up.
    @MainActor
    static func play(
        _ tracks: [TrackEntity],
        request: PlaylistPlaybackRequest,
        audioEngine: AudioEngineFacade,
        artworkService: ArtworkService?
    ) {
        let startIndex: Int
        do {
            startIndex = try request.startIndex(
                in: tracks.map(\.id),
                unavailableIDs: Set(tracks.filter { !$0.isAvailable }.map(\.id))
            )
        } catch {
            audioEngine.reportPlaybackControlError(error)
            return
        }
        Task {
            let artwork = await artworkService?.artwork(for: tracks[startIndex].id)
            let collection = queue(for: tracks, startIndex: startIndex, artwork: artwork)
            do {
                try await audioEngine.playCollection(collection, startIndex: startIndex, shuffled: request.shuffled)
            } catch is CancellationError {
                return
            } catch {
                Log.logger(.library).error("Failed to play collection: \(error.localizedDescription, privacy: .private)")
                audioEngine.reportPlaybackControlError(error)
            }
        }
    }
}

/// The compact quality badge on a track row; lossy files show none.
enum LibraryTrackQuality: Equatable {
    case hiRes
    case lossless

    init?(isLossless: Bool, sampleRate: Double, bitDepth: Int) {
        guard isLossless else { return nil }
        self = sampleRate > 48_000 || bitDepth > 16 ? .hiRes : .lossless
    }

    var title: LocalizedStringResource {
        switch self {
        case .hiRes: "Hi-Res"
        case .lossless: "Lossless"
        }
    }
}

struct TrackEntityRow: View {
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let track: TrackEntity
    let playback: TrackRowPlaybackState
    let onPlay: () -> Void
    let onInfo: () -> Void
    /// Marks a file that is unavailable the way `TrackRowView` does: dimmed,
    /// a warning glyph and "File unavailable", and no playback on tap. Search
    /// and the Library's lists turn this on.
    var showsAvailability = false

    private var availability: TrackRowAvailabilityPresentation {
        TrackRowAvailabilityPresentation(isAvailable: !showsAvailability || track.isAvailable)
    }

    private var quality: LibraryTrackQuality? {
        LibraryTrackQuality(isLossless: track.isLossless, sampleRate: track.sampleRate, bitDepth: track.bitDepth)
    }

    var body: some View {
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize

        HStack(spacing: isAccessibilitySize ? 12 : 4) {
            Button(action: onPlay) {
                Group {
                    if isAccessibilitySize {
                        accessibilitySizeLabel
                    } else {
                        standardLabel
                    }
                }
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : .snappy, value: showsCurrentMarker)
            }
            .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
            .disabled(!availability.isPlaybackEnabled)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(availability.accessibilityLabel(title: track.title, artist: track.artist))
            .accessibilityValue(accessibilityDetails)
            .accessibilityHint(availability.accessibilityHint)
            // Only an unavailable file dims; its Track Info stays at full strength.
            .opacity(availability.isPlaybackEnabled ? 1 : 0.6)

            Button {
                onInfo()
            } label: {
                Image(systemName: "info.circle")
                    .font(isAccessibilitySize ? .title3 : .body)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    // A plain button hit-tests only the glyph without this.
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Track information for \(track.title)")
        }
        .padding(.vertical, isAccessibilitySize ? 6 : 0)
        // Standard sizes own the row's vertical insets, so the 48-point
        // artwork gives a 64-point row; accessibility sizes keep the list's.
        .listRowInsets(.vertical, isAccessibilitySize ? nil : 8)
    }

    /// Two lines at standard sizes: the title alone, so it keeps the whole
    /// first line, then a heart on a favorite, the quality badge and the
    /// artist line. The duration trails, and only the text column gives way
    /// to a long title. The current track is marked on its artwork, so its
    /// text stays where it was.
    private var standardLabel: some View {
        HStack(spacing: 12) {
            artwork(size: 48)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body)
                    .lineLimit(1)
                    .foregroundStyle(titleStyle)

                // The caption2 badge is shorter than the subheadline text, so
                // the line does not grow and the row stays 64 points.
                HStack(spacing: 6) {
                    if availability.statusText != nil {
                        unavailableMarker
                    }
                    if track.isFavorite {
                        favoriteMarker
                    }
                    if let quality {
                        TrackQualityBadge(title: quality.title)
                            .fixedSize()
                    }
                    if let statusText = availability.statusText {
                        // The status leads the text so a long artist line cannot hide it.
                        ArtistAlbumLine(
                            lead: "\(statusText) · \(track.artist)",
                            albumSuffix: albumSuffix,
                            whole: "\(statusText) · \(artistAlbum)"
                        )
                    } else {
                        ArtistAlbumLine(lead: track.artist, albumSuffix: albumSuffix, whole: artistAlbum)
                    }
                }
                .animation(reduceMotion ? nil : .snappy, value: track.isFavorite)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            Text(verbatim: track.formattedDuration)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    /// Accessibility sizes let the title wrap, give the artist and the album
    /// a line each (no dash), and gather the heart, quality and duration on
    /// one meta line.
    private var accessibilitySizeLabel: some View {
        HStack(alignment: .top, spacing: 12) {
            artwork(size: 44)

            VStack(alignment: .leading, spacing: 4) {
                Text(track.title)
                    .font(.headline)
                    .lineLimit(nil)
                    .foregroundStyle(titleStyle)

                Text(track.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                if !track.album.isEmpty {
                    Text(track.album)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                if let statusText = availability.statusText {
                    HStack(spacing: 6) {
                        unavailableMarker
                        Text(verbatim: statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                // One line when it fits; the largest sizes on a narrow screen
                // stack the items rather than squeeze the duration.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        accessibilityMetaItems
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        accessibilityMetaItems
                    }
                }
            }

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var accessibilityMetaItems: some View {
        if track.isFavorite {
            favoriteMarker
        }
        if let quality {
            TrackQualityBadge(title: quality.title)
        }
        Text(verbatim: track.formattedDuration)
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
    }

    /// Takes the current-track marker's place on an unavailable file.
    private var unavailableMarker: some View {
        Image(systemName: availability.systemImage ?? "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    /// Marks a favorite; the row's VoiceOver value says it in words. The
    /// heart draws itself in when the track becomes a favorite on screen,
    /// and simply appears with Reduce Motion.
    @ViewBuilder
    private var favoriteMarker: some View {
        let heart = Image(systemName: "heart.fill")
            .font(.caption)
            .foregroundStyle(.pink)
            .accessibilityHidden(true)
        if reduceMotion {
            heart
        } else {
            heart.transition(.symbolEffect(.appear))
        }
    }

    /// Whether the row is the current track. An unavailable file shows its
    /// warning instead.
    private var showsCurrentMarker: Bool {
        playback != .notCurrent && availability.statusText == nil
    }

    /// The current row's title takes the accent. The marker on the artwork
    /// and the VoiceOver value carry the state without color.
    private var titleStyle: AnyShapeStyle {
        showsCurrentMarker ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary)
    }

    /// The row's cover. The current track's marker fades in over it, so a
    /// row that becomes current does not push its text aside. The waveform
    /// moves while playing and rests when paused or with Reduce Motion.
    private func artwork(size: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.small, style: .continuous)
        return LazyArtworkView(trackId: track.id, size: size, cornerRadius: DesignTokens.CornerRadius.small)
            .overlay {
                if showsCurrentMarker {
                    Image(systemName: "waveform")
                        .font(.system(size: size * 0.4, weight: .semibold))
                        .symbolEffect(.variableColor.iterative, isActive: playback == .playing && !reduceMotion)
                        .foregroundStyle(.white)
                        .frame(width: size, height: size)
                        .background(Color.black.opacity(0.5), in: shape)
                        .transition(.opacity)
                }
            }
    }

    private var artistAlbum: String {
        LocalizedFormatters.artistAlbum(artist: track.artist, album: track.album, locale: locale)
    }

    /// What the localized artist and album form puts after the artist, such
    /// as " — Album". `nil` without an album, or when a translation does not
    /// lead with the artist; the row then shows the whole form.
    private var albumSuffix: String? {
        let formatted = artistAlbum
        guard !track.album.isEmpty, formatted.hasPrefix(track.artist) else { return nil }
        return String(formatted.dropFirst(track.artist.count))
    }

    /// The playing state, favorite, quality and a spoken duration, so
    /// VoiceOver hears which row is current and "3 minutes, 5 seconds" rather
    /// than the clock text.
    private var accessibilityDetails: String {
        TrackRowPlaybackState.accessibilityValue(
            playback,
            details: (track.isFavorite ? [String(localized: "Favorited")] : [])
                + (quality.map { [String(localized: $0.title)] } ?? []),
            duration: track.duration
        )
    }
}

/// Line 2's text: the lead (the artist, or the status and the artist), then
/// the album only when about four characters of it fit. A cut that would end
/// in "Artist —…" shows the lead alone, which truncates cleanly when it is
/// long. The row's VoiceOver label carries the full artist either way.
private struct ArtistAlbumLine: View {
    let lead: String
    let albumSuffix: String?
    /// Shown as one truncating line when there is no suffix to split off.
    let whole: String
    @ScaledMetric(relativeTo: .subheadline) private var minimumAlbumWidth: CGFloat = 64

    var body: some View {
        Group {
            if let albumSuffix {
                // ViewThatFits takes the first option only when its ideal
                // width, the whole lead plus the album frame's ideal width,
                // fits; the album then truncates in what is left.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        Text(verbatim: lead)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(verbatim: albumSuffix)
                            .lineLimit(1)
                            .frame(idealWidth: minimumAlbumWidth, maxWidth: .infinity, alignment: .leading)
                    }

                    Text(verbatim: lead)
                        .lineLimit(1)
                }
            } else {
                Text(verbatim: whole)
                    .lineLimit(1)
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

private struct TrackQualityBadge: View {
    let title: LocalizedStringResource

    var body: some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(.secondary, lineWidth: 1)
            }
    }
}

private struct AlbumEntityTile: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let album: AlbumEntity
    let albumZoomNamespace: Namespace.ID
    let albumLayoutNamespace: Namespace.ID

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                LazyArtworkView(
                    albumId: album.id,
                    size: geometry.size.width,
                    cornerRadius: DesignTokens.CornerRadius.medium,
                    placeholderIcon: "square.stack"
                )
                .modifier(AlbumCoverMotion(axis: .vertical))
                .matchedTransitionSource(id: album.id, in: albumZoomNamespace)
                .matchedGeometryEffect(id: album.id, in: albumLayoutNamespace, properties: .position)
                .shadow(radius: 4)
            }
            .aspectRatio(1, contentMode: .fit)

            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)

                Text(album.albumArtist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                if let year = album.year {
                    Text(String(year))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        // The space beside a short title opens the album too.
        .contentShape(.rect)
    }
}

private struct ArtistEntityRow: View {
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let artist: ArtistEntity

    private var albumCount: String {
        LocalizedFormatters.albumCount(artist.albumCount, locale: locale)
    }

    private var trackCount: String {
        LocalizedFormatters.trackCount(artist.trackCount, locale: locale)
    }

    /// "2 albums · 8 tracks", the same one-line form the artist detail uses.
    private var summary: String {
        "\(albumCount) · \(trackCount)"
    }

    var body: some View {
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize

        HStack(spacing: 12) {
            LazyArtworkView(artistId: artist.id, size: 48, cornerRadius: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(artist.name)
                    .font(.body)
                    .lineLimit(isAccessibilitySize ? 2 : 1)

                // Accessibility sizes stack the counts instead of breaking
                // the one-line summary after its dot.
                if isAccessibilitySize {
                    Text(verbatim: albumCount)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(verbatim: trackCount)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text(verbatim: summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        // At standard sizes the row insets set the height, as on track rows.
        .padding(.vertical, isAccessibilitySize ? 6 : 0)
        // The space between the name and the chevron opens the artist too.
        .contentShape(.rect)
    }
}

private struct PlaylistEntityRow: View {
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let playlist: PlaylistEntity

    private var trackCount: String {
        LocalizedFormatters.trackCount(playlist.trackCount, locale: locale)
    }

    private var playlistDescription: String? {
        guard let description = playlist.description, !description.isEmpty else { return nil }
        return description
    }

    var body: some View {
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize

        HStack(spacing: 12) {
            // Accessibility sizes top-align the tile with the first line of
            // the name; the chevron stays centered on the row.
            HStack(alignment: isAccessibilitySize ? .top : .center, spacing: 12) {
                PlaylistArtworkTile(size: 48, cornerRadius: DesignTokens.CornerRadius.small)

                if isAccessibilitySize {
                    accessibilitySizeText
                } else {
                    standardText
                }
            }

            Spacer()
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        // At standard sizes the row insets set the height, as on track rows.
        .padding(.vertical, isAccessibilitySize ? 6 : 0)
        // The space between the name and the chevron opens the playlist too.
        .contentShape(.rect)
    }

    /// Two lines, like the track rows: the name, then the track count and any
    /// description, the count first so a long description cannot hide it.
    private var standardText: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(playlist.name)
                .font(.body)
                .lineLimit(1)

            Text(verbatim: playlistDescription.map { "\(trackCount) · \($0)" } ?? trackCount)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// Accessibility sizes give the name up to three lines and the
    /// description one, with the count on a line of its own.
    private var accessibilitySizeText: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(playlist.name)
                .font(.body)
                .lineLimit(3)

            if let playlistDescription {
                Text(playlistDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Text(verbatim: trackCount)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

/// The track rows' vertical insets, for the Library's artist and playlist
/// rows: at standard sizes a 48-point image gives the same 64-point row.
/// Accessibility sizes keep the list's own insets.
private struct LibraryListRowInsets: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        content.listRowInsets(.vertical, dynamicTypeSize.isAccessibilitySize ? nil : 8)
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

/// A playlist in the artwork mosaic. Playlists have no cover, so the tile
/// carries the name; the glyph gives way when the tile is too small for both.
private struct PlaylistMosaicTile: View {
    let name: String
    let side: CGFloat

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                Image(systemName: "music.note.list")
                    .font(.system(size: min(side * 0.3, 48)))
                    .foregroundStyle(.tint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                caption
            }
            caption
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .background {
            Rectangle()
                .fill(.tint.opacity(0.2))
        }
    }

    private var caption: some View {
        Text(name)
            .font(.caption.weight(.semibold))
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .bottom], DesignTokens.Spacing.small)
    }
}

/// Shown after the last row when the next page failed to load. Favorites
/// shows the same row under its list.
struct LoadMoreFailureRow: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.small) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button("Try Again", action: retry)
                .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.medium)
    }
}

/// Empty states for a single section of a library that has music.
private struct LibrarySectionEmptyView: View {
    let tab: LibraryView.LibraryTab
    let quickActions: QuickActionsContext?
    let isLibraryReadOnly: Bool
    let openFavorites: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label {
                Text(title)
            } icon: {
                Image(systemName: tab.icon)
            }
        } description: {
            Text(description)
            if isLibraryReadOnly, let reason = unavailableReason {
                Text(reason)
            }
        } actions: {
            switch tab {
            case .playlists:
                Button("New Playlist", systemImage: "plus") {
                    quickActions?.select(.newPlaylist)
                }
                .buttonStyle(.borderedProminent)
                .disabled(quickActions?.availability.isCreatePlaylistDisabled ?? true)
                .accessibilityIdentifier("LibraryEmptyStateNewPlaylistButton")
                Button("Favorites", systemImage: "heart", action: openFavorites)
                    .accessibilityLabel("Open Favorites")
            case .tracks:
                Button("Import Music", systemImage: "square.and.arrow.down") {
                    quickActions?.select(.importMusic)
                }
                .buttonStyle(.borderedProminent)
                .disabled(quickActions?.availability.isImportDisabled ?? true)
            case .albums, .artists:
                EmptyView()
            }
        }
    }

    private var title: LocalizedStringResource {
        switch tab {
        case .tracks: "No Tracks"
        case .albums: "No Albums"
        case .artists: "No Artists"
        case .playlists: "No Playlists"
        }
    }

    /// Why the section's action is off in recovery mode.
    private var unavailableReason: LocalizedStringResource? {
        switch tab {
        case .tracks: RecoveryActionReason.importUnavailable
        case .playlists: RecoveryActionReason.playlistsUnavailable
        case .albums, .artists: nil
        }
    }

    private var description: LocalizedStringResource {
        switch tab {
        case .tracks: "Tracks you import appear here."
        case .albums: "Albums appear here when your music includes album details."
        case .artists: "Artists appear here when your music includes artist details."
        case .playlists: "Create a playlist to collect the tracks you love."
        }
    }
}

/// A playlist pushed from the Library. Static playlists open the editor,
/// which plays and edits them; smart playlists open the rule-driven view.
struct PlaylistEntityDetailView: View {
    let playlist: PlaylistEntity
    @Environment(\.dataManager) private var dataManager
    @State private var destination: Destination = .resolving

    private enum Destination {
        case resolving
        case editor(TrackDataActor)
        case smart(Playlist)
        case unavailable
    }

    var body: some View {
        Group {
            switch destination {
            case .resolving:
                ProgressView("Loading playlist…")
                    .navigationTitle(playlist.name)
            case let .editor(store):
                PlaylistEditorView(playlist: playlist, store: store)
            case let .smart(model):
                PlaylistDetailView(playlist: model)
            case .unavailable:
                ContentUnavailableView(
                    "Playlist Unavailable",
                    systemImage: "music.note.list",
                    description: Text("The playlist could not be loaded.")
                )
                .navigationTitle(playlist.name)
            }
        }
        // The editor and the smart-playlist view title themselves, so a rename
        // shows at once; only the interim states use the row's name.
        .navigationBarTitleDisplayMode(.inline)
        .task(id: playlist.id) {
            resolveDestination()
        }
    }

    private func resolveDestination() {
        guard let dataManager else {
            destination = .unavailable
            return
        }
        do {
            guard let model = try dataManager.playlist(id: playlist.id) else {
                destination = .unavailable
                return
            }
            destination = model.isSmart ? .smart(model) : .editor(dataManager.trackDataActor)
        } catch {
            Log.logger(.library).error("Playlist could not be opened: \(error.localizedDescription, privacy: .private)")
            destination = .unavailable
        }
    }
}

/// Empty library state
struct EmptyLibraryView: View {
    /// Set in recovery mode: the library could not be opened, so the view
    /// says so and why Import is off instead of inviting an import.
    var importUnavailableReason: LocalizedStringResource?
    let onImport: () -> Void

    @Environment(\.themePalette) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isBreathing = false

    var body: some View {
        // Scrolls only when accessibility text sizes make it taller than the page.
        ViewThatFits(in: .vertical) {
            content
            ScrollView {
                content
                    .padding(.vertical, DesignTokens.Spacing.xLarge)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var content: some View {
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
                            .foregroundStyle(ThemePalette.readableForeground(on: theme.accent))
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

            if let importUnavailableReason {
                Text("Library Unavailable")
                    .font(.title2)
                    .fontWeight(.semibold)

                Text(importUnavailableReason)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("LibraryImportUnavailableReason")
            } else {
                Text("Your Library is Empty")
                    .font(.title2)
                    .fontWeight(.semibold)

                Text("Import music to get started")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }

            // The contrast-safe accent keeps the fill visible against the page,
            // and the label takes whichever of black or white reads on it.
            Button("Import Music", systemImage: "square.and.arrow.down", action: onImport)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(theme.legibleAccent)
                .foregroundStyle(ThemePalette.readableForeground(on: theme.legibleAccent))
                .frame(minHeight: 44)
                .accessibilityIdentifier("LibraryEmptyStateImportButton")
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal)
    }
}

/// A loading card over the content that fades in and out. It does not block
/// the section switcher, so the listener can move on while a page loads.
struct LoadingOverlay: View {
    let message: String
    let isShowing: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if isShowing {
                VStack(spacing: DesignTokens.Spacing.medium) {
                    ProgressView()
                        .controlSize(.large)

                    Text(message)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                }
                .padding(DesignTokens.Spacing.xLarge)
                .glassSurface(cornerRadius: DesignTokens.CornerRadius.large)
                .accessibilityElement(children: .combine)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.easeInOut(duration: DesignTokens.Animation.standardFadeDuration), value: isShowing)
    }
}
