//
//  FonicHiFiApp.swift
//  Fonic HiFi
//
//  Created by Keiran on 5/27/25.
//

import AVFAudio
import OSLog
import SwiftData
import SwiftUI

@main
struct FonicHiFiApp: App {
    // MARK: - Properties

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(MetadataEnrichmentService.preferenceKey) private var automaticMetadataEnrichment = false
    @AppStorage(MetadataEnrichmentService.musicBrainzPreferenceKey) private var musicBrainzMetadataEnrichment = false
    @AppStorage(MetadataEnrichmentService.musicKitPreferenceKey) private var musicKitMetadataEnrichment = false
    @AppStorage(LoudnessAnalysisCoordinator.preferenceKey) private var loudnessAnalysisEnabled = false
    @State private var artworkRevision: UInt64 = 0

    private let dataManager: DataManager?
    private let audioService: AudioEngineFacade
    private let importService: LibraryImportService?
    private let artworkService: ArtworkService?
    private let widgetCoordinator: WidgetDataCoordinator?

    @State private var launchError: LaunchError?
    @State private var showInitializationError: Bool
    @State private var isLaunchPreparationComplete = false
    /// The audio system failed to start at launch. This is separate from the
    /// data fallback: it says nothing about storage, and it clears once
    /// playback initializes.
    @State private var audioStartupFailed = false

    private let logger = Log.logger(.app)
    private let fallbackError: DataManagerError?

    // App launch time tracking
    private let appLaunchStartTime = Date()
    private let performanceMonitor = PerformanceMonitor()

    // MARK: - Initialization

    init() {
        // Create logger early for error reporting
        let initLogger = Log.logger(.appLifecycle)

        let resolution = FonicHiFiApp.resolveInitialization(
            performanceMonitor: performanceMonitor,
            initLogger: initLogger,
        )

        dataManager = resolution.dataManager
        audioService = resolution.audioService
        importService = resolution.importService
        artworkService = resolution.artworkService
        widgetCoordinator = resolution.widgetCoordinator
        fallbackError = resolution.fallbackError
        if let resolvedDataManager = resolution.dataManager {
            resolution.audioService.configureSessionTracking(
                dataActor: resolvedDataManager.trackDataActor
            )
            resolution.audioService.setLoudnessProfileProvider(resolvedDataManager.loudnessAnalysisStore)
        }
        if let resolvedDataManager = resolution.dataManager, resolution.importService != nil {
            // Widget and Live Activity intents can launch the app in the background
            // without a scene, so the view task below may never run. Configure the
            // provider here; intents initialize the engine themselves.
            let intentLogger = Log.logger(.app)
            IntentDependencyProvider.shared.configure(
                audioEngine: resolution.audioService,
                widgetCoordinator: resolution.widgetCoordinator,
                launchPreparation: { [weak resolvedDataManager] engine in
                    guard let resolvedDataManager else { return }
                    await FonicHiFiApp.restoreRecentTrackIfNeeded(
                        audioService: engine,
                        dataManager: resolvedDataManager,
                        logger: intentLogger
                    )
                }
            )
        }

        var launchError = resolution.launchError
        let showInitializationError = resolution.showInitializationError
        let resolvedDataManager = resolution.dataManager

        _launchError = State(initialValue: launchError)
        _showInitializationError = State(initialValue: showInitializationError)

        if resolvedDataManager == nil {
            if launchError == nil {
                let fallbackMessage = fallbackError?.localizedDescription
                    ?? String(localized: "Fonic HiFi could not initialize a recovery data store.")
                let fallbackLaunchError = LaunchError(message: fallbackMessage)
                launchError = fallbackLaunchError
                _launchError = State(initialValue: fallbackLaunchError)
            }
            _showInitializationError = State(initialValue: true)
        }

        if launchError == nil, resolvedDataManager?.isFallback == true {
            launchError = LaunchError(
                message: String(localized: "Fonic HiFi is operating in recovery mode due to a storage issue."),
            )
            _launchError = State(initialValue: launchError)
            _showInitializationError = State(initialValue: true)
        }
    }

    // MARK: - Scene

    var body: some Scene {
        // Built here, on the main actor; the window's closure only hands it
        // over. iOS 27's SwiftUI can call that closure from its AsyncRenderer
        // thread (FB24722147), where a main-actor closure fails its isolation
        // check and traps. A nonisolated closure that returns a finished value
        // does no main-actor work there; the content's body runs as every
        // other view's does.
        let content = WindowContent(root: AnyView(windowRoot))
        return WindowGroup { @Sendable in
            content
        }
    }

