@testable import Fonic_HiFi
import UIKit
import XCTest

@MainActor
final class AudioMonitoringCollectorsTests: XCTestCase {
    func testEngineMetricsCollectorReportsUnavailableWhenEngineMissing() async {
        let collector = EngineMetricsCollector()

        let metrics = await collector.metrics(for: nil)

        XCTAssertEqual(metrics.bufferUnderruns, 0)
        XCTAssertFalse(metrics.isBitPerfect)
        XCTAssertEqual(metrics.availability, .unavailable)
    }

    func testEngineMetricsCollectorMapsAudioMetrics() async {
        let expected = AudioMetrics(
            cpuUsage: 45,
            memoryUsage: 128_000_000,
            bufferUnderruns: 3,
            decodingLatency: 0.012,
            bufferFillLevel: 0.62,
            droppedFrames: 5,
            renderLatency: 0.018,
            currentBitrate: 2_800_000,
            averageLatency: 0.02,
            peakLatency: 0.04,
            glitchCount: 1,
            sampleRate: 96000,
            bitDepth: 24,
            channelCount: 2,
            engineType: "AudioKit",
            audioFormat: "flac",
            isBitPerfect: true,
            bufferSize: 1024,
            bufferResets: 2,
            averageBufferFill: 0.75,
            underrunRate: 0.2,
            timeSinceLastUnderrun: 10,
            diskIOPS: 80,
            networkBandwidth: 256_000,
            thermalPressure: 0.2,
            batteryUsageRate: 120,
            threadUtilization: ThreadUtilization(audioThreadCPU: 20, decoderThreadCPU: 10, ioThreadCPU: 5, mainThreadCPU: 3, activeThreadCount: 4),
            estimatedSNR: 95,
            dynamicRange: 110,
            frequencyResponseScore: 0.92,
            jitter: 0.0008,
            clockDrift: 0.0002,
            recoverableErrors: 1,
            criticalErrors: 0,
            recoverySuccessRate: 0.9,
            lastRecoveryTime: 0.5,
            performanceScore: 0.88,
            qualityScore: 0.91,
            reliabilityScore: 0.93,
            efficiencyScore: 0.85,
        )

        let engine = StubAudioEngine(metrics: expected)
        let collector = EngineMetricsCollector()

        let metrics = await collector.metrics(for: engine)

        XCTAssertEqual(metrics.bufferUnderruns, expected.bufferUnderruns)
        XCTAssertEqual(metrics.droppedFrames, expected.droppedFrames)
        XCTAssertEqual(metrics.renderLatency, expected.renderLatency)
        XCTAssertTrue(metrics.isBitPerfect)
        XCTAssertEqual(metrics.threadUtilization.audioThreadCPU, expected.threadUtilization.audioThreadCPU)
        XCTAssertEqual(metrics.recoverySuccessRate, expected.recoverySuccessRate, accuracy: 0.0001)
        XCTAssertEqual(metrics.lastRecoveryTime, expected.lastRecoveryTime)
        XCTAssertEqual(metrics.availability, .available)
    }

    func testSystemMetricsCollectorProvidesRuntimeValues() async {
        let collector = SystemMetricsCollector()
        await collector.startMonitoring()

        let metrics = await collector.collectCurrentMetrics()

        XCTAssertGreaterThanOrEqual(metrics.cpuUsage, 0)
        XCTAssertLessThanOrEqual(metrics.cpuUsage, 100)
        XCTAssertGreaterThanOrEqual(metrics.memoryUsage, 0)
        XCTAssertGreaterThanOrEqual(metrics.diskIOPS, 0)
        XCTAssertGreaterThanOrEqual(metrics.networkBandwidth, 0)
        if let batteryRate = metrics.batteryUsageRate {
            XCTAssertGreaterThanOrEqual(batteryRate, 0)
        }
    }

    func testStopMonitoringSwitchesOffOnlyTheBatteryMonitoringItEnabled() async {
        let device = UIDevice.current
        let original = device.isBatteryMonitoringEnabled
        addTeardownBlock { @MainActor in device.isBatteryMonitoringEnabled = original }

        device.isBatteryMonitoringEnabled = false
        let collector = SystemMetricsCollector()
        await collector.startMonitoring()
        XCTAssertTrue(device.isBatteryMonitoringEnabled)
        await collector.stopMonitoring()
        XCTAssertFalse(device.isBatteryMonitoringEnabled, "the collector releases what it switched on")

        device.isBatteryMonitoringEnabled = true
        let borrowing = SystemMetricsCollector()
        await borrowing.startMonitoring()
        await borrowing.stopMonitoring()
        XCTAssertTrue(device.isBatteryMonitoringEnabled, "someone else's battery monitoring stays on")
    }

