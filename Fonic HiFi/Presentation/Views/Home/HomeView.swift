//
//  HomeView.swift
//  Fonic HiFi
//
//  iOS 26+ Home tab with data-driven sections
//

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

struct HomeLoadFailure: Equatable {
    enum Context: Equatable {
        case initial
        case refresh
    }

    let context: Context

    var title: String {
        switch context {
        case .initial:
            "Couldn't Load Home"
        case .refresh:
            "Home Couldn't Refresh"
        }
    }

    var message: String {
        switch context {
        case .initial:
            "Your library couldn't be loaded. Try again."
        case .refresh:
            "Your existing music is still available. Try refreshing again."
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
    @Environment(\.showingNowPlaying) private var showingNowPlaying
    @Environment(\.quickActions) private var quickActions

    // Fresh library state
    @State private var recentlyAdded: [Track] = []
    @State private var artists: [Artist] = []
    @State private var genres: [String] = []
    @State private var albums: [Album] = []

    // Active library state (existing)
    @State private var recentlyPlayed: [Track] = []
    @State private var mostListened: [Track] = []
    @State private var favoriteAlbums: [Album] = []

    // History-based sections
    @State private var continueListening: [Track] = []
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
    @State private var selectedArtist: Artist?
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
                    ProgressView("Loading your music...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadFailure = loadPresentation.failure,
                          loadFailure.context == .initial {
                    HomeLoadFailureView(failure: loadFailure) {
                        retryLoad()
                    }
                } else if isEmpty {
                    EmptyHomeView()
                } else {
                    contentView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { HomeArtworkBackground() }
            .navigationTitle("Home")
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbar {
                if let quickActions {
                    ToolbarItem(placement: .topBarTrailing) {
                        QuickActionsMenu(context: quickActions)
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
                guard hasLoadedOnce else { return }
                refreshTask?.cancel()
                refreshTask = Task {
                    await loadData(showLoading: false)
                }
            }
            .sheet(item: $selectedArtist) { artist in
                ArtistDetailView(artist: artist, onTrackTap: playTrack, onPlay: playAlbum, onShuffle: shuffleAlbum)
            }
            .sheet(item: $selectedAlbum) { album in
                AlbumSheetView(
                    album: album,
                    onTrackTap: { track in
                        playTrack(track)
                    },
                    onPlay: playAlbum,
                    onShuffle: shuffleAlbum
                )
            }
            .sheet(item: $selectedGenre) { selection in
                GenreTracksView(genre: selection.name)
            }
        }
        .onDisappear {
            refreshTask?.cancel()
            refreshTask = nil
            greetingTask?.cancel()
            greetingTask = nil
            loadRequestGate.invalidate()
        }
    }

    private var isEmpty: Bool {
        recentlyAdded.isEmpty && artists.isEmpty && genres.isEmpty && albums.isEmpty &&
        recentlyPlayed.isEmpty && mostListened.isEmpty && favoriteAlbums.isEmpty &&
        continueListening.isEmpty && rediscoverTracks.isEmpty
    }

    @ViewBuilder
    private var contentView: some View {
        ScrollView {
            VStack(spacing: DesignTokens.Spacing.xLarge) {
                VStack(spacing: DesignTokens.Spacing.medium) {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(Self.greeting(at: context.date))
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, DesignTokens.Spacing.large)
                    }

                    // The local spotlight stays above asynchronous recommendations.
                    if !recentlyAdded.isEmpty {
                        RecentlyAddedSection(tracks: recentlyAdded) { track in
                            playTrack(track)
                        }
                    }
                }

                if !homeCollections.isEmpty {
                    HomeCollectionsSection(collections: homeCollections) { tracks in
                        playAlbum(tracks, startIndex: 0)
                    }
                }

                // Your Artists
                if !artists.isEmpty {
                    ArtistsSection(artists: artists) { artist in
                        selectedArtist = artist
                    }
                }

                if !recentlyAdded.isEmpty {
                    HomeTrackShelf(title: "Recently Added", tracks: recentlyAdded, onTrackTap: playTrack)
                }

                if let greeting = timeBasedGreeting, let track = greetingTracks.first {
                    Button { playAlbum(greetingTracks, startIndex: 0) } label: {
                        HomeFeatureCard(
                            track: track,
                            eyebrow: "For You",
                            title: greeting.greeting,
                            subtitle: greeting.moodDescription
                        )
                    }
                    .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
                    .accessibilityLabel("Play your recommendations")
                    .padding(.horizontal, DesignTokens.Spacing.large)
                }

                if !continueListening.isEmpty {
                    ContinueListeningSection(tracks: continueListening, onPlay: playTrack)
                }

                // Browse by Genre
                if !genres.isEmpty {
                    GenresSection(genres: genres) { genre in
                        selectedGenre = GenreSelection(name: genre)
                    }
                }

                // Albums
                if !albums.isEmpty {
                    AlbumsSection(
                        title: "Albums",
                        albums: albums,
                        onAlbumTap: { album in
                            selectedAlbum = album
                        }
                    )
                }

                // Recently Played (if user has history)
                if !recentlyPlayed.isEmpty {
                    HomeSection(title: "Recently Played") {
                        CarouselView(tracks: recentlyPlayed, onTrackTap: playTrack)
                    }
                }

                // Most Listened (if user has history)
                if !mostListened.isEmpty {
                    HomeSection(title: "Most Listened") {
                        CarouselView(tracks: mostListened, onTrackTap: playTrack)
                    }
                }

                // Rediscover (if has neglected tracks)
                if !rediscoverTracks.isEmpty {
                    RediscoverSection(tracks: rediscoverTracks) { track in
                        playTrack(track)
                    }
                }

                // Favorite Albums
                if !favoriteAlbums.isEmpty {
                    AlbumsSection(
                        title: "Favorite Albums",
                        albums: favoriteAlbums,
                        onAlbumTap: { album in
                            selectedAlbum = album
                        }
                    )
                }
            }
            .padding(.top, DesignTokens.Spacing.xSmall)
            .padding(.bottom, DesignTokens.Spacing.small)
        }
    }

    private static func greeting(at date: Date) -> LocalizedStringKey {
        switch Calendar.current.component(.hour, from: date) {
        case 5..<12: "Good morning"
        case 12..<18: "Good afternoon"
        default: "Good evening"
        }
    }

    private var homeCollections: [HomeCollection] {
        let favorites = favoriteAlbums.flatMap(\.tracks)
        return [
            HomeCollection(
                id: "mix", title: "My Mix", subtitle: "From your library",
                tracks: mostListened.isEmpty ? recentlyAdded : mostListened
            ),
            HomeCollection(
                id: "favorites", title: "Favorites", subtitle: "Albums you love", tracks: favorites
            ),
            HomeCollection(
                id: "rediscover", title: "Rediscover", subtitle: "Worth another listen", tracks: rediscoverTracks
            ),
            HomeCollection(
                id: "recent", title: "Recent Finds", subtitle: "New to your library", tracks: recentlyAdded
            ),
        ].filter { !$0.tracks.isEmpty }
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

        do {
            // Fresh library data
            let loadedRecentlyAdded = try await dataManager.getRecentlyAddedTracks(limit: 10)
            let loadedArtists = try await dataManager.getAllArtists(limit: 15)
            let loadedAlbums = try await dataManager.getAllAlbums(limit: 10)

            // Active library data
            let loadedRecentlyPlayed = try await dataManager.getRecentlyPlayedTracks(limit: 10)
            let loadedMostListened = try await dataManager.getMostListenedTracks(limit: 10)
            let loadedFavoriteAlbums = try await dataManager.getFavoriteAlbums(limit: 10)

            guard !Task.isCancelled, loadRequestGate.isCurrent(request) else { return }

            recentlyAdded = loadedRecentlyAdded
            artists = loadedArtists
            albums = loadedAlbums
            recentlyPlayed = loadedRecentlyPlayed
            mostListened = loadedMostListened
            favoriteAlbums = loadedFavoriteAlbums
            loadPhase.finishLibraryLoad()

            scheduleGreetingLoad(
                request: request,
                dataManager: dataManager
            )

            // Complete secondary sections after the bounded shelves are visible.
            let loadedGenres = try await dataManager.getUniqueGenres()
            let loadedContinueListening = try await dataManager.getContinueListeningTracks(limit: 3)
            let loadedRediscoverTracks = try await dataManager.getRediscoverTracks(limit: 10)
            guard !Task.isCancelled, loadRequestGate.isCurrent(request) else { return }
            genres = loadedGenres
            continueListening = loadedContinueListening
            rediscoverTracks = loadedRediscoverTracks

            // Pre-cache visible album artwork colors for smoother overlay theming work.
            let albumsToPrewarm = Array((loadedAlbums + loadedFavoriteAlbums).prefix(12))
            Task(priority: .utility) {
                await DominantColorService.shared.prewarmColorCache(for: albumsToPrewarm)
            }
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
                guard !Task.isCancelled, loadRequestGate.isCurrent(request) else { return }

                timeBasedGreeting = localTracks.isEmpty ? nil : localGreeting
                greetingTracks = localTracks

                guard !localTracks.isEmpty,
                      await recommendationService.isFoundationModelsAvailable()
                else {
                    return
                }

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
        guard let startIndex = tracks.indices.randomElement() else { return }
        playCollection(tracks, startIndex: startIndex, shuffled: true)
    }

    /// The facade replaces the queue only once the chosen track has started.
    private func playCollection(_ tracks: [Track], startIndex: Int, shuffled: Bool) {
        Task {
            do {
                try await audioEngine.playCollection(tracks, startIndex: startIndex, shuffled: shuffled)
                showingNowPlaying.wrappedValue = true
            } catch is CancellationError {
                return
            } catch {
                logger.error("Home collection playback failed: \(error.localizedDescription, privacy: .private)")
                audioEngine.reportPlaybackControlError(error)
            }
        }
    }

    private func playTrack(_ track: Track) {
        Task {
            do {
                try await audioEngine.play(track: track)
                showingNowPlaying.wrappedValue = true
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

private struct GenreSelection: Identifiable {
    let name: String

    var id: String {
        name
    }
}

// MARK: - Supporting Views

private struct HomeSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            Text(title)
                .font(.title2.bold())
                .padding(.horizontal)

            content
        }
    }
}

private struct EmptyHomeView: View {
    var body: some View {
        VStack(spacing: DesignTokens.Spacing.large) {
            Image(systemName: "music.note.house")
                .font(.system(size: 60))
                .foregroundStyle(.tertiary)
            Text("Welcome to Fonic HiFi")
                .font(.title3.bold())
            Text("Import music to see your library here")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minHeight: 300)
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
        .glassSurface(style: .standard, cornerRadius: DesignTokens.CornerRadius.medium)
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
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Play \(track.title) by \(track.artist)")
                }
            }
            .padding(.horizontal)
        }
    }
}

private struct TrackCardView: View {
    let track: Track

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.medium) {
            LazyArtworkView(track: track, size: 50, cornerRadius: 6)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.callout.bold())
                    .lineLimit(1)

                Text(track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()
        }
        .frame(width: 250)
        .padding(DesignTokens.Spacing.small)
        .glassSurface(style: .standard, cornerRadius: DesignTokens.CornerRadius.medium)
    }
}

#Preview {
    HomeView(recommendationService: RecommendationService())
        .audioEngine(AudioEngineFacade())
}
