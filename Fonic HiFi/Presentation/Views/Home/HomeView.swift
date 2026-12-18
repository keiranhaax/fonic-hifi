//
//  HomeView.swift
//  Fonic HiFi
//
//  iOS 26+ Home tab with data-driven sections
//

import Combine
import OSLog
import SwiftData
import SwiftUI

@MainActor
struct HomeLoadRequestGate {
    private(set) var generation: UInt = 0

    mutating func begin() -> UInt {
        generation &+= 1
        return generation
    }

    func isCurrent(_ request: UInt) -> Bool {
        request == generation
    }

    mutating func invalidate() {
        generation &+= 1
    }
}

/// Decides when a library change reloads Home. Each load records the revision
/// it reads, so the publisher's replay of that revision is skipped. Every newer
/// revision reloads, on screen or not: Home holds live models, and one that
/// another context deleted stays readable (and stale) in Home's state until a
/// reload replaces it.
struct HomeLibraryRevisionTracker: Equatable {
    private(set) var loadedRevision: UInt64?

    mutating func recordLoad(at revision: UInt64) {
        loadedRevision = revision
    }

    /// Whether a quiet reload should follow `revision`. Nothing reloads before
    /// the first load has started, since that load reads the current library.
    mutating func shouldReload(for revision: UInt64) -> Bool {
        guard let loadedRevision, revision != loadedRevision else { return false }
        self.loadedRevision = revision
        return true
    }
}

struct HomeLoadFailure: Equatable {
    enum Context: Equatable {
        case initial
        case refresh
    }

    let context: Context

    var title: String {
        switch context {
        case .initial:
            String(localized: "Couldn't Load Home", comment: "Home load failure title when nothing could be shown")
        case .refresh:
            String(localized: "Home Couldn't Refresh", comment: "Home refresh failure title over existing content")
        }
    }

    var message: String {
        switch context {
        case .initial:
            String(localized: "Your library couldn't be loaded. Try again.", comment: "Home load failure message")
        case .refresh:
            String(
                localized: "Your existing music is still available. Try refreshing again.",
                comment: "Home refresh failure message; the shown content stays"
            )
        }
    }
}

struct HomeLoadPresentationState: Equatable {
    private(set) var failure: HomeLoadFailure?

    mutating func beginRequest() {
        failure = nil
    }

    mutating func recordFailure(hasContent: Bool) {
        failure = HomeLoadFailure(context: hasContent ? .refresh : .initial)
    }

    mutating func clearFailure() {
        failure = nil
    }
}

struct HomeLoadPhase: Equatable {
    enum Phase: Equatable {
        case idle
        case loading
        case ready
    }

    private(set) var library: Phase = .loading
    private(set) var greeting: Phase = .idle

    var blocksHomeContent: Bool {
        library == .loading
    }

    mutating func beginLibraryLoad(showLoading: Bool) {
        if showLoading {
            library = .loading
        }
    }

    mutating func finishLibraryLoad() {
        library = .ready
    }

    mutating func beginGreetingLoad() {
        greeting = .loading
    }

    mutating func finishGreetingLoad() {
        greeting = .ready
    }
}

