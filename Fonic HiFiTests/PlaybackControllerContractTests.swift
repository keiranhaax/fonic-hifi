import Combine
import Foundation
import MediaPlayer
import Synchronization
import Testing
import UIKit

@testable import Fonic_HiFi

/// Controller-level contracts for failed starts, gapless reconciliation, the
/// end-of-queue surface, progress cadence, and Now Playing artwork caching.
/// Collaborators are controlled doubles; no wall-clock timing is asserted.
@Suite("PlaybackController Contract Tests")
struct PlaybackControllerContractTests {
    // MARK: - Failed starts

    @Test("A format-detection failure keeps the prior track audible with its state and progress")
    @MainActor
    func detectionFailureKeepsPriorPlayback() async throws {
        let harness = ContractHarness()
        let first = harness.makeTrack("first", sampleRate: 48_000)
        let second = harness.makeTrack("second", sampleRate: 96_000)
        harness.queueManager.enqueue(tracks: [first.toAudioTrack(), second.toAudioTrack()])
        _ = harness.queueManager.setCurrentTrack(first.toAudioTrack())
        try await harness.controller.play(track: first)
        harness.engine.currentTimeValue = 30
        harness.stateManager.updateTime(30, duration: 120)
        let stateBeforeFailure = harness.stateManager.currentState
        let eventsBeforeFailure = harness.engine.events
        await harness.detection.fail(second.url, with: DetectionError.fileNotFound(second.url))

        await #expect(throws: DetectionError.self) {
            try await harness.controller.play(track: second)
        }

