//
//  ContentView.swift
//  Fonic HiFi
//
//  Created by Keiran on 5/27/25.
//

import OSLog
import SwiftUI

@MainActor
struct ContentView: View {
    @Environment(\.dataManager) private var dataManager
    @EnvironmentObject private var audioService: AudioEngineFacade
    @Environment(\.libraryRepository) private var libraryRepository
    @Environment(\.artworkRevision) private var artworkRevision
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.isLaunchPreparationComplete) private var isLaunchPreparationComplete

    @ObservedObject private var colorService = DominantColorService.shared
    @AppStorage(AppPreferenceKey.appearance) private var appearance = AppearanceMode.initialValue()
    @AppStorage(AppPreferenceKey.artworkTheming) private var artworkThemingEnabled = true
    @AppStorage(AppPreferenceKey.artworkThemingInLightMode) private var artworkThemingLightMode = true
    @AppStorage(AppPreferenceKey.nowPlayingAnimations) private var nowPlayingAnimationsEnabled = true

    @State private var albumArtworkPreviews = AlbumArtworkPreviews()
    @Namespace private var miniPlayerNamespace
    @State private var showingNowPlaying = false
    @State private var selectedTab = RootTab.home
    /// A Now Playing link that arrived before launch restoration finished.
    @State private var pendingLink: AppLink?
    @State private var isMiniPlayerVisible = false
    @State private var hasAppliedRestoredMiniPlayerVisibility = false
    /// Shared by every tab's import status surface so acknowledging a finished
    /// import in one tab dismisses it everywhere.
    @State private var importAcknowledgement = ImportOverlayAcknowledgement()
    /// Held, not observed: the presenter below observes it, so a queue
    /// confirmation does not re-run this body.
    @State private var queueFeedback = QueueFeedbackCenter()

    // Quick Actions (navigation bar menu on Home and Library)
    @State private var recommendationService = ContentView.makeRecommendationService()
    @State private var surpriseMeRequestGate = SurpriseMeRequestGate()
    @State private var showingFilePicker = false
    @State private var pickerFailure: ImportPickerFailure?
    @State private var showingCreatePlaylist = false
    /// Mirrors the one import value the root needs. Progress ticks publish
    /// several times per file; observing the whole service would re-run this
    /// body, and rebuild every tab's inputs, on each of them.
    @State private var isImporting = false

    /// Held without observation; see `isImporting`.
    private let importService: LibraryImportService
    private let logger = Log.logger(.presentation)

    init(importService: LibraryImportService) {
        self.importService = importService
    }

    private var miniPlayerActive: Bool {
        audioService.showMiniPlayer && audioService.currentTrack != nil
    }

    private var isReadOnly: Bool {
        dataManager?.mutationPolicy == .readOnly
    }

    private func playlistCreated(_ playlist: PlaylistMutationSnapshot) {
        dataManager?.invalidateLibrary()
        // Home shows no playlists, so the sheet closing proved nothing.
        queueFeedback.post(.playlistCreated, subject: playlist.name)
    }

    /// One generation service per presentation of the sheet.
    private static func makePlaylistGenerator(dataManager: DataManager) -> any PlaylistGenerating {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let generator = UITestPlaylistGenerator.forLaunch(arguments: arguments, dataActor: dataManager.trackDataActor) {
            return generator
        }
        if let provider = UITestUnavailablePlaylistModel.forLaunch(arguments: arguments) {
            return PlaylistGenerationService(dataActor: dataManager.trackDataActor, provider: provider)
        }
        #endif
        return PlaylistGenerationService(dataActor: dataManager.trackDataActor)
    }

    private static func makeRecommendationService() -> RecommendationService {
        #if DEBUG
        if let service = RecommendationService.uiTestService(launchArguments: ProcessInfo.processInfo.arguments) {
            return service
        }
        #endif
        return RecommendationService()
    }

    private var quickActionsContext: QuickActionsContext {
        QuickActionsContext(
            availability: QuickActionAvailability(
                isReadOnly: isReadOnly,
                isImporting: isImporting,
                isSurpriseMeRunning: surpriseMeRequestGate.isRunning
            ),
            select: performQuickAction
        )
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab(value: RootTab.home) {
                // The standalone sheet's request takes the on-device model; Home's
                // mix pauses while it is open and resumes after.
                HomeView(recommendationService: recommendationService, isMixGenerationPaused: showingCreatePlaylist)
                    .importStatusBar(acknowledgement: $importAcknowledgement)
            } label: {
                tabLabel("Home", systemImage: "house.fill")
            }

            Tab(value: RootTab.library) {
                Group {
                    if let repository = libraryRepository {
                        LibraryView(repository: repository)
                    } else {
                        LibraryUnavailableView()
                    }
                }
                .importStatusBar(acknowledgement: $importAcknowledgement)
            } label: {
                tabLabel("Library", systemImage: "music.note.list")
            }

            Tab(value: RootTab.search) {
                NavigationStack {
                    if let repository = libraryRepository {
                        SearchTab(repository: repository)
                            .audioEngine(audioService)
                    } else {
                        ContentUnavailableView(
                            "Search Unavailable", systemImage: "magnifyingglass",
                            description: Text("Your library isn't available to search right now. Try again.")
                        )
                    }
                }
                .importStatusBar(acknowledgement: $importAcknowledgement)
            } label: {
                tabLabel("Search", systemImage: "magnifyingglass")
            }

            Tab(value: RootTab.settings) {
                SettingsView()
                    .importStatusBar(acknowledgement: $importAcknowledgement)
            } label: {
                tabLabel("Settings", systemImage: "gear")
            }
        }
        .hapticFeedback(.selection, trigger: selectedTab)
        .preferredColorScheme(appearance.colorScheme)
        .environment(\.quickActions, quickActionsContext)
        .environment(\.queueFeedback, queueFeedback)
        .modifier(QueueFeedbackPresenter(center: queueFeedback))
        .onReceive(importService.$isImporting.removeDuplicates()) { importing in
            isImporting = importing
        }
        .fileImporter(
            isPresented: $showingFilePicker,
            allowedContentTypes: AudioImportContentTypes.all + [.folder],
            allowsMultipleSelection: true
        ) { result in
            handleFileSelection(result)
        }
        .alert(
            Text(verbatim: pickerFailure?.title ?? ""),
            isPresented: isPickerFailurePresented,
            presenting: pickerFailure
        ) { _ in
            Button("Try Again") {
                guard !isReadOnly, !importService.isImporting else { return }
                showingFilePicker = true
            }
            Button("Cancel", role: .cancel) {}
        } message: { failure in
            Text(verbatim: failure.message)
        }
        .sheet(isPresented: $showingCreatePlaylist) {
            if let dataManager {
                NewPlaylistView(
                    generator: Self.makePlaylistGenerator(dataManager: dataManager),
                    store: dataManager.trackDataActor,
                    loadGenres: { (try? await dataManager.getUniqueGenres()) ?? [] },
                    onCreated: playlistCreated
                )
                .uiTestAccessibilityTextPreview()
            } else {
                CreatePlaylistView(onCreated: playlistCreated)
            }
        }
        .tabBarMinimizeBehavior(.never)
        .tabViewBottomAccessory(isEnabled: isMiniPlayerVisible) {
            LiquidGlassMiniPlayer(onOpen: { showingNowPlaying = true })
                .audioEngine(audioService)
                .matchedTransitionSource(id: "miniplayer", in: miniPlayerNamespace)
        }
        .onChange(of: miniPlayerActive, initial: true) { _, active in
            if active,
               audioService.restoredTrackAtLaunch,
               !hasAppliedRestoredMiniPlayerVisibility {
                isMiniPlayerVisible = active
                hasAppliedRestoredMiniPlayerVisibility = true
                return
            }

            // The accessory only animates its glass insertion/removal when the
            // change happens inside an explicit animated transaction.
            if reduceMotion {
                isMiniPlayerVisible = active
            } else {
                withAnimation(DesignTokens.Animation.expansion) {
                    isMiniPlayerVisible = active
                }
            }
        }
        // Stacked above the tabs, so the banner takes its own room and the
        // navigation bars start below it; quiet while a sheet shows the error.
        .modifier(PlaybackErrorPresenter(center: queueFeedback, accessibilityIdentifier: "RootPlaybackErrorBanner"))
        // Here once, not on the banners: Now Playing and the queue sheet show
        // the same error over this view.
        .playbackErrorHaptic(for: audioService.playbackError)
        .importStatusFeedback(acknowledgement: $importAcknowledgement)
        .fullScreenCover(isPresented: $showingNowPlaying) {
            GeometryReader { container in
                NowPlayingContent(
                    containerSize: CGSize(
                        width: container.size.width,
                        height: max(0, container.size.height - container.safeAreaInsets.bottom)
                    ),
                    dismiss: { showingNowPlaying = false }
                )
                .audioEngine(audioService)
            }
            .background(Color.black, ignoresSafeAreaEdges: .all)
            .navigationTransition(.zoom(sourceID: "miniplayer", in: miniPlayerNamespace))
            // The cover is its own presentation: dark here gives it the light
            // status-bar icons its dark artwork scrim needs in Light appearance.
            .preferredColorScheme(.dark)
            .uiTestAccessibilityTextPreview()
        }
        .environment(\.themePalette, colorService.palette)
        .environment(\.albumArtworkPreviews, albumArtworkPreviews)
        .task(id: "\(audioService.currentTrack?.id.uuidString ?? "none"):\(artworkRevision)") {
            await colorService.extractColor(for: audioService.currentTrack, refreshArtwork: artworkRevision > 0)
        }
        .onChange(of: colorScheme) { _, newScheme in
            colorService.updateColorScheme(newScheme)
        }
        .onChange(of: reduceMotion) { _, _ in
            colorService.updateReduceMotion(paletteMotionReduced)
        }
        .onChange(of: nowPlayingAnimationsEnabled) { _, _ in
            colorService.updateReduceMotion(paletteMotionReduced)
        }
        .onChange(of: artworkThemingEnabled) { _, enabled in
            colorService.updateThemingEnabled(enabled)
        }
        .onChange(of: artworkThemingLightMode) { _, enabled in
            colorService.updateLightModeThemingEnabled(enabled)
        }
        .onAppear {
            colorService.updateReduceMotion(paletteMotionReduced)
            colorService.updateColorScheme(colorScheme)
            colorService.updateThemingEnabled(artworkThemingEnabled)
            colorService.updateLightModeThemingEnabled(artworkThemingLightMode)
        }
        .onOpenURL { url in
            guard let link = AppLink(url: url) else { return }
            open(link)
        }
        .onChange(of: isLaunchPreparationComplete) { _, isComplete in
            guard isComplete, let link = pendingLink else { return }
            pendingLink = nil
            open(link)
        }
        // iOS 27.2 did not apply the asset catalog's global accent at runtime, so the root tint names it.
        // Outermost, so the sheets and the Now Playing cover above inherit it too.
        .tint(Color("AccentColor"))
    }

    /// The artwork-driven palette fade follows the Now Playing Animations
    /// setting as well as the system Reduce Motion.
    private var paletteMotionReduced: Bool {
        reduceMotion || !nowPlayingAnimationsEnabled
    }

    private func open(_ link: AppLink) {
        switch AppLinkAction.resolve(
            link,
            hasCurrentTrack: audioService.currentTrack != nil,
            isLaunchPreparationComplete: isLaunchPreparationComplete
        ) {
        case .openNowPlaying:
            showingNowPlaying = true
        case .selectLibrary:
            showingNowPlaying = false
            selectedTab = .library
        case .waitForLaunch:
            pendingLink = link
        case .ignore:
            break
        }
    }

    @ViewBuilder
    private func tabLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(title))
        } else {
            Label(title, systemImage: systemImage)
        }
    }

    // MARK: - Quick Actions

    private func performQuickAction(_ action: QuickAction) {
        switch action {
        case .importMusic:
            guard !isReadOnly, !importService.isImporting else { return }
            showingFilePicker = true
        case .newPlaylist:
            guard !isReadOnly else { return }
            showingCreatePlaylist = true
        case .shuffleAll:
            shuffleAll()
        case .surpriseMe:
            surpriseMe()
        }
    }

    private func handleFileSelection(_ result: Result<[URL], Error>) {
        guard !isReadOnly, !importService.isImporting else { return }
        switch ImportPickerSelection.resolve(result, surface: .fileSelection) {
        case let .selected(urls):
            guard !urls.isEmpty else { return }
            importService.importFiles(from: urls)
        case let .failed(failure):
            if case let .failure(error) = result {
                logger.error(
                    "File selection failed: \(error.localizedDescription, privacy: .private)"
                )
            }
            pickerFailure = failure
        }
    }

    private func shuffleAll() {
        Task {
            do {
                try await playShuffledLibrary()
            } catch {
                logger.error("Shuffle All failed: \(error.localizedDescription, privacy: .private)")
                audioService.reportPlaybackControlError(error)
            }
        }
    }

    private func surpriseMe() {
        guard surpriseMeRequestGate.begin() else { return }

        Task {
            defer { surpriseMeRequestGate.finish() }

            let tracks: [Track]
            do {
                guard let dataManager else {
                    throw QuickActionError.libraryUnavailable
                }

                let candidates = try await dataManager.trackDataActor.getRecommendationCandidates(limit: 40)
                let trackIDs = recommendationService.makeLocalSurpriseMix(
                    candidates: candidates
                )

                tracks = try dataManager.fetchTracks(by: trackIDs)
            } catch {
                await playSurpriseFallback(after: error)
                return
            }

            guard !tracks.isEmpty else {
                await playSurpriseFallback(after: nil)
                return
            }

            do {
                // The mix is already ordered; play it as generated rather than
                // reshuffling it under a shuffle mode left on earlier. Playback
                // stays in context: the mini player appears, Now Playing does not.
                try await audioService.playCollection(tracks, startIndex: 0, shuffled: false)
            } catch is CancellationError {
                // A newer playback request owns the transport.
                return
            } catch {
                await playSurpriseFallback(after: error)
            }
        }
    }

    private func playSurpriseFallback(after surpriseError: Error?) async {
        if let surpriseError {
            logger.error(
                "Surprise Me failed; trying Shuffle All: \(surpriseError.localizedDescription, privacy: .private)"
            )
        } else {
            logger.info("Surprise Me resolved no tracks; trying Shuffle All")
        }

        do {
            try await playShuffledLibrary()
        } catch {
            logger.error(
                "Surprise Me fallback failed: \(error.localizedDescription, privacy: .private)"
            )
            audioService.reportPlaybackControlError(error)
        }
    }

    private func playShuffledLibrary() async throws {
        guard let dataManager else {
            throw QuickActionError.libraryUnavailable
        }

        let allTracks = try await dataManager.libraryTracksForPlayback().map { $0.asTrackRepresentation() }
        guard !allTracks.isEmpty else {
            throw QuickActionError.noPlayableTracks
        }

        // A file known to be unavailable cannot start playback.
        guard let startIndex = allTracks.indices.filter({ allTracks[$0].isAvailable }).randomElement() else {
            throw QuickActionError.noPlayableTracks
        }
        // The facade shuffles with the chosen track first and replaces the
        // queue only once it has started.
        try await audioService.playCollection(allTracks, startIndex: startIndex, shuffled: true)
    }

    private var isPickerFailurePresented: Binding<Bool> {
        Binding(
            get: { pickerFailure != nil },
            set: { isPresented in
                if !isPresented { pickerFailure = nil }
            }
        )
    }
}

