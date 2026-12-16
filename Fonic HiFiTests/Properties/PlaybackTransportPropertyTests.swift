import AVFAudio
import Foundation
@testable import Fonic_HiFi
import XCTest

/// Property tests for the recovery of a failed engine (P-PLY-12) through the facade and the
/// playback controller, with generated PCM files (real format detection and audio session) and
/// an engine double.
@MainActor
final class PlaybackTransportPropertyTests: XCTestCase {
    // MARK: - P-PLY-12

    private enum RecoveryScenario: CustomStringConvertible {
        /// The engine stopped rendering under "playing", and a pause may not keep the frame.
        case renderStopped(pauseLosesPosition: Bool)
        /// A resume restarted the engine after the failure was reported.
        case stillRendering
        case pausedByTheListener

        var description: String {
            switch self {
            case let .renderStopped(losesPosition): "render stopped, pause loses the position: \(losesPosition)"
            case .stillRendering: "engine still rendering"
            case .pausedByTheListener: "paused by the listener"
            }
        }
    }

    private struct RecoveryInput: CustomStringConvertible {
        var startIndex: Int
        var position: Double
        var scenario: RecoveryScenario

        var description: String {
            "track \(startIndex) at \(position) s, \(scenario)"
        }
    }

    private static func recoveryInput(using generator: inout QueueSeededRandomNumberGenerator) -> RecoveryInput {
        let scenario: RecoveryScenario = switch Int.random(in: 0 ..< 10, using: &generator) {
        case 0 ..< 3: .renderStopped(pauseLosesPosition: false)
        case 3 ..< 6: .renderStopped(pauseLosesPosition: true)
        case 6 ..< 8: .stillRendering
        default: .pausedByTheListener
        }
        return RecoveryInput(
            startIndex: Int.random(in: 0 ..< 2, using: &generator),
            position: Double(Int.random(in: 1 ... 20, using: &generator)) / 100,
            scenario: scenario
        )
    }

    /// P-PLY-12: when the engine could not restart and stopped rendering under "playing", the
    /// transport moves to an error state at the position the engine reported before it was
    /// silenced (even when the pause does not keep the frame), the listener is told, the track
    /// stays selected everywhere, nothing renders, and Play reloads the same track at that
    /// position. A failure report that a pause or a restart already overcame changes nothing.
    func testAFailedEngineRecoveryLeavesAResumableErrorAtTheReadPosition() async throws {
        let rates = PropertyHitRates(
            ["renderStopped", "positionLostByPause", "ignoredReport"],
            minimumShare: 0.15
        )
        await forAll(cases: 30, { generator in Self.recoveryInput(using: &generator) }, { input in
            let harness = try await TransportHarness.make(trackCount: 2)
            do {
                let track = harness.tracks[input.startIndex]
                try await harness.facade.play(track: track)
                harness.engine.currentTimeValue = input.position
                switch input.scenario {
                case let .renderStopped(losesPosition):
                    harness.engine.simulateRenderStop()
                    harness.engine.pauseLosesPosition = losesPosition
                    await harness.facade.handleEngineConfigurationRecoveryFailure()
                    let state = harness.stateManager.currentState
                    try require(state.isError, "the transport is \(state), not an error")
                    try require(abs((state.currentTime ?? -1) - input.position) < 0.001, "the error holds \(String(describing: state.currentTime)) s, read \(input.position) s")
                    try require(harness.facade.playbackError != nil, "the listener was not told")
                    try require(!harness.engine.isPlayingValue, "the engine renders under the error")
                    try require(harness.facade.currentTrack?.id == track.id && harness.queueManager.currentTrack?.id == track.id, "the selection moved")
                    let loads = harness.engine.loadedURLs.count
                    try await harness.facade.resume()
                    try require(harness.stateManager.currentState.isPlaying && harness.engine.isPlayingValue, "Play did not resume")
                    try require(harness.engine.loadedURLs.count == loads + 1 && harness.engine.loadedURLs.last == track.url, "Play did not reload the same track")
                    try require(
                        abs((harness.engine.seekPositions.last ?? -1) - input.position) < 0.001,
                        "Play restarted at \(String(describing: harness.engine.seekPositions.last)), expected \(input.position)"
                    )
                    try require(harness.facade.playbackError == nil, "the error outlived the restart")
                case .stillRendering:
                    await harness.facade.handleEngineConfigurationRecoveryFailure()
                    try require(harness.stateManager.currentState.isPlaying && harness.engine.isPlayingValue, "a restart that worked was reported as a failure")
                    try require(harness.facade.playbackError == nil, "a banner for a restart that worked")
                case .pausedByTheListener:
                    await harness.facade.pause()
                    let paused = harness.stateManager.currentState
                    await harness.facade.handleEngineConfigurationRecoveryFailure()
                    try require(harness.stateManager.currentState == paused, "a paused transport was changed by a failure report")
                    try require(harness.facade.playbackError == nil, "a banner for a stop the listener did not hear")
                }
            } catch {
                await harness.tearDown()
                throw error
            }
            await harness.tearDown()
            rates.beginCase()
            if case .renderStopped(let losesPosition) = input.scenario {
                rates.hit("renderStopped")
                rates.hit("positionLostByPause", when: losesPosition)
                rates.hit("ignoredReport", when: false)
            } else {
                rates.hit("renderStopped", when: false)
                rates.hit("positionLostByPause", when: false)
                rates.hit("ignoredReport")
            }
        })
        rates.assertReached()
    }
}