        #expect(harness.engine.events == eventsBeforeFailure)
        #expect(harness.engine.isPlayingValue)
        #expect(harness.stateManager.currentState == stateBeforeFailure)
        #expect(harness.uiState.currentTrack?.id == first.id)
        #expect(harness.progressTimer.isRunning)
        #expect(harness.session.preferredSampleRates == [48_000])
        harness.progressTimer.stop()
    }

    @Test("A session-activation failure re-asserts the prior source rate without touching the engine")
    @MainActor
    func activationFailureReassertsPriorRate() async throws {
        let harness = ContractHarness()
        let first = harness.makeTrack("first", sampleRate: 48_000)
        let second = harness.makeTrack("second", sampleRate: 96_000)
        try await harness.controller.play(track: first)
        let eventsBeforeFailure = harness.engine.events
        harness.session.activationError = AudioError.sessionConfigurationFailed(reason: "injected")

        await #expect(throws: AudioError.self) {
            try await harness.controller.play(track: second)
        }

        #expect(harness.session.preferredSampleRates == [48_000, 96_000, 48_000])
        #expect(harness.engine.events == eventsBeforeFailure)
        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.progressTimer.isRunning)
        harness.progressTimer.stop()
    }

    @Test("A failure after the engine was touched stops it and enters the error state")
    @MainActor
    func touchedFailureStopsEngine() async throws {
        let harness = ContractHarness()
        let first = harness.makeTrack("first")
        let second = harness.makeTrack("second")
        try await harness.controller.play(track: first)
        harness.engine.loadErrors[second.url] = AudioError.decodingFailed(reason: "corrupt")

        await #expect(throws: AudioError.self) {
            try await harness.controller.play(track: second)
        }

        #expect(harness.engine.events.last == .stop)
        #expect(harness.engine.isPlayingValue == false)
        #expect(harness.stateManager.currentState.isError)
        #expect(harness.uiState.currentTrack?.id == first.id)
        #expect(harness.progressTimer.isRunning == false)
    }

    @Test("A failed first start from idle publishes no transport state")
    @MainActor
    func idleDetectionFailureStaysIdle() async throws {
        let harness = ContractHarness()
        let track = harness.makeTrack("missing")
        await harness.detection.fail(track.url, with: DetectionError.fileNotFound(track.url))

        await #expect(throws: DetectionError.self) {
            try await harness.controller.play(track: track)
        }

        #expect(harness.stateManager.currentState == .idle)
        #expect(harness.uiState.currentTrack == nil)
        #expect(harness.engine.events.isEmpty)
    }

    // MARK: - Gapless reconciliation

    @Test("Seeking while playing re-arms the gapless successor")
    @MainActor
    func seekWhilePlayingRearmsSuccessor() async throws {
        let harness = ContractHarness()
        let tracks = harness.makeQueue(count: 3)
        try await harness.controller.play(track: tracks[0], queueEntry: tracks[0].toAudioTrack())
        #expect(harness.engine.armedURL == tracks[1].url)
        harness.engine.events.removeAll()

        try await harness.controller.seek(to: 42)

        #expect(harness.engine.events == [.seek(42), .prepareNext(tracks[1].url)])
        #expect(harness.engine.armedURL == tracks[1].url)
        harness.progressTimer.stop()
    }

    @Test("Seeking while paused leaves re-arming to resume")
    @MainActor
    func seekWhilePausedDoesNotArm() async throws {
        let harness = ContractHarness()
        let tracks = harness.makeQueue(count: 2)
        try await harness.controller.play(track: tracks[0], queueEntry: tracks[0].toAudioTrack())
        await harness.controller.pause()
        harness.engine.events.removeAll()

        try await harness.controller.seek(to: 10)

        #expect(harness.engine.events == [.seek(10)])
        #expect(harness.stateManager.currentState == .paused(currentTime: 10, duration: 120))
    }

    @Test("Refreshing keeps a preparation that already matches the successor")
    @MainActor
    func refreshKeepsMatchingPreparation() async throws {
        let harness = ContractHarness()
        let tracks = harness.makeQueue(count: 3)
        try await harness.controller.play(track: tracks[0], queueEntry: tracks[0].toAudioTrack())
        harness.engine.events.removeAll()

        await harness.controller.refreshPreparedTransition()

        #expect(harness.engine.events.isEmpty)
        #expect(harness.engine.armedURL == tracks[1].url)
        harness.progressTimer.stop()
    }

    @Test("Refreshing after the successor changed invalidates and re-arms in one pass")
    @MainActor
    func refreshRearmsChangedSuccessor() async throws {
        let harness = ContractHarness()
        let tracks = harness.makeQueue(count: 3)
        try await harness.controller.play(track: tracks[0], queueEntry: tracks[0].toAudioTrack())
        harness.queueManager.removeRemaining(at: IndexSet(integer: 0))
        harness.engine.events.removeAll()

        await harness.controller.refreshPreparedTransition()

        #expect(harness.engine.events == [.invalidate, .prepareNext(tracks[2].url)])
        #expect(harness.engine.armedURL == tracks[2].url)
        harness.progressTimer.stop()
    }

    // Crossfade mode used to make the successor ineligible, so enabling a
    // crossfade dropped it. It now arms the duration as an overlap: the
    // handover changed, so the successor is re-armed while it is silent.
    @Test("Enabling a crossfade re-arms the successor with the overlap")
    @MainActor
    func refreshRearmsTheSuccessorForACrossfade() async throws {
        let harness = ContractHarness()
        let tracks = harness.makeQueue(count: 2)
        try await harness.controller.play(track: tracks[0], queueEntry: tracks[0].toAudioTrack())
        await harness.engineManager.updateConfiguration(
            harness.engineManager.configuration.with(crossfadeDuration: 2)
        )
        harness.engine.events.removeAll()

        await harness.controller.refreshPreparedTransitionAfterTransitionChange()

        #expect(harness.engine.events == [.invalidate, .prepareNext(tracks[1].url)])
        #expect(harness.engine.armedURL == tracks[1].url)
        harness.progressTimer.stop()
    }

    // Gapless governs render boundaries only; a crossfade overlap is armed
    // with it off as well, so enabling one re-arms the successor.
    @Test("Enabling a crossfade with gapless off re-arms the successor with the overlap")
    @MainActor
    func refreshRearmsTheOverlapWhenGaplessIsOff() async throws {
        let harness = ContractHarness()
        let tracks = harness.makeQueue(count: 2)
        try await harness.controller.play(track: tracks[0], queueEntry: tracks[0].toAudioTrack())
        await harness.engineManager.updateConfiguration(
            harness.engineManager.configuration.with(crossfadeDuration: 2).with(enableGapless: false)
        )
        harness.engine.events.removeAll()

        await harness.controller.refreshPreparedTransitionAfterTransitionChange()

        #expect(harness.engine.events == [.invalidate, .prepareNext(tracks[1].url)])
        #expect(harness.engine.armedURL == tracks[1].url)
        harness.progressTimer.stop()
    }

    @Test("Turning gapless off without a crossfade drops the armed boundary")
    @MainActor
    func refreshDropsTheBoundaryWhenGaplessIsOff() async throws {
        let harness = ContractHarness()
        let tracks = harness.makeQueue(count: 2)
        try await harness.controller.play(track: tracks[0], queueEntry: tracks[0].toAudioTrack())
        await harness.engineManager.updateConfiguration(
            harness.engineManager.configuration.with(enableGapless: false)
        )
        harness.engine.events.removeAll()

        await harness.controller.refreshPreparedTransition()

        #expect(harness.engine.events == [.invalidate])
        #expect(harness.engine.armedURL == nil)
        harness.progressTimer.stop()
    }

    // MARK: - End of queue

    @Test("Finishing the queue keeps the last track as a stopped position-zero surface")
    @MainActor
    func finishQueueKeepsStoppedSurface() async throws {
        let harness = ContractHarness()
        let track = harness.makeTrack("last")
        try await harness.controller.play(track: track)
        harness.uiState.revealMiniPlayerAfterPlaybackStarted()
        harness.engine.currentTimeValue = 118

        await harness.controller.finishQueuePlayback()

        #expect(harness.stateManager.currentState == .stopped)
        #expect(harness.uiState.currentTrack?.id == track.id)
        #expect(harness.uiState.showMiniPlayer)
        #expect(harness.engine.events.last == .stop)
        #expect(harness.progressTimer.isRunning == false)
        #expect(!harness.session.eventLog.contains("clearNowPlayingInfo"))
        let nowPlaying = try #require(harness.session.nowPlayingInfos.last)
        #expect(nowPlaying[MPMediaItemPropertyTitle] as? String == track.title)
        #expect(nowPlaying[MPNowPlayingInfoPropertyPlaybackRate] as? Float == 0)
        #expect(nowPlaying[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval == 0)
        #expect(nowPlaying[MPMediaItemPropertyPlaybackDuration] as? TimeInterval == 120)
    }

    @Test("An explicit stop still clears the playback surface")
    @MainActor
    func explicitStopClearsSurface() async throws {
        let harness = ContractHarness()
        try await harness.controller.play(track: harness.makeTrack("stop"))

        await harness.controller.stop()

        #expect(harness.uiState.currentTrack == nil)
        #expect(harness.session.eventLog.last == "clearNowPlayingInfo")
    }

    // MARK: - Progress cadence

    @Test("Progress polling slows while inactive unless an A-B loop needs its boundary")
    @MainActor
    func progressCadenceFollowsActivityAndLoop() async throws {
        let harness = ContractHarness()
        let foreground = PlaybackController.foregroundProgressPollInterval
        let background = PlaybackController.backgroundProgressPollInterval
        #expect(background > foreground)

        try await harness.controller.play(track: harness.makeTrack("cadence"))
        #expect(harness.progressTimer.pollInterval == foreground)

        harness.controller.setApplicationActive(false)
        #expect(harness.progressTimer.pollInterval == background)

        harness.controller.setLoopMonitoringActive(true)
        #expect(harness.progressTimer.pollInterval == foreground)

        harness.controller.setLoopMonitoringActive(false)
        #expect(harness.progressTimer.pollInterval == background)

        harness.controller.setApplicationActive(true)
        #expect(harness.progressTimer.pollInterval == foreground)

        await harness.controller.pause()
        harness.controller.setApplicationActive(false)
        #expect(harness.progressTimer.isRunning == false)
        #expect(harness.progressTimer.pollInterval == nil)

        try await harness.controller.resume()
        #expect(harness.progressTimer.pollInterval == background)
        harness.progressTimer.stop()
    }

    // MARK: - Now Playing artwork cache

    @Test("Now Playing artwork cache evicts the least recently used entry")
    @MainActor
    func artworkCacheIsLeastRecentlyUsed() async throws {
        let requests = ArtworkRequestLog()
        let artwork = try #require(UIImage(systemName: "music.note")?.pngData())
        let harness = ContractHarness(
            artworkCacheLimit: 2,
            artworkDataProvider: { trackID in
                requests.record(trackID)
                return artwork
            }
        )
        let tracks = (0 ..< 3).map { harness.makeTrack("cover-\($0)") }

        for index in [0, 1, 0, 2, 0, 1] {
            harness.uiState.setCurrentTrack(tracks[index])
            await harness.controller.refreshNowPlayingMetadata()
        }

        // 0 and 1 fetched; 0 hit (now most recent); 2 fetched and evicts 1;
        // 0 hit again; 1 must be fetched again.
        #expect(requests.count(for: tracks[0].id) == 1)
        #expect(requests.count(for: tracks[1].id) == 2)
        #expect(requests.count(for: tracks[2].id) == 1)
    }

    @Test("Now Playing artwork cache never evicts the current track's cover")
    @MainActor
    func artworkCacheKeepsCurrentTrack() async throws {
        let requests = ArtworkRequestLog()
        let artwork = try #require(UIImage(systemName: "music.note")?.pngData())
        let harness = ContractHarness(
            artworkCacheLimit: 1,
            artworkDataProvider: { trackID in
                requests.record(trackID)
                return artwork
            }
        )
        let first = harness.makeTrack("cover-first")
        let second = harness.makeTrack("cover-second")

        harness.uiState.setCurrentTrack(first)
        await harness.controller.refreshNowPlayingMetadata()
        harness.uiState.setCurrentTrack(second)
        await harness.controller.refreshNowPlayingMetadata()
        await harness.controller.refreshNowPlayingMetadata()

        #expect(requests.count(for: second.id) == 1)
        let info = try #require(harness.session.nowPlayingInfos.last)
        #expect(info[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
    }
}