    private var windowRoot: some View {
        rootView
            .uiTestAccessibilityTextPreview()
    }

    @ViewBuilder
    private var rootView: some View {
        if let dataManager, let importService {
            mainAppView(using: dataManager, importService: importService)
        } else {
            fallbackView
        }
    }

    private func mainAppView(
        using dataManager: DataManager,
        importService: LibraryImportService,
    ) -> some View {
        ContentView(importService: importService)
            .audioEngine(audioService)
            .dataManager(dataManager)
            .libraryRepository(dataManager.makeLibraryRepository())
            .environment(\.performanceMonitor, performanceMonitor)
            .importService(importService)
            .artworkService(artworkService)
            .environment(\.artworkRevision, artworkRevision)
            .environment(\.isLaunchPreparationComplete, isLaunchPreparationComplete)
            .modelContext(dataManager.mainContext)
            .task {
                await initializeApp()
                dataManager.metadataEnrichmentService.requestRun()
                dataManager.loudnessAnalysisCoordinator.requestRun()
            }
            .onChange(of: loudnessAnalysisEnabled, initial: true) { _, enabled in
                dataManager.loudnessAnalysisCoordinator.setEnabled(enabled)
            }
            .onChange(of: automaticMetadataEnrichment, initial: true) { _, enabled in
                dataManager.metadataEnrichmentService.setEnabled(enabled)
            }
            .onChange(of: musicBrainzMetadataEnrichment, initial: true) { _, enabled in
                dataManager.metadataEnrichmentService.setMusicBrainzEnabled(enabled)
            }
            .onChange(of: musicKitMetadataEnrichment, initial: true) { _, enabled in
                dataManager.metadataEnrichmentService.setMusicKitEnabled(enabled)
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                dataManager.metadataEnrichmentService.setActive(phase == .active)
                dataManager.loudnessAnalysisCoordinator.setActive(phase == .active)
                SuspensionSave { [audioService] in
                    await audioService.persistQueueStateForSuspension()
                }
                .sceneDidChange(to: phase)
            }
            .onReceive(importService.$importOutcome) { outcome in
                switch outcome {
                case .completed, .cancelled:
                    if importService.importedTrackCount > 0 {
                        dataManager.metadataEnrichmentService.requestRun()
                        dataManager.loudnessAnalysisCoordinator.requestRun()
                    }
                default: break
                }
            }
            .onReceive(dataManager.metadataEnrichmentService.$revision.dropFirst()) { revision in
                artworkService?.clearCache()
                artworkRevision = revision
            }
            .task(id: artworkRevision) {
                guard artworkRevision > 0 else { return }
                await audioService.refreshLibraryArtwork()
                guard !Task.isCancelled else { return }
                await widgetCoordinator?.syncCurrentState(refreshingArtwork: true)
            }
            // Stacked above the root view rather than inset into it: the
            // banners can stay up for the whole session, and a top safe-area
            // inset did not keep the tabs' navigation bars below them. The
            // root view's own banners sit below these.
            .stackedBelow {
                VStack(spacing: 0) {
                    RecoveryModeBanner(
                        content: .libraryFallback(mode: dataManager.importRecoveryState?.mode ?? .readOnly)
                    )
                    .accessibilityIdentifier("LibraryRecoveryBanner")
                    .recoveryBannerPresentation(
                        isPresented: dataManager.isFallback || dataManager.importRecoveryState != nil
                    )
                    PlaybackStartupIssueBanner(audioService: audioService, isPresented: $audioStartupFailed) {
                        await retryAudioStartup()
                    }
                }
            }
            .alert("Initialization Issue", isPresented: $showInitializationError) {
                Button("OK", role: .cancel) {}
            } message: {
                if let launchError {
                    let fallbackDescription = launchError.errorDescription
                        ?? String(localized: "An unknown error occurred. The app is running with limited functionality.")
                    Text(fallbackDescription)
                } else {
                    Text(
                        "The app encountered an issue during startup and is running with limited functionality.",
                    )
                }
            }
            .modelContainer(dataManager.container)
    }

    private var fallbackView: some View {
        RecoveryUnavailableView(
            launchError: launchError,
            fallbackError: fallbackError,
        )
        .audioEngine(audioService)
    }

    // MARK: - App Initialization