private enum RootTab: Hashable {
    case home
    case library
    case search
    case settings
}

/// The app's `fonichifi://` links, sent by the widgets.
enum AppLink: Equatable {
    case nowPlaying
    case library

    init?(url: URL) {
        guard url.scheme == "fonichifi", url.path.isEmpty else { return nil }
        switch url.host {
        case "nowplaying": self = .nowPlaying
        case "library": self = .library
        default: return nil
        }
    }
}

/// What the root view does with a link.
enum AppLinkAction: Equatable {
    case openNowPlaying
    case selectLibrary
    /// Launch restoration may still publish the current track.
    case waitForLaunch
    case ignore

    /// Now Playing opens only over a current track, so a widget showing Not
    /// Playing does not open an empty player. On a cold start the link waits
    /// for the persisted track to be restored before deciding.
    static func resolve(_ link: AppLink, hasCurrentTrack: Bool, isLaunchPreparationComplete: Bool) -> Self {
        switch link {
        case .library:
            .selectLibrary
        case .nowPlaying where hasCurrentTrack:
            .openNowPlaying
        case .nowPlaying where !isLaunchPreparationComplete:
            .waitForLaunch
        case .nowPlaying:
            .ignore
        }
    }
}

private enum QuickActionError: LocalizedError {
    case libraryUnavailable
    case noPlayableTracks