// MARK: - Harness

@MainActor
private final class ContractHarness {
    let controller: PlaybackController
    let stateManager: PlaybackStateManager
    let queueManager: AudioQueueManager
    let uiState: AudioUIState
    let engine: ContractEngineStub
    let engineManager: AudioEngineManager
    let session: ContractSessionServiceStub
    let detection: ContractFormatDetectionStub
    let progressTimer: ProgressTimerManager

    init(
        artworkCacheLimit: Int = 32,
        artworkDataProvider: PlaybackArtworkDataProvider? = nil
    ) {
        stateManager = PlaybackStateManager()
        queueManager = AudioQueueManager(queueStatePersister: ContractQueuePersisterStub())
        uiState = AudioUIState()
        engine = ContractEngineStub()
        session = ContractSessionServiceStub()
        detection = ContractFormatDetectionStub()
        progressTimer = ProgressTimerManager()
        engineManager = AudioEngineManager(
            configuration: .default,
            engineFactory: ContractEngineFactoryStub(engine: engine),
            monitor: ContractMonitorStub()
        )
        engineManager.overrideCurrentEngine(engine, type: .avAudioEngine, format: .flac)
        controller = PlaybackController(
            sessionManager: session,
            formatDetectionManager: detection,
            validator: BitPerfectValidator(),
            stateManager: stateManager,
            queueManager: queueManager,
            engineManager: engineManager,
            progressTimer: progressTimer,
            uiState: uiState,
            diagnosticsHandler: { _, _ in },
            artworkDataProvider: artworkDataProvider,
            nowPlayingArtworkCacheLimit: artworkCacheLimit
        )
    }