@MainActor
struct HomeView: View {
    @Environment(\.dataManager) private var dataManager
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.quickActions) private var quickActions
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Fresh library state
    @State private var recentlyAdded: [Track] = []
    @State private var artists: [Artist] = []
    @State private var genres: [String] = []
    @State private var albums: [Album] = []

    // Active library state (existing)
    @State private var recentlyPlayed: [Track] = []
    @State private var mostListened: [Track] = []
    /// Hearted tracks, as display copies of the data layer's favorite query.
    @State private var favoriteTracks: [Track] = []

    // History-based sections
    @State private var continueListening: [Track] = []
    @State private var resumeTimes: [UUID: TimeInterval] = [:]
    @State private var playTaps = 0
    @State private var rediscoverTracks: [Track] = []

    // The on-device mix at the head of Made for You
    private let recommendationService: RecommendationService
    @State private var mixTask: Task<Void, Never>?

    // UI state
    @State private var loadPhase = HomeLoadPhase()
    @State private var hasLoadedOnce = false
    @State private var loadPresentation = HomeLoadPresentationState()
    @State private var loads = HomeLoadCoordinator<Track>()
    @State private var refreshTask: Task<Void, Never>?
    @State private var revisionTracker = HomeLibraryRevisionTracker()
    @State private var isVisible = false
    @State private var selectedArtist: Artist?
    @Namespace private var albumZoomNamespace
    @State private var selectedAlbum: Album?
    @State private var selectedGenre: GenreSelection?

    private let logger = Log.logger(.presentation)

    /// The root opened the standalone New Playlist sheet over Home: the mix's
    /// model work pauses for the sheet's request and resumes after it closes.
    private let isMixGenerationPaused: Bool

    init(recommendationService: RecommendationService, isMixGenerationPaused: Bool = false) {
        self.recommendationService = recommendationService
        self.isMixGenerationPaused = isMixGenerationPaused
    }

    var body: some View {
        NavigationStack {
            Group {
                if loadPhase.blocksHomeContent {
                    ProgressView("Loading your music…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadFailure = loadPresentation.failure,
                          loadFailure.context == .initial {
                    HomeLoadFailureView(failure: loadFailure) {
                        retryLoad()
                    }
                } else if isEmpty {
                    EmptyHomeView(quickActions: quickActions)
                } else {
                    contentView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Home's track rows present the shared menu's sheets from here.
            .trackActionsHost()
            .hapticFeedback(.impact(weight: .light), trigger: playTaps)
            .background { HomeArtworkBackground() }
            .navigationTitle("Home")
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbar {
                if let quickActions {
                    ToolbarItem(placement: .topBarTrailing) {
                        // Toolbar glyphs stay neutral like the system back button.
                        QuickActionsMenu(context: quickActions)
                            .tint(.primary)
                    }
                }
            }
            .safeAreaInset(edge: .top) {
                if let loadFailure = loadPresentation.failure,
                   loadFailure.context == .refresh,
                   !isEmpty {
                    HomeRefreshFailureBanner(
                        failure: loadFailure,
                        onRetry: retryLoad,
                        onDismiss: dismissLoadFailure
                    )
                }
            }
            .task {
                guard !hasLoadedOnce else { return }
                await loadData(request: startLoad(blocking: true), showLoading: true)
                hasLoadedOnce = true
            }
            .onAppear {
                isVisible = true
                guard hasLoadedOnce else { return }
                openWaitingMix()
                refreshTask?.cancel()
                let request = startLoad(blocking: false)
                refreshTask = Task {
                    await loadData(request: request, showLoading: false)
                }
            }
            // An import or library edit (for example from the empty state's
            // Import Music, or a removal elsewhere) refreshes Home in place.
            // Hidden Home reloads too, so it never comes back showing albums,
            // artists or tracks that were deleted meanwhile.
            .onReceive(libraryRevisionPublisher) { revision in
                guard revisionTracker.shouldReload(for: revision) else { return }
                scheduleLibraryChangeRefresh()
            }
            .sheet(item: $selectedArtist) { artist in
                ArtistDetailView(artist: artist, onPlay: playAlbum, onShuffle: shuffleAlbum)
            }
            .sheet(item: $selectedAlbum) { album in
                AlbumSheetView(album: album, onPlay: playAlbum, onShuffle: shuffleAlbum)
                    .navigationTransition(.zoom(sourceID: album.id, in: albumZoomNamespace))
            }
            .sheet(item: $selectedGenre) { selection in
                GenreTracksView(genre: selection.name)
            }
        }
        .onChange(of: isMixGenerationPaused) { _, paused in
            if paused {
                guard isVisible else { return }
                refreshTask?.cancel()
                refreshTask = nil
                mixTask?.cancel()
                mixTask = nil
                loads.pause()
            } else if loads.resume(), isVisible {
                // The sheet never took Home off screen. A deferred opening
                // still waits for onAppear, even if this refresh hits cache.
                refreshTask?.cancel()
                let request = startLoad(blocking: false)
                refreshTask = Task {
                    await loadData(request: request, showLoading: false)
                }
            }
        }
        .onDisappear {
            isVisible = false
            refreshTask?.cancel()
            refreshTask = nil
            mixTask?.cancel()
            mixTask = nil
            loads.disappear()
        }
    }

    private var isEmpty: Bool {
        recentlyAdded.isEmpty && artists.isEmpty && genres.isEmpty && albums.isEmpty &&
        recentlyPlayed.isEmpty && mostListened.isEmpty && favoriteTracks.isEmpty &&
        continueListening.isEmpty && rediscoverTracks.isEmpty
    }

    /// Every library set appears once: the newest additions lead the
    /// spotlight and the shelf continues after them, while most played,
    /// favorite, and rediscover tracks live only in Made for You.
    @ViewBuilder
    private var contentView: some View {
        let recentAdditions = HomeRecentAdditions(
            tracks: recentlyAdded,
            spotlightLimit: HomeRecentAdditions.spotlightLimit(
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
            )
        )
        let collections = madeForYouCollections
        let presence = HomeSectionPresence(
            sections: [
                !recentAdditions.spotlight.isEmpty, !collections.isEmpty, !artists.isEmpty,
                !recentAdditions.shelf.isEmpty, !continueListening.isEmpty, !genres.isEmpty,
                !albums.isEmpty, !recentlyPlayed.isEmpty,
            ],
            mixPhase: loads.mixSlot.phase
        )

        ScrollView {
            VStack(spacing: DesignTokens.Spacing.xLarge) {
                VStack(spacing: DesignTokens.Spacing.medium) {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(HomeGreeting.title(at: context.date))
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, DesignTokens.Spacing.large)
                    }

                    // The local spotlight stays above asynchronous recommendations.
                    if !recentAdditions.spotlight.isEmpty {
                        RecentlyAddedSection(tracks: recentAdditions.spotlight) { track in
                            playTrack(track)
                        }
                        .transition(.opacity)
                    }
                }

                if !collections.isEmpty {
                    HomeCollectionsSection(collections: collections, onPlayGenerated: playGeneratedMix) { tracks in
                        playTaps += 1
                        playAlbum(tracks, startIndex: tracks.firstIndex(where: \.isAvailable) ?? 0)
                    }
                    .transition(.opacity)
                }

                // Your Artists
                if !artists.isEmpty {
                    ArtistsSection(artists: artists) { artist in
                        selectedArtist = artist
                    }
                    .transition(.opacity)
                }

                if !recentAdditions.shelf.isEmpty {
                    HomeTrackShelf(title: "Recently Added", tracks: recentAdditions.shelf, onTrackTap: playTrack)
                        .transition(.opacity)
                }

                if !continueListening.isEmpty {
                    ContinueListeningSection(tracks: continueListening, positions: resumeTimes) { track in
                        startTrack(track, position: resumeTimes[track.id])
                    }
                        .transition(.opacity)
                }

                // Browse by Genre
                if !genres.isEmpty {
                    GenresSection(genres: genres) { genre in
                        selectedGenre = GenreSelection(name: genre)
                    }
                    .transition(.opacity)
                }

                // Albums
                if !albums.isEmpty {
                    AlbumsSection(
                        title: "Albums",
                        albums: albums,
                        albumZoomNamespace: albumZoomNamespace,
                        onAlbumTap: { album in
                            selectedAlbum = album
                        }
                    )
                    .transition(.opacity)
                }

                // Recently Played (if user has history)
                if !recentlyPlayed.isEmpty {
                    HomeSection(title: "Recently Played") {
                        CarouselView(tracks: recentlyPlayed, onTrackTap: playTrack)
                    }
                    .transition(.opacity)
                }
            }
            .padding(.top, DesignTokens.Spacing.xSmall)
            .padding(.bottom, DesignTokens.Spacing.small)
            // A section that arrives after the first paint fades in, and the
            // sections below it move down instead of jumping.
            .animation(reduceMotion ? nil : .smooth, value: presence)
        }
        // The hero scrolls under the bar, so the bar fades it out softly
        // rather than cutting it off with a hard-edged band.
        .scrollEdgeEffectStyle(.soft, for: .top)
    }

    private var libraryRevisionPublisher: AnyPublisher<UInt64, Never> {
        guard let dataManager else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return dataManager.$libraryRevision.eraseToAnyPublisher()
    }

    /// Imports and enrichment change the library in bursts, so a short pause
    /// lets one quiet reload cover the burst.
    private func scheduleLibraryChangeRefresh() {
        // While the first load blocks Home its reads stay valid; one refresh
        // follows it.
        guard case let .refresh(request) = loads.revisionArrived() else { return }
        mixTask?.cancel()
        mixTask = nil
        scheduleRefresh(request)
    }

    /// Runs load `request` after a short pause, so one quiet reload covers a
    /// burst of changes.
    private func scheduleRefresh(_ request: UInt) {
        refreshTask?.cancel()
        refreshTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                endLoad(request)
                return
            }
            await loadData(request: request, showLoading: false)
        }
    }

    /// Every exit of load `request` comes here; a follow-up it was owed runs.
    private func endLoad(_ request: UInt) {
        guard let followUp = loads.loadEnded(request) else { return }
        mixTask?.cancel()
        mixTask = nil
        scheduleRefresh(followUp)
    }

    /// Begins a load at once, even one that waits before reading, so the last
    /// load's mix work stops here and a placeholder passes to the new load.
    private func startLoad(blocking: Bool) -> UInt {
        mixTask?.cancel()
        mixTask = nil
        return loads.beginLoad(blocking: blocking)
    }

    private func loadData(request: UInt, showLoading: Bool) async {
        guard loads.isCurrent(request) else {
            endLoad(request)
            return
        }
        let hasContent = !isEmpty

        loadPhase.beginLibraryLoad(showLoading: showLoading)
        loadPresentation.beginRequest()

        defer {
            if loads.isCurrent(request) {
                loadPhase.finishLibraryLoad()
            }
            endLoad(request)
        }

        guard let dataManager else {
            if loads.isCurrent(request) {
                loadPresentation.recordFailure(hasContent: hasContent)
            }
            return
        }
        revisionTracker.recordLoad(at: dataManager.libraryRevision)

        do {
            // Fresh library data
            let loadedRecentlyAdded = try await dataManager.getRecentlyAddedTracks(limit: 10)
            try checkCurrent(request)
            let loadedArtists = try await dataManager.getAllArtists(limit: 15)
            try checkCurrent(request)
            let loadedAlbums = try await dataManager.getAllAlbums(limit: 10)
            try checkCurrent(request)

            // Active library data
            let loadedRecentlyPlayed = try await dataManager.getRecentlyPlayedTracks(limit: 10)
            try checkCurrent(request)
            let loadedMostListened = try await dataManager.getMostListenedTracks(limit: 10)
            try checkCurrent(request)
            let loadedFavoriteTracks = try await dataManager.getFavoriteTracks(limit: 10)
                .map { $0.asTrackRepresentation() }
            try checkCurrent(request)

            // The mix's slot is decided here, so Made for You first appears
            // with it instead of moving when it arrives. A failed mix read
            // keeps the shelves.
            let mix = try await mixLoad(request: request, dataManager: dataManager)
                .run(current: loads.mixSlot.mix, currentTracks: loads.mixSlot.tracks)
            try checkCurrent(request)

            let rowOnScreen = isMadeForYouOnScreen
            recentlyAdded = loadedRecentlyAdded
            artists = loadedArtists
            albums = loadedAlbums
            recentlyPlayed = loadedRecentlyPlayed
            mostListened = loadedMostListened
            favoriteTracks = loadedFavoriteTracks
            loads.publish(request, mix: mix.outcome, kept: mix.kept, rowOnScreen: rowOnScreen)
            loadPhase.finishLibraryLoad()

            if case .generating = mix.outcome, let inputs = mix.inputs {
                scheduleMixGeneration(request: request, inputs: inputs, dataManager: dataManager)
            }

            // Complete secondary sections after the bounded shelves are visible.
            let loadedGenres = try await dataManager.getUniqueGenres()
            try checkCurrent(request)
            let loadedContinueListening = try await dataManager.continueListeningItems(
                limit: 3, positions: ListeningSessionService.ResumePoint.load(from: .standard)
            )
            try checkCurrent(request)
            let loadedRediscoverTracks = try await dataManager.getRediscoverTracks(limit: 10)
            try checkCurrent(request)
            genres = loadedGenres
            continueListening = loadedContinueListening.map(\.track)
            resumeTimes = Dictionary(uniqueKeysWithValues: loadedContinueListening.compactMap { item in
                item.position.map { (item.track.id, $0) }
            })
            rediscoverTracks = loadedRediscoverTracks
        } catch is CancellationError {
            return
        } catch {
            logger.error("Home library load failed: \(error.localizedDescription, privacy: .private)")
            guard !Task.isCancelled, loads.isCurrent(request) else { return }
            loadPresentation.recordFailure(hasContent: !isEmpty)
        }
    }

    /// A superseded or cancelled load stops at its next check.
    private func checkCurrent(_ request: UInt) throws {
        try Task.checkCancellation()
        guard loads.isCurrent(request) else { throw CancellationError() }
    }

    private func mixLoad(request: UInt, dataManager: DataManager) -> HomeMixLoad<Track> {
        HomeMixLoad(
            isModelAvailable: { await recommendationService.isFoundationModelsAvailable() },
            readCandidates: { try await dataManager.trackDataActor.getHomeMixCandidates(limit: 20) },
            readSessions: { try await dataManager.trackDataActor.getListeningSessions(limit: 50) },
            cachedMix: { sessions, candidates in
                recommendationService.cachedTimeBasedGreeting(sessions: sessions, candidates: candidates)
            },
            resolve: { ids in try dataManager.fetchMixTracks(by: ids) },
            canRunModel: { isVisible && !loads.isPaused },
            checkCurrent: { try checkCurrent(request) },
            report: { error in
                logger.error("Home mix read failed: \(error.localizedDescription, privacy: .private)")
            }
        )
    }

    private func scheduleMixGeneration(
        request: UInt,
        inputs: HomeMixInputs,
        dataManager: DataManager
    ) {
        mixTask?.cancel()
        loadPhase.beginGreetingLoad()
        mixTask = Task { @MainActor in
            defer {
                if loads.isCurrent(request) {
                    loadPhase.finishGreetingLoad()
                }
                loads.mixSlot.endGeneration(request)
            }

            var result: TimeBasedGreeting?
            var resolved: [Track] = []
            do {
                let greeting = try await recommendationService.generateTimeBasedGreeting(
                    sessions: inputs.sessions,
                    candidates: inputs.candidates
                )
                try checkCurrent(request)
                // Home shows no tile for the local fallback.
                if greeting.source == .onDeviceModel {
                    resolved = try dataManager.fetchMixTracks(by: greeting.trackIDs)
                    result = greeting
                }
            } catch is CancellationError {
                return
            } catch {
                logger.error("Home mix generation failed: \(error.localizedDescription, privacy: .private)")
                guard !Task.isCancelled, loads.isCurrent(request) else { return }
            }
            loads.mixSlot.applyGeneration(result, resolved: resolved, request: request, rowOnScreen: isMadeForYouOnScreen)
        }
    }

    /// A mix that was ready while the row was on screen opens as Home
    /// appears, before that appearance's refresh starts.
    private func openWaitingMix() {
        guard let dataManager, let waitingMix = loads.mixSlot.waitingMix else { return }
        do {
            loads.mixSlot.openWaitingMix(resolved: try dataManager.fetchMixTracks(by: waitingMix.trackIDs))
        } catch {
            logger.error("Home mix lookup failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Plays the mix's tracks read again, in order, once; the slot closes if
    /// no model pick is left. A failed read leaves the queue as it was.
    private func playGeneratedMix() {
        guard let dataManager else { return }
        let survivors: [Track]
        do {
            survivors = try loads.mixSlot.tap { ids in try dataManager.fetchMixTracks(by: ids) }
        } catch {
            logger.error("Home mix lookup failed: \(error.localizedDescription, privacy: .private)")
            audioEngine.reportPlaybackControlError(error)
            return
        }
        guard !survivors.isEmpty else { return }
        playTaps += 1
        playAlbum(survivors, startIndex: 0)
    }

    /// Made for You is showing on visible Home, so opening the mix's slot
    /// would move the tiles under a finger.
    private var isMadeForYouOnScreen: Bool {
        isVisible && !loadPhase.blocksHomeContent && loadPresentation.failure?.context != .initial
            && !isEmpty && !madeForYouCollections.isEmpty
    }

    private var madeForYouCollections: [HomeCollection] {
        HomeCollection.madeForYou(
            generated: generatedMixTile,
            mostListened: mostListened,
            favorites: favoriteTracks,
            rediscover: rediscoverTracks
        )
    }

    private var generatedMixTile: HomeGeneratedMixTile? {
        switch loads.mixSlot.phase {
        case .absent:
            nil
        case .pending:
            .pending
        case .playable:
            loads.mixSlot.mix.map { mix in
                .playable(
                    HomeGeneratedMixCopy(mix: mix, trackCount: loads.mixSlot.tracks.count, locale: locale),
                    tracks: loads.mixSlot.tracks
                )
            }
        }
    }

    /// "Play" entry points always play in collection order.
    private func playAlbum(_ tracks: [Track], startIndex: Int) {
        guard tracks.indices.contains(startIndex) else { return }
        playCollection(tracks, startIndex: startIndex, shuffled: false)
    }

    /// "Shuffle" starts the shuffled traversal at the chosen track, so every
    /// other track follows it and none is skipped.
    private func shuffleAlbum(_ tracks: [Track]) {
        guard let startIndex = tracks.indices.filter({ tracks[$0].isAvailable }).randomElement()
            ?? tracks.indices.randomElement() else { return }
        playCollection(tracks, startIndex: startIndex, shuffled: true)
    }

    /// The facade replaces the queue only once the chosen track has started.
    /// Playback stays on Home; the mini player shows the new track.
    private func playCollection(_ tracks: [Track], startIndex: Int, shuffled: Bool) {
        Task {
            do {
                try await audioEngine.playCollection(tracks, startIndex: startIndex, shuffled: shuffled)
            } catch is CancellationError {
                return
            } catch {
                logger.error("Home collection playback failed: \(error.localizedDescription, privacy: .private)")
                audioEngine.reportPlaybackControlError(error)
            }
        }
    }

    private func playTrack(_ track: Track) {
        startTrack(track, position: nil)
    }

    private func startTrack(_ track: Track, position: TimeInterval?) {
        playTaps += 1
        Task {
            do {
                try await audioEngine.play(track: track, startingAt: position)
            } catch is CancellationError {
                // A newer playback request superseded this one.
                return
            } catch {
                logger.error("Home track playback failed: \(error.localizedDescription, privacy: .private)")
                audioEngine.reportPlaybackControlError(error)
            }
        }
    }

    private func retryLoad() {
        refreshTask?.cancel()
        let showLoading = isEmpty
        let request = startLoad(blocking: showLoading)
        refreshTask = Task {
            await loadData(request: request, showLoading: showLoading)
        }
    }

    private func dismissLoadFailure() {
        loadPresentation.clearFailure()
    }
}

/// Which Home sections are showing, and the state of the mix's slot. Home
/// animates only when one of these changes.
private struct HomeSectionPresence: Equatable {
    let sections: [Bool]
    let mixPhase: HomeMixSlot<Track>.Phase
}

private struct GenreSelection: Identifiable {
    let name: String

    var id: String {
        name
    }
}

// MARK: - Supporting Views

private struct HomeSection<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            HomeSectionHeader(title: title)

            content
        }
    }
}

