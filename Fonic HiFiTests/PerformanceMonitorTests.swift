@testable import Fonic_HiFi
import XCTest

final class PerformanceMonitorTests: XCTestCase {
    @MainActor
    func testDiagnosticHistoryRetainsOnlyTheNewestEvents() async {
        await forAll(cases: 16, { rng in
            (Int.random(in: 0 ... 50, using: &rng), Int.random(in: 0 ... 350, using: &rng))
        }) { input in
            let (capacity, count) = input
            let log = PlaybackHealthEventLog(capacity: capacity)
            let monitor = PerformanceMonitor()
            let labels = (0 ..< count).map { "event-\($0)" }
            for label in labels {
                log.record(.mediaServicesResetDetected, detail: label)
                await monitor.recordCrash(label)
            }
            let report = await monitor.generateReport()
            try require(log.events.compactMap(\.detail) == Array(labels.suffix(max(1, capacity))), "incorrect health timeline")
            try require(report.errorMetrics.crashReasons == Array(labels.suffix(200)), "incorrect crash history")
            try require(report.errorMetrics.crashCount == count, "trimming lost the aggregate count")
        }
    }

    func testReportPreservesAggregatesWhileBoundingRetainedDetail() async {
        let monitor = PerformanceMonitor()

        for index in 1 ... 1_001 {
            await monitor.recordAudioLatency(0.001)
            await monitor.recordMemoryUsage(Int64(index))
            await monitor.recordSearchLatency(0.001, resultCount: index)
        }

        for index in 1 ... 205 {
            await monitor.recordError(TestError.sample, context: "test")
            await monitor.recordCrash("crash-\(index)")
        }

        let report = await monitor.generateReport()

        XCTAssertEqual(report.audioMetrics.formatSwitchCount, 0)
        XCTAssertEqual(report.audioMetrics.averageLatency, 0.001, accuracy: 0.0001)
        XCTAssertEqual(report.audioMetrics.maxLatency, 0.001, accuracy: 0.0001)
        XCTAssertEqual(report.memoryMetrics.averageUsage, 501)
        XCTAssertEqual(report.memoryMetrics.peakUsage, 1_001)
        XCTAssertEqual(report.performanceMetrics.averageSearchLatency, 0.001, accuracy: 0.0001)
        XCTAssertEqual(report.performanceMetrics.p95SearchLatency, 0.001, accuracy: 0.0001)
        XCTAssertEqual(report.errorMetrics.totalErrors, 205)
        XCTAssertEqual(report.errorMetrics.errorsByType[String(describing: TestError.self)], 205)
        XCTAssertEqual(report.errorMetrics.crashCount, 205)
        XCTAssertEqual(report.errorMetrics.crashReasons.count, 200)
        XCTAssertEqual(report.errorMetrics.crashReasons.last, "crash-205")
    }

    func testResetClearsAggregatesAndRetainedDetail() async {
        let monitor = PerformanceMonitor()

        await monitor.recordAudioLatency(0.2)
        await monitor.recordMemoryUsage(10_000)
        await monitor.recordSearchLatency(0.3, resultCount: 1)
        await monitor.recordError(TestError.sample, context: "test")
        await monitor.recordCrash("test")
        await monitor.reset()

        let report = await monitor.generateReport()

        XCTAssertEqual(report.audioMetrics.averageLatency, 0)
        XCTAssertEqual(report.audioMetrics.maxLatency, 0)
        XCTAssertEqual(report.memoryMetrics.averageUsage, 0)
        XCTAssertEqual(report.memoryMetrics.peakUsage, 0)
        XCTAssertEqual(report.performanceMetrics.averageSearchLatency, 0)
        XCTAssertEqual(report.performanceMetrics.p95SearchLatency, 0)
        XCTAssertEqual(report.errorMetrics.totalErrors, 0)
        XCTAssertEqual(report.errorMetrics.crashCount, 0)
        XCTAssertTrue(report.errorMetrics.crashReasons.isEmpty)
    }
}

private enum TestError: Error {
    case sample
}