    var errorDescription: String? {
        switch self {
        case .libraryUnavailable:
            String(localized: "Your music library is unavailable.")
        case .noPlayableTracks:
            String(localized: "No music is available to play.")
        }
    }
}

/// The Search tab owns its query and view model, so typing re-evaluates
/// this tab rather than the root view and every other tab.
private struct SearchTab: View {
    @StateObject private var viewModel: LibraryViewModel
    @State private var searchText = ""

    init(repository: LibraryRepository) {
        _viewModel = StateObject(
            wrappedValue: LibraryViewModel(repository: repository, configuration: .init(pageSize: 25))
        )
    }

    var body: some View {
        // SearchView attaches the one search field itself, with the submit
        // action that records recent searches wrapped around it.
        SearchView(searchText: $searchText, viewModel: viewModel)
            // Search result rows present track actions from this host, which
            // outlives the rows a new query replaces.
            .trackActionsHost()
    }
}

private struct LibraryUnavailableView: View {
    var body: some View {
        // The stock unavailable state, as the Search tab shows.
        ContentUnavailableView(
            "Library Unavailable",
            systemImage: "exclamationmark.triangle",
            description: Text("Fonic HiFi could not access the library repository.")
        )
    }
}

#if DEBUG
private struct PreviewLibraryRepository: LibraryRepository {
    func uniqueGenres() async throws -> [String] { Array(Set(sampleTracks.compactMap(\.genre))).sorted() }
    func album(id: UUID) async throws -> AlbumEntity? { sampleAlbums.first { $0.id == id } }
    func artist(id: UUID) async throws -> ArtistEntity? { sampleArtists.first { $0.id == id } }
    func albums(by artist: String) async throws -> [AlbumEntity] { sampleAlbums.filter { $0.albumArtist == artist } }
    func tracks(by artist: String) async throws -> [TrackEntity] { sampleTracks.filter { $0.artist == artist || $0.albumArtist == artist } }
    func track(id: UUID) async throws -> TrackEntity? { sampleTracks.first { $0.id == id } }
    func lyrics(forTrack id: UUID) async throws -> String? { nil }
    func tracks(inGenre genre: String, page: Int, pageSize: Int, sort: LibrarySortOption) async throws -> Page<TrackEntity> {
        let matches = sampleTracks.filter { $0.genre == genre }
        return Page(items: matches, hasMore: false, nextPage: page + 1, totalCount: matches.count)
    }

