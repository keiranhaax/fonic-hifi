@testable import Fonic_HiFi
import Synchronization
import XCTest

/// Deterministic coverage for the bounded, progress-aware wait that precedes the
/// coordinated copy of a file-provider (iCloud Drive) source.
final class ImportUbiquitousDownloadTests: XCTestCase {
    private typealias Observation = FileImportProcessor.UbiquitousDownloadObservation
    private typealias DownloadError = FileImportProcessor.UbiquitousDownloadError

    private let policy = FileImportProcessor.UbiquitousDownloadPolicy(
        pollInterval: .seconds(1),
        idleTimeout: .seconds(3),
        overallTimeout: .seconds(30)
    )

    func testLocalOrNonUbiquitousItemReturnsWithoutRequestingDownload() async throws {
        for status in [FileImportProcessor.UbiquitousDownloadStatus.local, .notUbiquitous] {
            let clock = ControlledTestClock()
            let probe = ScriptedDownloadProbe(.init(status: status, isDownloading: false, allocatedByteCount: nil))

            try await startWait(probe: probe, clock: clock).value

            XCTAssertEqual(probe.downloadRequestCount, 0)
            XCTAssertEqual(probe.probeCount, 1)
        }
    }

    func testGrowingDownloadKeepsWaitingPastIdleTimeout() async throws {
        let clock = ControlledTestClock()
        let probe = ScriptedDownloadProbe(pending(bytes: 0))
        let wait = startWait(probe: probe, clock: clock)

        // Ten seconds of steady byte growth is well past the three-second idle timeout.
        for step in 1 ... 10 {
            try await clock.waitUntilSleeperCount()
            probe.set(pending(bytes: Int64(step) * 4096))
            clock.advance(by: policy.pollInterval)
        }

        try await clock.waitUntilSleeperCount()
        probe.set(.init(status: .local, isDownloading: false, allocatedByteCount: 40960))
        clock.advance(by: policy.pollInterval)

        try await wait.value
        XCTAssertEqual(probe.downloadRequestCount, 1)
    }

    func testReportedActiveTransferKeepsWaitingWithoutByteGrowth() async throws {
        let clock = ControlledTestClock()
        // iCloud Drive materializes atomically, so an active transfer can show no byte growth.
        let probe = ScriptedDownloadProbe(pending(bytes: 0, isDownloading: true))
        let wait = startWait(probe: probe, clock: clock)

        for _ in 1 ... 10 {
            try await clock.waitUntilSleeperCount()
            clock.advance(by: policy.pollInterval)
        }

        try await clock.waitUntilSleeperCount()
        probe.set(.init(status: .local, isDownloading: false, allocatedByteCount: 1024))
        clock.advance(by: policy.pollInterval)

        try await wait.value
    }

    func testStalledDownloadFailsAtIdleTimeout() async throws {
        let clock = ControlledTestClock()
        let probe = ScriptedDownloadProbe(pending(bytes: 0))
        let wait = startWait(probe: probe, clock: clock)

        for _ in 1 ..< 3 {
            try await clock.waitUntilSleeperCount()
            clock.advance(by: policy.pollInterval)
        }

        // Still waiting two seconds in: the idle timeout has not elapsed yet.
        try await clock.waitUntilSleeperCount()
        clock.advance(by: policy.pollInterval)

        do {
            try await wait.value
            XCTFail("Expected a stalled download to fail")
        } catch let error as DownloadError {
            XCTAssertEqual(error, .stalled)
        }
        XCTAssertEqual(probe.downloadRequestCount, 1)
    }

    func testActiveDownloadIsBoundedByOverallTimeout() async throws {
        let clock = ControlledTestClock()
        let cappedPolicy = FileImportProcessor.UbiquitousDownloadPolicy(
            pollInterval: .seconds(1),
            idleTimeout: .seconds(3),
            overallTimeout: .seconds(5)
        )
        let probe = ScriptedDownloadProbe(pending(bytes: 0, isDownloading: true))
        let wait = startWait(probe: probe, clock: clock, policy: cappedPolicy)

        for _ in 1 ..< 5 {
            try await clock.waitUntilSleeperCount()
            clock.advance(by: cappedPolicy.pollInterval)
        }

        try await clock.waitUntilSleeperCount()
        clock.advance(by: cappedPolicy.pollInterval)

        do {
            try await wait.value
            XCTFail("Expected the overall cap to end the wait")
        } catch let error as DownloadError {
            XCTAssertEqual(error, .timedOut)
        }
    }

    func testCancellationStopsWaitingWithoutFurtherProbes() async throws {
        let clock = ControlledTestClock()
        let probe = ScriptedDownloadProbe(pending(bytes: 0, isDownloading: true))
        let wait = startWait(probe: probe, clock: clock)

        try await clock.waitUntilSleeperCount()
        let probesBeforeCancellation = probe.probeCount
        wait.cancel()

        do {
            try await wait.value
            XCTFail("Expected cancellation to end the wait")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(probe.probeCount, probesBeforeCancellation)
    }

    func testProviderDownloadErrorEndsTheWait() async throws {
        let clock = ControlledTestClock()
        let probe = ScriptedDownloadProbe(pending(bytes: 0, isDownloading: true))
        let wait = startWait(probe: probe, clock: clock)

        try await clock.waitUntilSleeperCount()
        probe.failNextProbes()
        clock.advance(by: policy.pollInterval)

        do {
            try await wait.value
            XCTFail("Expected the provider error to propagate")
        } catch is ScriptedDownloadFailure {
            // Expected.
        }
    }

    // MARK: - Helpers

    private func pending(bytes: Int64, isDownloading: Bool = false) -> Observation {
        Observation(status: .pending, isDownloading: isDownloading, allocatedByteCount: bytes)
    }

    private func startWait(
        probe: ScriptedDownloadProbe,
        clock: ControlledTestClock,
        policy: FileImportProcessor.UbiquitousDownloadPolicy? = nil
    ) -> Task<Void, any Error> {
        let policy = policy ?? self.policy
        return Task {
            try await FileImportProcessor.awaitUbiquitousDownload(
                policy: policy,
                clock: clock,
                probe: { try probe.observe() },
                requestDownload: { probe.recordDownloadRequest() }
            )
        }
    }
}

private struct ScriptedDownloadFailure: Error {}

/// Scripted file-provider state shared between the waiting task and the test.
private final class ScriptedDownloadProbe: Sendable {
    private struct State {
        var observation: FileImportProcessor.UbiquitousDownloadObservation
        var fails = false
        var probeCount = 0
        var downloadRequestCount = 0
    }

    private let state: Mutex<State>

    init(_ observation: FileImportProcessor.UbiquitousDownloadObservation) {
        state = Mutex(State(observation: observation))
    }

    var probeCount: Int { state.withLock { $0.probeCount } }
    var downloadRequestCount: Int { state.withLock { $0.downloadRequestCount } }

    func set(_ observation: FileImportProcessor.UbiquitousDownloadObservation) {
        state.withLock { $0.observation = observation }
    }

    func failNextProbes() {
        state.withLock { $0.fails = true }
    }

    func recordDownloadRequest() {
        state.withLock { $0.downloadRequestCount += 1 }
    }

    func observe() throws -> FileImportProcessor.UbiquitousDownloadObservation {
        let (observation, fails) = state.withLock { state in
            state.probeCount += 1
            return (state.observation, state.fails)
        }
        if fails { throw ScriptedDownloadFailure() }
        return observation
    }
}