// MARK: - Harness

@MainActor
private final class TransportHarness {
    let facade: AudioEngineFacade
    let engine: TransportEngineDouble
    let stateManager: PlaybackStateManager
    let queueManager: AudioQueueManager
    let tracks: [Track]
    private let suiteName: String
    private let fileURLs: [URL]

    private init(
        facade: AudioEngineFacade,
        engine: TransportEngineDouble,
        stateManager: PlaybackStateManager,
        queueManager: AudioQueueManager,
        tracks: [Track],
        suiteName: String,
        fileURLs: [URL]
    ) {
        self.facade = facade
        self.engine = engine
        self.stateManager = stateManager
        self.queueManager = queueManager
        self.tracks = tracks
        self.suiteName = suiteName
        self.fileURLs = fileURLs
    }

    static func make(trackCount: Int) async throws -> TransportHarness {
        let suiteName = "PlaybackTransportPropertyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(AudioEngineType.avAudioEngine.rawValue, forKey: AudioEnginePreference.storageKey)
        let notificationCenter = NotificationCenter()
        let stateManager = PlaybackStateManager()
        let queueManager = AudioQueueManager(queueStateSuiteName: suiteName)
        let facade = AudioEngineFacade(
            configuration: .default.with(performanceMode: .efficiency),
            sessionManager: AudioSessionManager(notificationCenter: notificationCenter),
            engineFactory: AudioEngineFactory(preferences: defaults),
            stateManager: stateManager,
            queueManager: queueManager,
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false,
            applicationNotificationCenter: notificationCenter
        )
        try await facade.initialize()
        let engine = TransportEngineDouble()
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .wav)

        var fileURLs: [URL] = []
        var tracks: [Track] = []
        for index in 0 ..< trackCount {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("transport-property-\(index)-\(UUID().uuidString)")
                .appendingPathExtension("wav")
            try writePCMFile(to: url)
            fileURLs.append(url)
            tracks.append(Track(
                url: url,
                title: "Transport \(index)",
                artist: "Artist",
                album: "Album",
                audioFormat: "WAV",
                duration: 0.25
            ))
        }
        facade.replaceQueue(with: tracks, startIndex: 0)
        await facade.settlePreparedTransitionRefresh()
        return TransportHarness(
            facade: facade,
            engine: engine,
            stateManager: stateManager,
            queueManager: queueManager,
            tracks: tracks,
            suiteName: suiteName,
            fileURLs: fileURLs
        )
    }

    func tearDown() async {
        await facade.shutdown()
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        for url in fileURLs {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func writePCMFile(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 11_025))
        buffer.frameLength = 11_025
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}

/// Records what the controller asks of the engine.
@MainActor
private final class TransportEngineDouble: AudioEngineService {
    enum Event: Equatable {
        case load(URL)
        case play
        case pause
        case stop
        case seek(TimeInterval)
        case prepareNext(URL)
        case invalidate
    }

    private(set) var events: [Event] = []
    var currentTimeValue: TimeInterval = 0
    /// Matches the generated files so progress ticks never change the state.
    var durationValue: TimeInterval = 0.25
    private(set) var isPlayingValue = false
    /// A pause that does not keep the frame, as an adapter may not.
    var pauseLosesPosition = false

    var loadedURLs: [URL] {
        events.compactMap { event in
            if case let .load(url) = event { url } else { nil }
        }
    }

    var seekPositions: [TimeInterval] {
        events.compactMap { event in
            if case let .seek(time) = event { time } else { nil }
        }
    }

    var currentTime: TimeInterval { get async { currentTimeValue } }
    var duration: TimeInterval { get async { durationValue } }
    var isPlaying: Bool { get async { isPlayingValue } }
    var volume: Float { get async { 1 } }
    var audioFormat: AudioFormat? { get async { .wav } }

    /// The engine stops rendering on its own, as after a failed rebuild.
    func simulateRenderStop() {
        isPlayingValue = false
    }

    func load(url: URL) async throws {
        events.append(.load(url))
        isPlayingValue = false
        currentTimeValue = 0
    }

    func play() async throws {
        events.append(.play)
        isPlayingValue = true
    }

    func pause() async {
        events.append(.pause)
        isPlayingValue = false
        if pauseLosesPosition {
            currentTimeValue = 0
        }
    }

    func stop() async {
        events.append(.stop)
        isPlayingValue = false
    }

    func seek(to time: TimeInterval) async throws {
        events.append(.seek(time))
        currentTimeValue = time
    }

    func setVolume(_: Float) async {}
    func setPlaybackRate(_: Double) async {}
    func applyGainStage(_: GainStagePlan) async {}
    func configure(with _: AudioEngineConfiguration) async throws {}

    func prepareNext(url: URL) async {
        events.append(.prepareNext(url))
    }

    func invalidatePreparedTransition() async {
        events.append(.invalidate)
    }

    func crossfade(to _: URL, duration _: TimeInterval, playbackRate _: Double, gainStage _: GainStagePlan) async throws {}

    func setCompletionHandler(_: @escaping () -> Void) {}

    var metricsAvailability: AudioMetricsAvailability { .available }
    func availableMetrics() async -> AudioMetrics? { .empty }
    func collectMetrics() async {}
}
