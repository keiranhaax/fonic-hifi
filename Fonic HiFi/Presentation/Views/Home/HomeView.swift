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

    // AI recommendations
    private let recommendationService: RecommendationService
    @State private var timeBasedGreeting: TimeBasedGreeting?
    @State private var greetingTracks: [Track] = []
    @State private var greetingTask: Task<Void, Never>?

    // UI state
    @State private var loadPhase = HomeLoadPhase()
    @State private var hasLoadedOnce = false
    @State private var loadPresentation = HomeLoadPresentationState()
    @State private var loadRequestGate = HomeLoadRequestGate()
    @State private var refreshTask: Task<Void, Never>?
    @State private var revisionTracker = HomeLibraryRevisionTracker()
    @State private var isVisible = false
    @State private var selectedArtist: Artist?
    @Namespace private var albumZoomNamespace
    @State private var selectedAlbum: Album?
    @State private var selectedGenre: GenreSelection?

    private let logger = Log.logger(.presentation)

    init(recommendationService: RecommendationService) {
        self.recommendationService = recommendationService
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
                await loadData(showLoading: true)
                hasLoadedOnce = true
            }
            .onAppear {
                isVisible = true
                guard hasLoadedOnce else { return }
                refreshTask?.cancel()
                refreshTask = Task {
                    await loadData(showLoading: false)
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
        .onDisappear {
            isVisible = false
            refreshTask?.cancel()
            refreshTask = nil
            greetingTask?.cancel()
            greetingTask = nil
            loadRequestGate.invalidate()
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
        let collections = HomeCollection.madeForYou(
            mostListened: mostListened,
            favorites: favoriteTracks,
            rediscover: rediscoverTracks
        )
        let presence = HomeSectionPresence(
            sections: [
                !recentAdditions.spotlight.isEmpty, !collections.isEmpty, !artists.isEmpty,
                !recentAdditions.shelf.isEmpty, !continueListening.isEmpty, !genres.isEmpty,
                !albums.isEmpty, !recentlyPlayed.isEmpty,
            ],
            recommendationTitle: timeBasedGreeting.flatMap { greeting in
                greetingTracks.isEmpty ? nil : HomeRecommendationCopy(
                    greeting: greeting,
                    trackCount: greetingTracks.count,
                    locale: locale
                ).title
            }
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
                    HomeCollectionsSection(collections: collections) { tracks in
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

                if let greeting = timeBasedGreeting, let track = greetingTracks.first {
                    let copy = HomeRecommendationCopy(
                        greeting: greeting,
                        trackCount: greetingTracks.count,
                        locale: locale
                    )
                    Button {
                        playTaps += 1
                        playAlbum(greetingTracks, startIndex: greetingTracks.firstIndex(where: \.isAvailable) ?? 0)
                    } label: {
                        HomeFeatureCard(
                            track: track,
                            eyebrow: "For You",
                            title: copy.title,
                            subtitle: copy.subtitle,
                            isGeneratedOnDevice: copy.isGeneratedOnDevice
                        )
                    }
                    .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
                    .accessibilityLabel("Play your recommendations")
                    .accessibilityValue(Text(verbatim: copy.accessibilityValue))
                    .padding(.horizontal, DesignTokens.Spacing.large)
                    // The generated mix replaces the local one with a fade.
                    .contentTransition(.opacity)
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
        refreshTask?.cancel()
        refreshTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                return
            }
            await loadData(showLoading: false)
        }
    }

    private func loadData(showLoading: Bool) async {
        let request = loadRequestGate.begin()
        let hasContent = !isEmpty

        loadPhase.beginLibraryLoad(showLoading: showLoading)
        loadPresentation.beginRequest()

        defer {
            if loadRequestGate.isCurrent(request) {
                loadPhase.finishLibraryLoad()
            }
        }

        guard let dataManager else {
            if loadRequestGate.isCurrent(request) {
                loadPresentation.recordFailure(hasContent: hasContent)
            }
            return
        }
        revisionTracker.recordLoad(at: dataManager.libraryRevision)

        do {
            // Fresh library data
            let loadedRecentlyAdded = try await dataManager.getRecentlyAddedTracks(limit: 10)
            let loadedArtists = try await dataManager.getAllArtists(limit: 15)
            let loadedAlbums = try await dataManager.getAllAlbums(limit: 10)

            // Active library data
            let loadedRecentlyPlayed = try await dataManager.getRecentlyPlayedTracks(limit: 10)
            let loadedMostListened = try await dataManager.getMostListenedTracks(limit: 10)
            let loadedFavoriteTracks = try await dataManager.getFavoriteTracks(limit: 10)
                .map { $0.asTrackRepresentation() }

            guard !Task.isCancelled, loadRequestGate.isCurrent(request) else { return }

            recentlyAdded = loadedRecentlyAdded
            artists = loadedArtists
            albums = loadedAlbums
            recentlyPlayed = loadedRecentlyPlayed
            mostListened = loadedMostListened
            favoriteTracks = loadedFavoriteTracks
            loadPhase.finishLibraryLoad()

            scheduleGreetingLoad(
                request: request,
                dataManager: dataManager
            )

            // Complete secondary sections after the bounded shelves are visible.
            let loadedGenres = try await dataManager.getUniqueGenres()
            let loadedContinueListening = try await dataManager.continueListeningItems(
                limit: 3, positions: ListeningSessionService.ResumePoint.load(from: .standard)
            )
            let loadedRediscoverTracks = try await dataManager.getRediscoverTracks(limit: 10)
            guard !Task.isCancelled, loadRequestGate.isCurrent(request) else { return }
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
            guard loadRequestGate.isCurrent(request) else { return }
            loadPresentation.recordFailure(hasContent: !isEmpty)
        }
    }

    private func scheduleGreetingLoad(
        request: UInt,
        dataManager: DataManager
    ) {
        greetingTask?.cancel()
        greetingTask = nil

        loadPhase.beginGreetingLoad()
        greetingTask = Task { @MainActor in
            defer {
                if loadRequestGate.isCurrent(request) {
                    loadPhase.finishGreetingLoad()
                }
            }

            do {
                let candidates = try await dataManager.trackDataActor.getRecommendationCandidates(limit: 20)
                let localGreeting = recommendationService.fallbackTimeBasedGreeting(candidates: candidates)
                let localTracks = try dataManager.fetchTracks(by: localGreeting.trackIDs)
                let modelAvailable = localTracks.isEmpty
                    ? false
                    : await recommendationService.isFoundationModelsAvailable()
                guard !Task.isCancelled, loadRequestGate.isCurrent(request) else { return }

                // A result already generated for this part of the day and these
                // candidates is shown as is, with no second swap.
                if modelAvailable,
                   let cached = recommendationService.cachedTimeBasedGreeting(candidates: candidates) {
                    let cachedTracks = try dataManager.fetchTracks(by: cached.trackIDs)
                    if !cachedTracks.isEmpty {
                        timeBasedGreeting = cached
                        greetingTracks = cachedTracks
                        return
                    }
                }

                // The local mix shows at once when there is no card yet or the
                // model can't run. Otherwise the current card stays until the
                // new one is ready, with its tracks read again so a track
                // deleted meanwhile is neither shown nor played.
                let keptTracks = try timeBasedGreeting.map { try dataManager.fetchTracks(by: $0.trackIDs) } ?? []
                let interim = HomeGreetingCard.interim(
                    current: timeBasedGreeting,
                    keptTracks: keptTracks,
                    local: localGreeting,
                    localTracks: localTracks,
                    modelAvailable: modelAvailable
                )
                timeBasedGreeting = interim.greeting
                greetingTracks = interim.tracks

                // The model runs only for Home on screen; a hidden reload keeps
                // the local or cached card until Home appears again.
                guard modelAvailable, isVisible else { return }

                let sessions = try await dataManager.trackDataActor.getListeningSessions(limit: 50)
                let greeting = try await recommendationService.generateTimeBasedGreeting(
                    sessions: sessions,
                    candidates: candidates
                )
                try Task.checkCancellation()
                let tracks = try dataManager.fetchTracks(by: greeting.trackIDs)
                guard !tracks.isEmpty, loadRequestGate.isCurrent(request) else { return }
                timeBasedGreeting = greeting
                greetingTracks = tracks
            } catch is CancellationError {
                return
            } catch {
                logger.error(
                    "Home greeting load failed: \(error.localizedDescription, privacy: .private)"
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
        refreshTask = Task {
            await loadData(showLoading: isEmpty)
        }
    }

    private func dismissLoadFailure() {
        loadPresentation.clearFailure()
    }
}

/// Which Home sections are showing, and the For You card's title. Home
/// animates only when one of these changes.
private struct HomeSectionPresence: Equatable {
    let sections: [Bool]
    let recommendationTitle: String?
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