    func makeTrack(_ name: String, sampleRate: Double = 48_000) -> Track {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("\(name)-\(UUID().uuidString)")
            .appendingPathExtension("flac")
        let track = Track(
            url: url,
            title: name,
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 120
        )
        detection.register(url, sampleRate: sampleRate)
        return track
    }

    /// Queue of display tracks whose first entry is current.
    func makeQueue(count: Int) -> [Track] {
        let tracks = (0 ..< count).map { makeTrack("queued-\($0)") }
        queueManager.enqueue(tracks: tracks.map { $0.toAudioTrack() })
        _ = queueManager.setCurrentTrack(tracks[0].toAudioTrack())
        return tracks
    }
}

@MainActor
private final class ArtworkRequestLog {
    private var counts: [UUID: Int] = [:]

    func record(_ trackID: UUID) {
        counts[trackID, default: 0] += 1
    }

    func count(for trackID: UUID) -> Int {
        counts[trackID, default: 0]
    }
}

@MainActor
private final class ContractEngineStub: AudioEngineService {
    enum Event: Equatable {
        case load(URL)
        case play
        case pause
        case stop
        case seek(TimeInterval)
        case prepareNext(URL)
        case invalidate
    }

    var events: [Event] = []
    var currentTimeValue: TimeInterval = 0
    var durationValue: TimeInterval = 120
    private(set) var isPlayingValue = false
    private(set) var armedURL: URL?
    var loadErrors: [URL: any Error] = [:]