    func testCPUSampleMapsMachTickOrder() {
        let sample = SystemMetricsCollector.makeCPUSample(from: (1, 2, 3, 4))

        XCTAssertEqual(sample.user, 1)
        XCTAssertEqual(sample.system, 2)
        XCTAssertEqual(sample.idle, 3)
        XCTAssertEqual(sample.nice, 4)
    }

    func testCPUUsageExcludesIdleTicks() throws {
        let previous = SystemMetricsCollector.CPUSample(user: 100, system: 100, idle: 100, nice: 100)
        let current = SystemMetricsCollector.CPUSample(user: 110, system: 120, idle: 170, nice: 100)

        let usage = try XCTUnwrap(SystemMetricsCollector.cpuUsage(previous: previous, current: current))

        XCTAssertEqual(usage, 30, accuracy: 0.0001)
    }

    func testCounterDeltaRejectsCounterReset() {
        XCTAssertEqual(SystemMetricsCollector.counterDelta(UInt32(12), UInt32(7)), 5)
        XCTAssertEqual(SystemMetricsCollector.counterDelta(UInt64(12), UInt64(7)), 5)
        XCTAssertNil(SystemMetricsCollector.counterDelta(UInt32(7), UInt32(12)))
        XCTAssertNil(SystemMetricsCollector.counterDelta(UInt64(7), UInt64(12)))
    }

    func testBoundedInt64RateRejectsInvalidAndOverflowingValues() {
        XCTAssertEqual(SystemMetricsCollector.boundedInt64Rate(delta: 1_000, elapsed: 2), 500)
        XCTAssertNil(SystemMetricsCollector.boundedInt64Rate(delta: -1, elapsed: 1))
        XCTAssertNil(SystemMetricsCollector.boundedInt64Rate(delta: 1, elapsed: 0))
        XCTAssertNil(SystemMetricsCollector.boundedInt64Rate(delta: .greatestFiniteMagnitude, elapsed: 0.001))
    }

    func testCPUUsageRejectsCounterReset() {
        let previous = SystemMetricsCollector.CPUSample(user: 100, system: 100, idle: 100, nice: 100)
        let reset = SystemMetricsCollector.CPUSample(user: 10, system: 120, idle: 170, nice: 100)

        XCTAssertNil(SystemMetricsCollector.cpuUsage(previous: previous, current: reset))
    }

    func testSystemMetricsCollectorReportsSystemAudioMetrics() async {
        let collector = SystemMetricsCollector()
        await collector.startMonitoring()

        let metrics = await collector.collectSystemMetrics()

        XCTAssertGreaterThanOrEqual(metrics.systemAudioCPU, 0)
        XCTAssertLessThanOrEqual(metrics.systemAudioCPU, 100)
        XCTAssertGreaterThanOrEqual(metrics.activeAudioSessions, 1)
        XCTAssertGreaterThanOrEqual(metrics.systemAudioMemory, 0)
        XCTAssertGreaterThan(metrics.deviceInfo.sampleRate, 0)
        XCTAssertGreaterThan(metrics.deviceInfo.channels, 0)
        XCTAssertGreaterThan(metrics.deviceInfo.bufferSize, 0)
        XCTAssertGreaterThanOrEqual(metrics.audioUnitLoad, 0)
        XCTAssertLessThanOrEqual(metrics.audioUnitLoad, 1)
    }

    func testThermalStateMonitorProvidesNominalState() async {
        let monitor = ThermalStateMonitor()

        await monitor.startMonitoring()
        let info = await monitor.getCurrentState()

        XCTAssertEqual(info.thermalState, .nominal)
        XCTAssertFalse(info.isThrottling)
        XCTAssertTrue(info.recommendedAdjustments.isEmpty)
    }