    func tracks(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption = .recentlyAdded
    ) async throws -> Page<TrackEntity> {
        Page(items: sampleTracks, hasMore: false, nextPage: page + 1, totalCount: sampleTracks.count)
    }

    func albums(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption = .titleAscending
    ) async throws -> Page<AlbumEntity> {
        Page(items: sampleAlbums, hasMore: false, nextPage: page + 1, totalCount: sampleAlbums.count)
    }

    func artists(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption = .titleAscending
    ) async throws -> Page<ArtistEntity> {
        Page(items: sampleArtists, hasMore: false, nextPage: page + 1, totalCount: sampleArtists.count)
    }

    func playlists(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption = .titleAscending
    ) async throws -> Page<PlaylistEntity> {
        Page(items: samplePlaylists, hasMore: false, nextPage: page + 1, totalCount: samplePlaylists.count)
    }

    func tracks(inAlbum albumId: UUID) async throws -> [TrackEntity] {
        sampleTracks
    }

    func recentAdditions(limit: Int) async throws -> [TrackEntity] {
        Array(sampleTracks.prefix(limit))
    }

    func libraryStatistics() async throws -> LibraryStatisticsEntity {
        LibraryStatisticsEntity(
            trackCount: sampleTracks.count,
            albumCount: sampleAlbums.count,
            artistCount: sampleArtists.count,
            playlistCount: samplePlaylists.count,
            totalDuration: sampleTracks.reduce(0) { $0 + $1.duration },
            totalFileSize: sampleTracks.reduce(0) { $0 + $1.fileSize },
            losslessTrackCount: sampleTracks.filter(\.isLossless).count,
            hiResTrackCount: sampleTracks.filter { $0.sampleRate > 48_000 || $0.bitDepth > 16 }.count
        )
    }