/// Shown when the library has nothing to feature; the import action is the
/// same one the Quick Actions menu offers.
private struct EmptyHomeView: View {
    let quickActions: QuickActionsContext?

    var body: some View {
        ContentUnavailableView {
            Label("Welcome to Fonic HiFi", systemImage: "music.note.house")
        } description: {
            Text("Import music to see your library here")
        } actions: {
            if let quickActions {
                Button("Import Music", systemImage: "square.and.arrow.down") {
                    quickActions.select(.importMusic)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(quickActions.availability.isImportDisabled)
            }
        }
    }
}

private struct HomeLoadFailureView: View {
    let failure: HomeLoadFailure
    let onRetry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(failure.title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(failure.message)
        } actions: {
            Button("Try Again", action: onRetry)
                .buttonStyle(.borderedProminent)
        }
        .accessibilityIdentifier("HomeLoadError")
    }
}

private struct HomeRefreshFailureBanner: View {
    let failure: HomeLoadFailure
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
            Label(failure.title, systemImage: "exclamationmark.triangle")
                .font(.headline)

            Text(failure.message)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            HStack(spacing: DesignTokens.Spacing.small) {
                Button("Try Again", action: onRetry)
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)

                Button("Dismiss", action: onDismiss)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
            }
        }
        .padding(DesignTokens.Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(cornerRadius: DesignTokens.CornerRadius.medium)
        .padding(.horizontal)
        .padding(.top, DesignTokens.Spacing.small)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HomeRefreshError")
    }
}

private struct CarouselView: View {
    let tracks: [Track]
    let onTrackTap: (Track) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignTokens.Spacing.medium) {
                ForEach(tracks) { track in
                    Button { onTrackTap(track) } label: {
                        TrackCardView(track: track)
                    }
                    .buttonStyle(PlaybackPressStyle(pressedScale: 0.97))
                    .contextMenu { TrackActionsMenu(track: TrackActionTarget(track)) }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Play \(track.title) by \(track.artist)")
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.large)
        }
    }
}

private struct TrackCardView: View {
    let track: Track
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.medium) {
            LazyArtworkView(track: track, size: 50, cornerRadius: 6)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.callout.bold())
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)

                Text(track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            }

            Spacer()
        }
        .frame(width: 250)
        .padding(DesignTokens.Spacing.small)
        .homeCardSurface()
    }
}

#Preview {
    HomeView(recommendationService: RecommendationService())
        .audioEngine(AudioEngineFacade())
}