    func testInterruptionStatsTrackerAggregatesInformation() async {
        let tracker = InterruptionStatsTracker()
        let start = Date()

        let begin = AudioSessionInterruption(
            type: .began,
            shouldResume: false,
            timestamp: start,
            category: .phoneCall
        )

        let end = AudioSessionInterruption(
            type: .ended,
            shouldResume: true,
            timestamp: start.addingTimeInterval(2),
            category: .phoneCall
        )

        await tracker.recordInterruption(begin)
        await tracker.recordInterruption(end)

        let stats = await tracker.getStatistics()

        XCTAssertEqual(stats.totalInterruptions, 2)
        XCTAssertEqual(stats.interruptionsByType[.began], 1)
        XCTAssertEqual(stats.interruptionsByType[.ended], 1)
        XCTAssertEqual(stats.averageInterruptionDuration, 2, accuracy: 0.001)
        XCTAssertEqual(stats.longestInterruptionDuration, 2, accuracy: 0.001)
        XCTAssertEqual(stats.recoverySuccessRate, 1.0, accuracy: 0.0001)
        XCTAssertEqual(stats.lastInterruptionTime, end.timestamp)
    }

    func testInterruptionStatsTrackerPreservesTotalsWhenHistoryIsBounded() async {
        let tracker = InterruptionStatsTracker()
        let start = Date()

        for index in 0 ..< 250 {
            let beganAt = start.addingTimeInterval(Double(index * 2))
            await tracker.recordInterruption(
                AudioSessionInterruption(type: .began, timestamp: beganAt, category: .phoneCall)
            )
            await tracker.recordInterruption(
                AudioSessionInterruption(type: .ended, shouldResume: true, timestamp: beganAt.addingTimeInterval(1), category: .phoneCall)
            )
        }

        let stats = await tracker.getStatistics()

        XCTAssertEqual(stats.totalInterruptions, 500)
        XCTAssertEqual(stats.interruptionsByType[.began], 250)
        XCTAssertEqual(stats.interruptionsByType[.ended], 250)
        XCTAssertEqual(stats.averageInterruptionDuration, 1, accuracy: 0.001)
        XCTAssertEqual(stats.longestInterruptionDuration, 1, accuracy: 0.001)
        XCTAssertEqual(stats.recoverySuccessRate, 1, accuracy: 0.0001)
    }

    func testAudioSessionAnalyticsTracksHistoryAndCounters() {
        let analytics = AudioSessionAnalytics(maxEntries: 3)

        analytics.startNewSession(at: Date(timeIntervalSince1970: 0))

        for index in 0..<5 {
            let metric = AudioMetrics(
                cpuUsage: Float(index) * 10,
                memoryUsage: Int64(index) * 1_000,
                bufferUnderruns: index,
                decodingLatency: Double(index) * 0.01,
                bufferFillLevel: 1 - (Float(index) * 0.1),
                droppedFrames: index,
                renderLatency: Double(index) * 0.02
            )
            analytics.append(metric)
            analytics.recordPerformanceCounters(for: metric)
        }

        XCTAssertEqual(analytics.historySnapshot.count, 3)
        XCTAssertEqual(analytics.latestMetric?.bufferUnderruns, 4)
        XCTAssertEqual(analytics.performanceCounters["total_samples"], 5)
        XCTAssertEqual(analytics.performanceCounters["cpu_max"], 40)
        XCTAssertNotNil(analytics.sessionStartTime)

        let average = analytics.averageMetrics()
        XCTAssertGreaterThan(average.cpuUsage, 0)
        XCTAssertGreaterThan(analytics.peakMetrics().renderLatency, 0)
        XCTAssertNotEqual(analytics.overallHealth(), .critical)
        XCTAssertGreaterThan(analytics.sessionPerformanceScore(), 0)
    }

}

@MainActor
private final class StubAudioEngine: AudioEngineService {
    private let storedMetrics: AudioMetrics

    init(metrics: AudioMetrics) {
        storedMetrics = metrics
    }

    var currentTime: TimeInterval { get async { 0 } }
    var duration: TimeInterval { get async { 0 } }
    var isPlaying: Bool { get async { false } }
    var volume: Float { get async { 1 } }
    var audioFormat: AudioFormat? { get async { nil } }
    var metricsAvailability: AudioMetricsAvailability { .available }

    func load(url _: URL) async throws {}
    func play() async throws {}
    func pause() async {}
    func stop() async {}
    func seek(to _: TimeInterval) async throws {}
    func setVolume(_: Float) async {}
    func configure(with _: AudioEngineConfiguration) async throws {}
    func prepareNext(url _: URL) async {}
    func invalidatePreparedTransition() async {}
    func crossfade(to _: URL, duration _: TimeInterval, playbackRate _: Double, gainStage _: GainStagePlan) async throws {}
    func availableMetrics() async -> AudioMetrics? { storedMetrics }
    func collectMetrics() async {}
    func setPlaybackRate(_: Double) async {}
    func applyGainStage(_: GainStagePlan) async {}
}