    var currentTime: TimeInterval { get async { currentTimeValue } }
    var duration: TimeInterval { get async { durationValue } }
    var isPlaying: Bool { get async { isPlayingValue } }
    var volume: Float { get async { 1 } }
    var audioFormat: AudioFormat? { get async { .flac } }

    func load(url: URL) async throws {
        events.append(.load(url))
        if let error = loadErrors[url] {
            throw error
        }
        armedURL = nil
        currentTimeValue = 0
    }

    func play() async throws {
        events.append(.play)
        isPlayingValue = true
    }

    func pause() async {
        events.append(.pause)
        isPlayingValue = false
        armedURL = nil
    }

    func stop() async {
        events.append(.stop)
        isPlayingValue = false
        armedURL = nil
    }

    func seek(to time: TimeInterval) async throws {
        events.append(.seek(time))
        currentTimeValue = time
        armedURL = nil
    }

    func setVolume(_: Float) async {}
    func setPlaybackRate(_: Double) async {}
    func applyGainStage(_: GainStagePlan) async {}
    func configure(with _: AudioEngineConfiguration) async throws {}

    func prepareNext(url: URL) async {
        events.append(.prepareNext(url))
        armedURL = url
    }

    func invalidatePreparedTransition() async {
        events.append(.invalidate)
        armedURL = nil
    }

    func crossfade(to _: URL, duration _: TimeInterval, playbackRate _: Double, gainStage _: GainStagePlan) async throws {}

    var metricsAvailability: AudioMetricsAvailability { .available }
    func availableMetrics() async -> AudioMetrics? { .empty }
    func collectMetrics() async {}
}

@MainActor
private final class ContractSessionServiceStub: AudioSessionService {
    private(set) var preferredSampleRates: [Double] = []
    private(set) var eventLog: [String] = []
    private(set) var nowPlayingInfos: [[String: Any]] = []
    var activationError: (any Error)?
    private var sessionActive = false

    func configureAudioSession() async throws {}

    func activateAudioSession() async throws {
        eventLog.append("activateAudioSession")
        if let activationError {
            throw activationError
        }
        sessionActive = true
    }

    func setPreferredSampleRate(_ sampleRate: Double) async {
        preferredSampleRates.append(sampleRate)
        eventLog.append("setPreferredSampleRate")
    }

    func setPreferredIOBufferDuration(_: TimeInterval) async {
        eventLog.append("setPreferredIOBufferDuration")
    }

    func setPreferredOutputChannels(_: Int) async {
        eventLog.append("setPreferredOutputChannels")
    }

    var currentIOBufferDuration: TimeInterval { get async { 0.0116 } }

    /// Reports the last preferred rate as settled, so negotiation matches
    /// without settle windows and the contracts stay about the controller.
    func outputSnapshot() async -> AudioSessionOutputSnapshot {
        eventLog.append("outputSnapshot")
        return AudioSessionOutputSnapshot(
            isActive: sessionActive,
            sampleRate: preferredSampleRates.last ?? 48_000,
            channels: 2,
            ioBufferDuration: 0.0116,
            outputLatency: 0.01,
            otherAudioPlaying: false,
            secondaryAudioShouldBeSilenced: false,
            routePortType: "USBAudio"
        )
    }

    func deactivateAudioSession() async throws {
        sessionActive = false
        eventLog.append("deactivateAudioSession")
    }