    @MainActor
    private func initializeApp() async {
        logger.info("Initializing Fonic HiFi app...")

        do {
            // Initialize audio service with proper error handling. An intent that
            // launched the app may already have started this; initialize() joins it.
            // IntentDependencyProvider is configured in init, not here.
            try await audioService.initialize()
            logger.info("Audio service initialized successfully")
            if let dataManager {
                await Self.restoreRecentTrackIfNeeded(
                    audioService: audioService,
                    dataManager: dataManager,
                    logger: logger
                )
            }
            isLaunchPreparationComplete = true
            // The launch track is restored; replace the previous session's widget payload.
            widgetCoordinator?.activate()

            // Track app launch time
            let launchDuration = Date().timeIntervalSince(appLaunchStartTime)
            await performanceMonitor.recordAppLaunchTime(launchDuration)
            logger.info("App launch completed in \(String(format: "%.2f", launchDuration), privacy: .public) seconds")

            // Perform non-launch-critical work after recording the same interactive boundary.
            await performStartupTasks()

        } catch {
            logger.error("Failed to initialize app: \(error.localizedDescription, privacy: .private)")
            widgetCoordinator?.activate()
            let startupError = LaunchError(message: error.localizedDescription)
            launchError = startupError
            showInitializationError = true
            audioStartupFailed = true
            isLaunchPreparationComplete = true

            // Track app launch time even if initialization fails
            let launchDuration = Date().timeIntervalSince(appLaunchStartTime)
            await performanceMonitor.recordAppLaunchTime(launchDuration)

            // Record the error in performance monitor
            await performanceMonitor.recordError(error, context: "App initialization")

            logger.warning("Continuing in limited mode after startup failure")
        }
    }

    /// Try Again on the playback startup banner. `initialize()` joins an
    /// attempt already running, so this cannot race a play command's retry.
    @MainActor
    private func retryAudioStartup() async {
        do {
            try await audioService.initialize()
            if let dataManager {
                await Self.restoreRecentTrackIfNeeded(
                    audioService: audioService,
                    dataManager: dataManager,
                    logger: logger
                )
            }
            audioStartupFailed = false
        } catch is CancellationError {
            return
        } catch {
            logger.error("Audio startup retry failed: \(error.localizedDescription, privacy: .private)")
            audioService.reportPlaybackControlError(error)
        }
    }

