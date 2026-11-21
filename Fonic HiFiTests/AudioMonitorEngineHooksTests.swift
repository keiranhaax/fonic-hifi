@testable import Fonic_HiFi
import XCTest

@MainActor
final class AudioMonitorEngineHooksTests: XCTestCase {
    func testRuntimeMonitoringActivationFollowsMonitoringState() {
        let engine = StubEngine()
        let hooks = makeHooks()

        hooks.setEngine(engine)
        XCTAssertEqual(engine.runtimeMonitoringActivations, [false])

        hooks.startMonitoring()
        XCTAssertEqual(engine.runtimeMonitoringActivations, [false, true])

        hooks.stopMonitoring()
        XCTAssertEqual(engine.runtimeMonitoringActivations, [false, true, false])
    }

    func testReplacingEngineMovesRuntimeMonitoringActivation() {
        let first = StubEngine()
        let second = StubEngine()
        let hooks = makeHooks()

        hooks.setEngine(first)
        hooks.startMonitoring()
        hooks.setEngine(second)
        XCTAssertEqual(first.runtimeMonitoringActivations, [false, true, false])
        XCTAssertEqual(second.runtimeMonitoringActivations, [true])

        hooks.setEngine(nil)
        XCTAssertEqual(second.runtimeMonitoringActivations, [true, false])
        hooks.stopMonitoring()
    }

    func testReattachingSameEngineKeepsRuntimeMonitoringActive() {
        let engine = StubEngine()
        let hooks = makeHooks()

        hooks.setEngine(engine)
        hooks.startMonitoring()
        hooks.setEngine(engine)

        XCTAssertEqual(engine.runtimeMonitoringActivations, [false, true, true])
        hooks.stopMonitoring()
    }

    private func makeHooks() -> AudioMonitorEngineHooks {
        AudioMonitorEngineHooks()
    }
}

@MainActor
private final class StubEngine: AudioEngineService {
    let metricsAvailability: AudioMetricsAvailability

    init(metricsAvailability: AudioMetricsAvailability = .partial) {
        self.metricsAvailability = metricsAvailability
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

    func availableMetrics() async -> AudioMetrics? {
        AudioMetrics(cpuUsage: 0, memoryUsage: 0, bufferUnderruns: 0, decodingLatency: 0, bufferFillLevel: 1, droppedFrames: 0, renderLatency: 0)
    }

    private(set) var runtimeMonitoringActivations: [Bool] = []

    func setRuntimeMonitoringActive(_ isActive: Bool) {
        runtimeMonitoringActivations.append(isActive)
    }
}