    var isSessionActive: Bool { get async { sessionActive } }
    var currentRoute: String { get async { "Stub Route" } }
    var isBackgroundAudioEnabled: Bool { get async { true } }

    func handleInterruption(_: AudioInterruptionType) async {}
    func handleRouteChange(_: AudioRouteChange) async {}

    func updateNowPlayingInfo(_ info: [String: Any]) async {
        nowPlayingInfos.append(info)
        eventLog.append("updateNowPlayingInfo")
    }

    func clearNowPlayingInfo() async {
        eventLog.append("clearNowPlayingInfo")
    }

    func enableRemoteCommands() async {}
    func disableRemoteCommands() async {}
    func getAvailableOutputs() async -> [AudioDevice] { [] }
    func setPreferredOutput(_: AudioDevice) async throws {}
}

private actor ContractFormatDetectionStub: FormatDetectionService {
    /// Registered synchronously while tracks are built; read on detection.
    private nonisolated let sampleRates = Mutex<[URL: Double]>([:])
    private var failures: [URL: any Error] = [:]

    nonisolated func register(_ url: URL, sampleRate: Double) {
        sampleRates.withLock { $0[url] = sampleRate }
    }

    func fail(_ url: URL, with error: any Error) {
        failures[url] = error
    }

    func detectFormat(at url: URL) async throws -> AudioFileInfo {
        if let failure = failures[url] {
            throw failure
        }
        return AudioFileInfo(
            url: url,
            format: .flac,
            duration: 120,
            bitDepth: 24,
            sampleRate: sampleRates.withLock { $0[url] } ?? 48_000,
            channels: 2,
            fileSize: 1_024
        )
    }

    func validateFile(at _: URL) async -> Bool { true }
    func isFormatSupported(_: AudioFormat) -> Bool { true }

    func getFormatCapabilities(_: AudioFormat) -> FormatCapabilities? {
        FormatCapabilities(
            maxSampleRate: 192_000,
            maxBitDepth: 32,
            supportsMultiChannel: true,
            supportsArtwork: true,
            supportsChapters: false,
            requiresSpecializedDecoder: false
        )
    }
}

@MainActor
private final class ContractQueuePersisterStub: QueueStatePersisting {
    func requestSave(_: QueueState) {}
    func save(_: QueueState) async {}
    func load() async -> QueueState? { nil }
    func clear() async {}
    func flush() async {}
}

@MainActor
private final class ContractEngineFactoryStub: AudioEngineFactoring {
    private let engine: AudioEngineService

    init(engine: AudioEngineService) {
        self.engine = engine
    }

    func selectEngineType(for _: AudioFormat, configuration _: AudioEngineConfiguration) -> AudioEngineType {
        .avAudioEngine
    }

    func makeEngine(for _: AudioFormat, configuration _: AudioEngineConfiguration) async throws -> AudioEngineService {
        engine
    }
}

@MainActor
private final class ContractMonitorStub: AudioPerformanceMonitoring {
    var metricsPublisher: AnyPublisher<AudioMetrics, Never> { Empty(completeImmediately: false).eraseToAnyPublisher() }
    var isMonitoring: Bool { get async { false } }
    func startMonitoring(updateInterval _: TimeInterval) async {}
    func stopMonitoring() async {}
    func updateMonitoringInterval(_: TimeInterval) async {}
    func getCurrentMetrics() async -> AudioMetrics { .empty }

    func getSystemAudioMetrics() async -> SystemAudioMetrics {
        SystemAudioMetrics(
            systemAudioCPU: 0,
            activeAudioSessions: 0,
            systemAudioMemory: 0,
            deviceInfo: AudioDeviceInfo(
                deviceID: "stub",
                name: "stub",
                sampleRate: 44_100,
                bitDepth: 16,
                channels: 2,
                bufferSize: 512,
                latency: 0
            ),
            interruptionCount: 0,
            audioUnitLoad: 0
        )
    }

    func attachToEngine(_: AudioEngineService) async {}
    func detachFromEngine() async {}
    var currentEngine: AudioEngineService? { get async { nil } }
    func startProfiling(duration _: TimeInterval?) async {}
    func stopProfiling() async {}
    var isProfiling: Bool { get async { false } }
}