    /// Restores the most recently played track as the paused launch surface when
    /// queue persistence restored nothing. Idempotent: it does nothing once a
    /// current track exists, so the launch task and a launching intent can both call it.
    @MainActor
    static func restoreRecentTrackIfNeeded(
        audioService: AudioEngineFacade,
        dataManager: DataManager,
        logger: Logger
    ) async {
        guard audioService.currentTrack == nil else { return }

        do {
            guard let recentTrack = try await dataManager.getRecentlyPlayedTracks(limit: 1).first,
                  audioService.restoreLaunchTrack(recentTrack)
            else {
                return
            }
            logger.info("Restored launch track from listening history")
        } catch {
            // Listening history is a recovery source, not a launch requirement.
            logger.warning(
                "Unable to restore launch track from listening history: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    @MainActor
    private func performStartupTasks() async {
        guard let dataManager else { return }
        let logger = logger
        let widgetCoordinator = widgetCoordinator
        let workflow = DeferredStartupWorkflow(
            clock: ContinuousClock(),
            operations: [
                DeferredStartupOperation(delay: .seconds(3)) {
                    do {
                        let removedCount = try await dataManager.cleanupMissingFiles()
                        guard !Task.isCancelled else { return }
                        if removedCount > 0 {
                            logger.info(
                                "Cleaned up \(removedCount, privacy: .public) missing files from library"
                            )
                        }
                    } catch {
                        guard !Task.isCancelled else { return }
                        logger.error(
                            "Failed to cleanup missing files: \(error.localizedDescription, privacy: .private)"
                        )
                    }
                },
                DeferredStartupOperation(delay: .seconds(8)) {
                    await dataManager.backfillAlbumArtistRelationshipsIfNeeded()
                },
                DeferredStartupOperation(delay: .seconds(10)) {
                    await dataManager.repairLosslessSourceBitDepthsIfNeeded()
                },
                DeferredStartupOperation(delay: .seconds(12)) {
                    // A fallback store is an empty stand-in, where every widget
                    // thumbnail would look orphaned.
                    guard !dataManager.isFallback else { return }
                    await widgetCoordinator?.removeOrphanedArtwork { trackIds in
                        Set(try dataManager.fetchTracks(by: trackIds).map(\.id))
                    }
                },
                DeferredStartupOperation(delay: .seconds(14)) {
                    let repair = ImportedMetadataRepair(
                        trackDataActor: dataManager.trackDataActor,
                        checkpointCarrier: dataManager.metadataEnrichmentService
                    )
                    if await repair.runIfNeeded() {
                        dataManager.invalidateLibrary()
                    }
                },
            ]
        )

        await workflow.run()
    }
}

// MARK: - Suspension Save

/// Saves the queue when the scene goes to the background, in a task of its
/// own: a quick return to the foreground changes the scene phase but must not
/// cancel the save midway, as a `.task(id: scenePhase)` would.
@MainActor
struct SuspensionSave {
    let persist: @MainActor () async -> Void

    /// Starts the save for `.background` and returns its task; other phases
    /// start nothing and cancel nothing.
    @discardableResult
    func sceneDidChange(to phase: ScenePhase) -> Task<Void, Never>? {
        guard phase == .background else { return nil }
        return Task { @MainActor in
            await persist()
        }
    }
}

// MARK: - Launch Error Representation

struct LaunchError: Identifiable, LocalizedError {
    let id = UUID()
    let message: String

    var errorDescription: String? { message }
}

// MARK: - Fallback Service Construction

private extension FonicHiFiApp {
    struct InitializationResult {
        let dataManager: DataManager?
        let audioService: AudioEngineFacade
        let importService: LibraryImportService?
        let artworkService: ArtworkService?
        let widgetCoordinator: WidgetDataCoordinator?
        let launchError: LaunchError?
        let showInitializationError: Bool
        let fallbackError: DataManagerError?
    }

    struct AppServices {
        let dataManager: DataManager?
        let audioService: AudioEngineFacade
        let importService: LibraryImportService?
        let artworkService: ArtworkService?
        let widgetCoordinator: WidgetDataCoordinator?
        let recoveryError: DataManagerError?
    }

    static func resolveInitialization(
        performanceMonitor: PerformanceMonitor,
        initLogger: Logger,
    ) -> InitializationResult {
        #if DEBUG
        let processInfo = ProcessInfo.processInfo
        if processInfo.arguments.contains("-UITestPreviewData"),
           let previewServices = makePreviewServices(performanceMonitor: performanceMonitor) {
            return InitializationResult(
                dataManager: previewServices.dataManager,
                audioService: previewServices.audioService,
                importService: previewServices.importService,
                artworkService: previewServices.artworkService,
                widgetCoordinator: previewServices.widgetCoordinator,
                launchError: nil,
                showInitializationError: false,
                fallbackError: previewServices.recoveryError
            )
        }
        #endif

        do {
            let services = try makePrimaryServices(performanceMonitor: performanceMonitor)
            return InitializationResult(
                dataManager: services.dataManager,
                audioService: services.audioService,
                importService: services.importService,
                artworkService: services.artworkService,
                widgetCoordinator: services.widgetCoordinator,
                launchError: nil,
                showInitializationError: false,
                fallbackError: nil,
            )
        } catch {
            initLogger.critical("Failed to initialize app: \(error.localizedDescription, privacy: .private)")
            let fallback = makeFallbackServices(
                performanceMonitor: performanceMonitor,
                errorLogger: initLogger,
            )
            return InitializationResult(
                dataManager: fallback.dataManager,
                audioService: fallback.audioService,
                importService: fallback.importService,
                artworkService: fallback.artworkService,
                widgetCoordinator: fallback.widgetCoordinator,
                launchError: LaunchError(message: error.localizedDescription),
                showInitializationError: true,
                fallbackError: fallback.recoveryError,
            )
        }
    }

    static func makePrimaryServices(
        performanceMonitor: PerformanceMonitor,
    ) throws -> AppServices {
        let dataManager = try DataManager()
        let playbackStateManager = PlaybackStateManager()
        let audioMonitor = AudioMonitor(performanceMonitor: performanceMonitor)
        let queueManager = AudioQueueManager()
        let artworkService = ArtworkService(container: dataManager.container)
        DominantColorService.shared.setArtworkDataProvider { [weak artworkService] trackId in
            guard let artworkService else { return nil }
            return await artworkService.loadArtworkData(forTrackId: trackId)
        }
        let audioService = AudioEngineFacade(
            stateManager: playbackStateManager,
            queueManager: queueManager,
            monitor: audioMonitor,
            artworkDataProvider: { trackId in
                await artworkService.loadArtworkData(forTrackId: trackId)
            }
        )
        // DataManager's import service is wired to invalidateLibrary(), which
        // bumps libraryRevision so repository-backed views refresh after imports.
        // A standalone LibraryImportService would silently skip that signal.
        let importService = dataManager.importService
        let widgetCoordinator = WidgetDataCoordinator(
            audioService: audioService,
            artworkService: artworkService,
        )
        return AppServices(
            dataManager: dataManager,
            audioService: audioService,
            importService: importService,
            artworkService: artworkService,
            widgetCoordinator: widgetCoordinator,
            recoveryError: nil,
        )
    }

    #if DEBUG
    static func makePreviewServices(
        performanceMonitor: PerformanceMonitor
    ) -> AppServices? {
        if ProcessInfo.processInfo.arguments.contains("-UITestResetQueuePersistence") {
            QueueState.clear()
        }

        if ProcessInfo.processInfo.arguments.contains("-UITestFileManagerData"),
           let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            for filename in ["UI Test Track.mp3", "UI Test Album.flac"] {
                let fixtureURL = documentsURL.appendingPathComponent(filename)
                _ = FileManager.default.createFile(
                    atPath: fixtureURL.path,
                    contents: Data("Fonic UI test fixture".utf8)
                )
            }
            try? FileManager.default.createDirectory(
                at: documentsURL.appendingPathComponent("UI Test Folder", isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        // -UITestRecoveryMode starts on the recovery store a failed launch uses.
        let recoveryMode = ProcessInfo.processInfo.arguments.contains("-UITestRecoveryMode")
        guard let dataManager = (recoveryMode ? nil : DataManager.makePreviewDataManager())
            ?? DataManager.makeFallbackDataManager() else {
            return nil
        }

        let hasQueueFixture = ProcessInfo.processInfo.arguments.contains("-UITestQueueData")
        let hasGeneratedMixFixture = ProcessInfo.processInfo.arguments.contains(
            UITestRecommendationGenerationProvider.launchArgument
        )
        let fixtureUIState = AudioUIState()
        var queueFixtureTracks: [Track] = []
        if ProcessInfo.processInfo.arguments.contains("-UITestLibraryData") || hasQueueFixture || hasGeneratedMixFixture {
            let fixtureDuration: TimeInterval = hasQueueFixture ? 60 : 10
            let fixtureFrames = AVAudioFrameCount(44_100 * fixtureDuration)
            let fixtureURL = FileManager.default.temporaryDirectory.appendingPathComponent("semantic-track.wav")
            if let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2),
               let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: fixtureFrames) {
                buffer.frameLength = fixtureFrames
                try? FileManager.default.removeItem(at: fixtureURL)
                // 16-bit integer PCM on disk, matching the fixture track's stored bit depth.
                let fileSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                ]
                if let file = try? AVAudioFile(
                    forWriting: fixtureURL,
                    settings: fileSettings,
                    commonFormat: format.commonFormat,
                    interleaved: format.isInterleaved
                ) {
                    try? file.write(from: buffer)
                }
            }
            let track = Track(
                url: fixtureURL,
                title: "Semantic Track",
                artist: "Semantic Artist",
                album: "Semantic Album",
                audioFormat: "WAV",
                duration: fixtureDuration,
                sampleRate: 44_100,
                bitDepth: 16,
                channels: 2,
                isLossless: true
            )
            let artist = Artist(name: "Semantic Artist")
            let album = Album(
                title: "Semantic Album",
                albumArtist: "Semantic Artist",
                year: 2026,
                totalTracks: 1
            )
            let playlist = Playlist(
                name: "Semantic Playlist",
                playlistDescription: "Semantic test collection"
            )
            track.genre = "Electronic"
            track.lastPlayed = .now
            track.playCount = 5
            album.isFavorite = true
            track.isFavorite = true
            if ProcessInfo.processInfo.arguments.contains("-UITestArtwork") {
                track.artwork = makePreviewArtwork()
                album.artwork = track.artwork
            }
            track.artistRelation = artist
            track.albumRelation = album
            dataManager.container.mainContext.insert(track)
            dataManager.container.mainContext.insert(artist)
            dataManager.container.mainContext.insert(album)
            // -UITestNoPlaylists keeps the tracks and leaves the playlists empty.
            if !ProcessInfo.processInfo.arguments.contains("-UITestNoPlaylists") {
                playlist.addTrack(track.id)
                playlist.tracks = [track]
                dataManager.container.mainContext.insert(playlist)
            }
            if hasQueueFixture {
                queueFixtureTracks = [track]
                let titles = ["Second Movement", "Night Signal", "Uncovered Track"]
                for (index, title) in titles.enumerated() {
                    let queued = Track(
                        url: fixtureURL,
                        title: title,
                        artist: "Semantic Artist",
                        album: index == 0 ? "Semantic Album" : "After Hours",
                        audioFormat: "WAV",
                        duration: fixtureDuration,
                        sampleRate: 44_100,
                        bitDepth: 16,
                        channels: 2,
                        isLossless: true
                    )
                    queued.dateAdded = track.dateAdded.addingTimeInterval(-Double(index + 1) * 3600)
                    if ProcessInfo.processInfo.arguments.contains("-UITestArtwork") {
                        queued.artwork = index == 0 ? track.artwork : (index == 1 ? makePreviewArtwork(dark: true) : nil)
                    }
                    if index == 0, ProcessInfo.processInfo.arguments.contains("-UITestLongNowPlayingMetadata") {
                        queued.title = "Second Movement — Echoes Across the Longest Room"
                        queued.artist = "Fonic Ensemble with the Signal Paths Orchestra"
                    }
                    dataManager.container.mainContext.insert(queued)
                    queueFixtureTracks.append(queued)
                }
            }
            if hasGeneratedMixFixture {
                // Enough candidates for the generated mix, which needs five.
                for index in 1 ... 5 {
                    let item = Track(
                        url: fixtureURL,
                        title: "Mix Track \(index)",
                        artist: "Mix Artist \(index)",
                        album: "Mix Album",
                        audioFormat: "WAV",
                        duration: fixtureDuration,
                        sampleRate: 44_100,
                        bitDepth: 16,
                        channels: 2,
                        isLossless: true
                    )
                    item.dateAdded = track.dateAdded.addingTimeInterval(-Double(index) * 60)
                    dataManager.container.mainContext.insert(item)
                }
            }
            if ProcessInfo.processInfo.arguments.contains("-UITestAlbumScrolling") {
                let covers = [makePreviewArtwork(), makePreviewArtwork(dark: true)]
                for index in 1...48 {
                    let extra = Album(title: String(format: "Record %02d", index), albumArtist: artist.name)
                    extra.dateAdded = album.dateAdded.addingTimeInterval(Double(index))
                    extra.artistRelation = artist
                    extra.artwork = covers[index % covers.count]
                    dataManager.container.mainContext.insert(extra)
                }
            }
            if ProcessInfo.processInfo.arguments.contains("-UITestSearchPaginationData") {
                for index in 1 ... 30 {
                    let item = Track(
                        url: fixtureURL, title: String(format: "Semantic Track %02d", index),
                        artist: artist.name, album: album.title, audioFormat: "WAV", duration: fixtureDuration
                    )
                    item.trackNumber = index + 1
                    item.albumRelation = album
                    item.artistRelation = artist
                    dataManager.container.mainContext.insert(item)
                }
            }
            if ProcessInfo.processInfo.arguments.contains("-UITestCollectionData") {
                album.artistRelation = artist
                album.notes = "A collection about finding your way back. Recorded in quiet rooms, these songs explore memory, distance, and the familiar places we return to."
                album.producer = "Semantic Artist"
                artist.biography = "Independent songs for late evenings and brighter mornings. Made with care, and kept close."
                track.trackNumber = 1
                track.composer = "Semantic Artist"
                for (index, title) in ["Second Movement", "Mirrors", "Lost in Between", "Here Again", "Morning Light"].enumerated() {
                    let item = Track(
                        url: fixtureURL, title: title, artist: artist.name, album: album.title,
                        audioFormat: "WAV", duration: fixtureDuration
                    )
                    item.trackNumber = index + 2
                    item.albumRelation = album
                    item.artistRelation = artist
                    dataManager.container.mainContext.insert(item)
                }
                let other = Album(title: "After Hours", albumArtist: artist.name, year: 2024)
                other.artistRelation = artist
                if ProcessInfo.processInfo.arguments.contains("-UITestArtwork") { other.artwork = makePreviewArtwork(dark: true) }
                dataManager.container.mainContext.insert(other)
                for item in queueFixtureTracks where item.album == other.title {
                    item.albumRelation = other
                    item.artistRelation = artist
                }
            }
            try? dataManager.container.mainContext.save()
        }

        let playbackStateManager = PlaybackStateManager()
        let audioMonitor = AudioMonitor(performanceMonitor: performanceMonitor)
        let queueManager = AudioQueueManager()
        let artworkService = ArtworkService(container: dataManager.container)
        DominantColorService.shared.setArtworkDataProvider { [weak artworkService] trackId in
            guard let artworkService else { return nil }
            return await artworkService.loadArtworkData(forTrackId: trackId)
        }
        let audioService = AudioEngineFacade(
            stateManager: playbackStateManager,
            queueManager: queueManager,
            monitor: audioMonitor,
            uiStateStore: fixtureUIState,
            artworkDataProvider: { trackId in
                await artworkService.loadArtworkData(forTrackId: trackId)
            }
        )
        let previewTrack = Track(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("fonic-ui-test-preview.flac"),
            title: "Impulse Response",
            artist: "Fonic Ensemble",
            album: "Signal Paths",
            audioFormat: "FLAC",
            duration: 245,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 2,
            isLossless: true
        )
        previewTrack.lyrics = "Reference lyrics for accessibility testing."
        if ProcessInfo.processInfo.arguments.contains("-UITestArtwork") {
            previewTrack.artwork = makePreviewArtwork(
                dark: ProcessInfo.processInfo.arguments.contains("-UITestDarkArtwork")
            )
        }
        if ProcessInfo.processInfo.arguments.contains("-UITestLongNowPlayingMetadata") {
            previewTrack.title = "Impulse Response — A Study in Distance and Time"
            previewTrack.artist = "Fonic Ensemble with the Signal Paths Orchestra"
        }
        if !ProcessInfo.processInfo.arguments.contains("-UITestNoCurrentTrack") {
            let initialTrack = queueFixtureTracks.first ?? previewTrack
            if hasQueueFixture {
                queueManager.replaceQueue(with: queueFixtureTracks.map { $0.toAudioTrack() }, startIndex: 0)
                fixtureUIState.restorePersistedTrack(initialTrack)
            } else {
                queueManager.setCurrentTrack(initialTrack.toAudioTrack())
                audioService.setCurrentTrack(initialTrack)
            }
            playbackStateManager.forceUpdateState(
                hasQueueFixture
                    ? .paused(currentTime: 0, duration: initialTrack.duration)
                    : .playing(currentTime: 0, duration: initialTrack.duration)
            )
        }
        if ProcessInfo.processInfo.arguments.contains("-UITestPlaybackError") {
            audioService.reportPlaybackControlError(AudioError.playbackFailed(reason: "UI testing."))
        }
        let importService = dataManager.importService
        let widgetCoordinator = WidgetDataCoordinator(
            audioService: audioService,
            artworkService: artworkService
        )

        return AppServices(
            dataManager: dataManager,
            audioService: audioService,
            importService: importService,
            artworkService: artworkService,
            widgetCoordinator: widgetCoordinator,
            recoveryError: nil
        )
    }

    /// Generated cover for visual tests; never reads or uploads a user's library.
    static func makePreviewArtwork(dark: Bool = false) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: 500, height: 500), format: format)
            .jpegData(withCompressionQuality: 0.9) { context in
                let background = dark
                    ? UIColor(red: 0.06, green: 0.10, blue: 0.18, alpha: 1)
                    : UIColor(red: 0.93, green: 0.89, blue: 0.79, alpha: 1)
                background.setFill()
                context.fill(context.format.bounds)
                UIColor(red: 0.84, green: 0.25, blue: 0.13, alpha: 1).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 66, y: 80, width: 370, height: 370))
                UIColor(red: 0.13, green: 0.22, blue: 0.24, alpha: 1).setFill()
                for index in 0..<7 {
                    context.fill(CGRect(x: 50, y: 170 + index * 28, width: 400, height: 12))
                }
                let ink = dark ? UIColor.white : UIColor(red: 0.13, green: 0.22, blue: 0.24, alpha: 1)
                ("FONIC ENSEMBLE" as NSString).draw(
                    at: CGPoint(x: 28, y: 24),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: ink]
                )
                ("SIGNAL PATHS" as NSString).draw(
                    at: CGPoint(x: 28, y: 446),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: ink]
                )
            }
    }
    #endif

    static func makeFallbackServices(
        performanceMonitor: PerformanceMonitor,
        errorLogger: Logger,
    ) -> AppServices {
        let playbackStateManager = PlaybackStateManager()
        let audioMonitor = AudioMonitor(performanceMonitor: performanceMonitor)
        let queueManager = AudioQueueManager()

        if let fallbackManager = DataManager.makeFallbackDataManager() {
            let importService = fallbackManager.importService
            let artworkService = ArtworkService(container: fallbackManager.container)
            DominantColorService.shared.setArtworkDataProvider { [weak artworkService] trackId in
                guard let artworkService else { return nil }
                return await artworkService.loadArtworkData(forTrackId: trackId)
            }
            let audioService = AudioEngineFacade(
                stateManager: playbackStateManager,
                queueManager: queueManager,
                monitor: audioMonitor,
                artworkDataProvider: { trackId in
                    await artworkService.loadArtworkData(forTrackId: trackId)
                }
            )
            let widgetCoordinator = WidgetDataCoordinator(
                audioService: audioService,
                artworkService: artworkService,
            )
            return AppServices(
                dataManager: fallbackManager,
                audioService: audioService,
                importService: importService,
                artworkService: artworkService,
                widgetCoordinator: widgetCoordinator,
                recoveryError: nil,
            )
        }

        do {
            let resilientManager = try DataManager.ensureFallbackDataManager()
            let importService = resilientManager.importService
            let artworkService = ArtworkService(container: resilientManager.container)
            DominantColorService.shared.setArtworkDataProvider { [weak artworkService] trackId in
                guard let artworkService else { return nil }
                return await artworkService.loadArtworkData(forTrackId: trackId)
            }
            let audioService = AudioEngineFacade(
                stateManager: playbackStateManager,
                queueManager: queueManager,
                monitor: audioMonitor,
                artworkDataProvider: { trackId in
                    await artworkService.loadArtworkData(forTrackId: trackId)
                }
            )
            let widgetCoordinator = WidgetDataCoordinator(
                audioService: audioService,
                artworkService: artworkService,
            )
            return AppServices(
                dataManager: resilientManager,
                audioService: audioService,
                importService: importService,
                artworkService: artworkService,
                widgetCoordinator: widgetCoordinator,
                recoveryError: nil,
            )
        } catch {
            let dataManagerError = logFallbackFailure(error, logger: errorLogger)
            DominantColorService.shared.setArtworkDataProvider(nil)
            let audioService = AudioEngineFacade(
                stateManager: playbackStateManager,
                queueManager: queueManager,
                monitor: audioMonitor
            )
            return AppServices(
                dataManager: nil,
                audioService: audioService,
                importService: nil,
                artworkService: nil,
                widgetCoordinator: nil,
                recoveryError: dataManagerError,
            )
        }
    }

    static func logFallbackFailure(_ error: Error, logger: Logger) -> DataManagerError {
        let dataManagerError: DataManagerError = if let existing = error as? DataManagerError {
            existing
        } else {
            .emergencyFallbackFailed(error)
        }

        logger.critical(
            """
            Unable to provide an emergency fallback DataManager:
            \(dataManagerError.localizedDescription, privacy: .private)
            """,
        )

        return dataManagerError
    }
}

