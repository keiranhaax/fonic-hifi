import Foundation
@testable import Fonic_HiFi
import XCTest

@MainActor
final class AudioMonitorTests: XCTestCase {
    func testMonitoringTogglesTheEngineHooks() async {
        let hooks = StubEngineHooks()
        let monitor = AudioMonitor(engineHookController: hooks)

        await monitor.startMonitoring(updateInterval: 0.5)
        await monitor.updateMonitoringInterval(5)
        await monitor.stopMonitoring()

        XCTAssertEqual(hooks.events, [.start, .stop])
    }

    func testAttachAndDetachEnginePropagatesToHooks() async {
        let hooks = StubEngineHooks()
        let monitor = AudioMonitor(engineHookController: hooks)
        let engine = StubEngineService(metrics: nil)

        await monitor.attachToEngine(engine)
        await monitor.detachFromEngine()

        XCTAssertEqual(hooks.setEngineValues.count, 2)
        XCTAssertTrue(hooks.setEngineValues[0] is StubEngineService)
        XCTAssertNil(hooks.setEngineValues[1])
    }

    func testCurrentMetricsComeFromTheAttachedEngineOnly() async {
        let monitor = AudioMonitor(engineHookController: StubEngineHooks())
        let empty = await monitor.getCurrentMetrics()
        XCTAssertEqual(empty.engineMetricsAvailability, .unavailable, "no engine, nothing measured")

        let measured = AudioMetrics(
            engineMetricsAvailability: .partial,
            cpuUsage: 12,
            memoryUsage: 1_000,
            bufferUnderruns: 2,
            decodingLatency: 0,
            bufferFillLevel: 0,
            droppedFrames: 0,
            renderLatency: 0.005
        )
        await monitor.attachToEngine(StubEngineService(metrics: measured))
        let reported = await monitor.getCurrentMetrics()
        XCTAssertEqual(reported, measured)

        await monitor.attachToEngine(StubEngineService(metrics: nil))
        let unmeasured = await monitor.getCurrentMetrics()
        XCTAssertEqual(unmeasured.engineMetricsAvailability, .unavailable, "an engine that measures nothing is not zeroes")
    }

    func testPlaybackHealthEventsRemainAvailableOnLiveMonitorSurface() {
        let monitor = AudioMonitor(engineHookController: StubEngineHooks())

        monitor.recordPlaybackHealthEvent(.audioEngineConfigurationRecoveryFailed, detail: "test")

        XCTAssertEqual(monitor.playbackHealthEvents.count, 1)
        XCTAssertEqual(monitor.playbackHealthEvents.first?.detail, "test")
    }

    func testRenderTapFollowsMonitoringLifecycleOfAttachedEngine() async throws {
        // Real engine hooks and a real AVAudioEngine adapter.
        let monitor = AudioMonitor()
        let engine = try AVAudioEngineAdapter()
        let url = try makePCMTestAudioFile(testCase: self)
        try await engine.load(url: url)

        await monitor.attachToEngine(engine)
        XCTAssertFalse(engine.isOutputTapInstalledForTesting, "Attaching alone must not tap the render path")

        await monitor.startMonitoring(updateInterval: 2)
        XCTAssertTrue(engine.isOutputTapInstalledForTesting)

        await monitor.updateMonitoringInterval(5)
        XCTAssertTrue(engine.isOutputTapInstalledForTesting)

        await monitor.stopMonitoring()
        XCTAssertFalse(engine.isOutputTapInstalledForTesting)

        await monitor.startMonitoring(updateInterval: 2)
        await monitor.detachFromEngine()
        XCTAssertFalse(engine.isOutputTapInstalledForTesting, "A detached engine keeps no tap")
        await monitor.stopMonitoring()
        await engine.stop()
    }
}

@MainActor
private final class StubEngineHooks: AudioMonitorEngineHooking {
    enum Event: Equatable {
        case start
        case stop
    }

    private(set) var setEngineValues: [AudioEngineService?] = []
    private(set) var events: [Event] = []

    func setEngine(_ engine: AudioEngineService?) {
        setEngineValues.append(engine)
    }

    func startMonitoring() {
        events.append(.start)
    }

    func stopMonitoring() {
        events.append(.stop)
    }
}

@MainActor
private final class StubEngineService: AudioEngineService {
    private let metrics: AudioMetrics?

    init(metrics: AudioMetrics?) {
        self.metrics = metrics
    }

    var currentTime: TimeInterval { get async { 0 } }
    var duration: TimeInterval { get async { 0 } }
    var isPlaying: Bool { get async { false } }
    var volume: Float { get async { 1.0 } }
    var audioFormat: AudioFormat? { get async { nil } }
    var isBitPerfect: Bool { get async { true } }

    func load(url _: URL) async throws {}
    func play() async throws {}
    func pause() async {}
    func stop() async {}
    func seek(to _: TimeInterval) async throws {}
    func setVolume(_: Float) async {}
    func setPlaybackRate(_: Double) async {}
    func applyGainStage(_: GainStagePlan) async {}
    func configure(with _: AudioEngineConfiguration) async throws {}
    func prepareNext(url _: URL) async {}
    func invalidatePreparedTransition() async {}
    func crossfade(to _: URL, duration _: TimeInterval, playbackRate _: Double, gainStage _: GainStagePlan) async throws {}
    var metricsAvailability: AudioMetricsAvailability { metrics == nil ? .unavailable : .partial }
    func availableMetrics() async -> AudioMetrics? { metrics }
}