    private var sampleTracks: [TrackEntity] {
        [
            TrackEntity(
                id: UUID(),
                title: "Impulse Response",
                artist: "Fonic Ensemble",
                album: "Signal Paths",
                albumArtist: "Fonic Ensemble",
                duration: 245,
                trackNumber: 1,
                discNumber: 1,
                genre: "Electronic",
                year: 2025,
                audioFormat: "FLAC",
                artworkSha: nil,
                fileURL: URL(fileURLWithPath: "/tmp/impulse.flac"),
                fileSize: 28_000_000,
                bitDepth: 24,
                sampleRate: 96_000,
                channels: 2,
                bitrate: nil,
                isLossless: true,
                dateAdded: .now
            ),
        ]
    }

    private var sampleAlbums: [AlbumEntity] {
        [
            AlbumEntity(
                id: UUID(),
                title: "Signal Paths",
                albumArtist: "Fonic Ensemble",
                trackCount: 10,
                artworkSha: nil,
                year: 2025,
                dateAdded: .now
            ),
        ]
    }

    private var sampleArtists: [ArtistEntity] {
        [
            ArtistEntity(
                id: UUID(),
                name: "Fonic Ensemble",
                sortName: "Fonic Ensemble",
                albumCount: 2,
                trackCount: 20
            ),
        ]
    }

    private var samplePlaylists: [PlaylistEntity] {
        [
            PlaylistEntity(
                id: UUID(),
                name: "Reference Mixes",
                description: "Test tracks for system calibration",
                trackCount: 12
            ),
        ]
    }
}

#Preview {
    if let importService = DataManager.makePreviewImportService() {
        ContentView(importService: importService)
            .importService(importService)
            .audioEngine(AudioEngineFacade())
            .libraryRepository(PreviewLibraryRepository())
    } else {
        Text("Preview unavailable")
    }
}
#endif