extension View {
    /// The UI tests' accessibility-text preview (`-UITestPreviewData` with
    /// `-UITestAccessibilityText`) at the largest text size. A presentation
    /// takes its text size from the window, not from the view presenting it,
    /// so the app root, the Now Playing cover and each sheet root apply it.
    /// Debug builds only; otherwise the system text size stands.
    func uiTestAccessibilityTextPreview() -> some View {
        #if DEBUG
        let enabled = UITestAccessibilityTextPreview.isEnabled
        // Sendable over a plain value, so it holds nothing main-actor bound
        // wherever SwiftUI applies it.
        return transformEnvironment(\.dynamicTypeSize) { @Sendable value in
            if enabled {
                value = .accessibility5
            }
        }
        #else
        return self
        #endif
    }
}

#if DEBUG
private enum UITestAccessibilityTextPreview {
    static let isEnabled = ProcessInfo.processInfo.arguments.contains("-UITestPreviewData")
        && ProcessInfo.processInfo.arguments.contains("-UITestAccessibilityText")
}
#endif

/// The window's root as a concrete view. A view type is main-actor isolated
/// and so Sendable, which lets the window's closure stay nonisolated.
private struct WindowContent: View {
    let root: AnyView

    var body: some View {
        root
    }
}

private extension View {
    /// Places `banners` above this view in one column, so the view and its
    /// navigation bars start below them.
    func stackedBelow<Banners: View>(@ViewBuilder _ banners: () -> Banners) -> some View {
        VStack(spacing: 0) {
            banners()
            self
        }
    }
}
