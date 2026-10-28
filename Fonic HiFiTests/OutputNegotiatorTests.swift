@testable import Fonic_HiFi
import AVFoundation
import XCTest

@MainActor
final class OutputNegotiatorTests: XCTestCase {
    func testPrepareRequestsRateBufferAndChannelsInOrder() async {
        let session = NegotiatorSessionStub(snapshots: [.active(rate: 44_100)])
        let negotiator = makeNegotiator(session: session)

        await negotiator.prepare(makeRequest(sampleRate: 44_100, performanceMode: .balanced))
        await negotiator.prepare(makeRequest(sampleRate: 96_000, channels: 6, performanceMode: .quality))

        XCTAssertEqual(
            session.eventLog,
            [
                "currentIOBufferDuration",
                "setPreferredSampleRate", "setPreferredIOBufferDuration", "setPreferredOutputChannels",
                "setPreferredSampleRate", "setPreferredIOBufferDuration", "setPreferredOutputChannels",
            ]
        )
        XCTAssertEqual(session.preferredSampleRates, [44_100, 96_000])
        XCTAssertEqual(session.preferredOutputChannels, [2, 6])
        XCTAssertEqual(session.preferredIOBufferDurations.count, 2)
        XCTAssertEqual(session.preferredIOBufferDurations[0], 512 / 44_100, accuracy: 1e-9)
        XCTAssertEqual(session.preferredIOBufferDurations[1], 2_048 / 96_000, accuracy: 1e-9)
    }

    func testMatchedOnFirstSnapshotNeedsNoSettleWindow() async {
        let session = NegotiatorSessionStub(snapshots: [.active(rate: 44_100)])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)
        let request = makeRequest(sampleRate: 44_100)

        await negotiator.prepare(request)
        let result = await negotiator.verify(request)

        XCTAssertEqual(result.outcome, .matched)
        XCTAssertEqual(result.attempts, 0)
        XCTAssertEqual(result.sessionSampleRate, 44_100)
        XCTAssertEqual(result.sessionChannels, 2)
        XCTAssertTrue(result.failureReasons.isEmpty)
        XCTAssertTrue(result.isVerified)
        XCTAssertEqual(sleeps.durations, [])
        XCTAssertEqual(session.preferredSampleRates, [44_100])
    }

    func testRateFollowingRouteWalksSourceRateThenIntegerMultiples() async {
        let session = NegotiatorSessionStub(snapshots: [
            .active(rate: 48_000),
            .active(rate: 48_000),
            .active(rate: 88_200),
        ])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)
        let request = makeRequest(sampleRate: 44_100)

        await negotiator.prepare(request)
        let result = await negotiator.verify(request)

        XCTAssertEqual(result.outcome, .resampled(sessionRate: 88_200))
        XCTAssertEqual(result.attempts, 2)
        XCTAssertEqual(session.preferredSampleRates, [44_100, 44_100, 88_200])
        XCTAssertEqual(sleeps.durations, [0.5, 0.5])
        XCTAssertEqual(result.failureReasons, [.sampleRateMismatch(source: 44_100, output: 88_200)])
        XCTAssertTrue(result.isVerified)
    }

    func testCandidateOrderStaysInsideTheSourceRateFamily() {
        XCTAssertEqual(makeRequest(sampleRate: 44_100).sampleRateCandidates, [44_100, 88_200, 176_400])
        XCTAssertEqual(makeRequest(sampleRate: 48_000).sampleRateCandidates, [48_000, 96_000, 192_000])
        XCTAssertEqual(makeRequest(sampleRate: 96_000).sampleRateCandidates, [96_000, 192_000])
        XCTAssertEqual(makeRequest(sampleRate: 192_000).sampleRateCandidates, [192_000])
        XCTAssertEqual(makeRequest(sampleRate: 0).sampleRateCandidates, [])
    }

    func testSettleLoopIsBoundedByMaxAttempts() async {
        let session = NegotiatorSessionStub(snapshots: [.active(rate: 48_000)])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps, maxAttempts: 3)
        let request = makeRequest(sampleRate: 44_100)

        let result = await negotiator.verify(request)

        XCTAssertEqual(result.outcome, .resampled(sessionRate: 48_000))
        XCTAssertEqual(result.attempts, 3)
        XCTAssertEqual(session.preferredSampleRates, [44_100, 88_200, 176_400])
        XCTAssertEqual(sleeps.durations.count, 3)
    }

    func testDefaultAttemptLimitTriesTheSourceRateThenItsDouble() async {
        let session = NegotiatorSessionStub(snapshots: [.active(rate: 48_000)])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)

        let result = await negotiator.verify(makeRequest(sampleRate: 44_100))

        XCTAssertEqual(result.outcome, .resampled(sessionRate: 48_000))
        XCTAssertEqual(result.attempts, 2)
        XCTAssertEqual(session.preferredSampleRates, [44_100, 88_200])
        XCTAssertEqual(sleeps.durations, [0.5, 0.5])
    }

    func testFixedRateRouteReportsMismatchWithoutWaiting() async {
        let session = NegotiatorSessionStub(snapshots: [
            .active(rate: 48_000, port: AVAudioSession.Port.bluetoothA2DP.rawValue),
        ])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)

        let result = await negotiator.verify(makeRequest(sampleRate: 44_100))

        XCTAssertEqual(result.outcome, .resampled(sessionRate: 48_000))
        XCTAssertEqual(result.attempts, 0)
        XCTAssertEqual(sleeps.durations, [])
        XCTAssertEqual(session.preferredSampleRates, [])
    }

    func testVerifyWithoutSettlingReportsTheSessionAsIs() async {
        let session = NegotiatorSessionStub(snapshots: [.active(rate: 48_000)])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)

        let result = await negotiator.verify(makeRequest(sampleRate: 44_100), allowSettling: false)

        XCTAssertEqual(result.outcome, .resampled(sessionRate: 48_000))
        XCTAssertEqual(result.attempts, 0)
        XCTAssertEqual(sleeps.durations, [])
    }

    func testInactiveSessionIsUnverified() async {
        let session = NegotiatorSessionStub(snapshots: [.inactive])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)

        let result = await negotiator.verify(makeRequest(sampleRate: 44_100))

        XCTAssertEqual(result.outcome, .unverified(reason: "Audio session is not active"))
        XCTAssertFalse(result.isVerified)
        XCTAssertEqual(result.attempts, 0)
        XCTAssertEqual(sleeps.durations, [])
    }

    func testReducedChannelsAndOtherAudioAreReported() async {
        let session = NegotiatorSessionStub(snapshots: [
            .active(rate: 96_000, channels: 2, otherAudioPlaying: true),
        ])
        let negotiator = makeNegotiator(session: session)

        let result = await negotiator.verify(makeRequest(sampleRate: 96_000, channels: 6))

        XCTAssertEqual(result.outcome, .channelsReduced(sessionChannels: 2))
        XCTAssertTrue(result.otherAudioPlaying)
        XCTAssertEqual(
            result.failureReasons,
            [.channelMismatch(source: 6, output: 2), .exclusiveAccessBlocked(blockingApp: nil)]
        )
        XCTAssertTrue(result.isVerified)
    }

    func testCancellationDuringASettleWindowReturnsUnverified() async {
        let session = NegotiatorSessionStub(snapshots: [.active(rate: 48_000)])
        let sleeps = SleepRecorder()
        sleeps.error = CancellationError()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)

        let result = await negotiator.verify(makeRequest(sampleRate: 44_100))

        XCTAssertEqual(result.outcome, .unverified(reason: "Negotiation cancelled"))
        XCTAssertEqual(result.attempts, 1)
        XCTAssertEqual(sleeps.durations, [0.5])
    }

    // MARK: - Fixed sample-rate policy

    func testFixedPolicyPreparesAndSettlesOnTheFixedRateInOrder() async {
        let session = NegotiatorSessionStub(snapshots: [
            .active(rate: 48_000),
            .active(rate: 44_100),
        ])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)
        let request = makeRequest(sampleRate: 44_100, performanceMode: .quality, fixedSampleRate: 44_100)

        await negotiator.prepare(request)
        let result = await negotiator.verify(request)

        XCTAssertEqual(
            session.eventLog,
            [
                "currentIOBufferDuration",
                "setPreferredSampleRate", "setPreferredIOBufferDuration", "setPreferredOutputChannels",
                "outputSnapshot",
                "setPreferredSampleRate",
                "outputSnapshot",
            ]
        )
        XCTAssertEqual(session.preferredSampleRates, [44_100, 44_100])
        XCTAssertEqual(session.preferredIOBufferDurations.first ?? 0, 2_048 / 44_100, accuracy: 1e-9)
        XCTAssertEqual(sleeps.durations, [0.5])
        XCTAssertEqual(result.outcome, .matched)
        XCTAssertEqual(result.attempts, 1)
        XCTAssertTrue(result.failureReasons.isEmpty)
    }

    func testFixedPolicyHoldsTheSessionAndStillReportsResamplingForOtherSources() async {
        let session = NegotiatorSessionStub(snapshots: [.active(rate: 44_100)])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)
        let request = makeRequest(sampleRate: 96_000, performanceMode: .quality, fixedSampleRate: 44_100)

        await negotiator.prepare(request)
        let result = await negotiator.verify(request)

        // The session already runs at the held rate, so nothing re-locks, but
        // the 96 kHz source is still graded as resampled.
        XCTAssertEqual(session.preferredSampleRates, [44_100])
        XCTAssertEqual(session.preferredIOBufferDurations.first ?? 0, 2_048 / 44_100, accuracy: 1e-9)
        XCTAssertEqual(sleeps.durations, [])
        XCTAssertEqual(result.attempts, 0)
        XCTAssertEqual(result.outcome, .resampled(sessionRate: 44_100))
        XCTAssertEqual(result.sessionSampleRate, 44_100)
        XCTAssertEqual(result.failureReasons, [.sampleRateMismatch(source: 96_000, output: 44_100)])
        XCTAssertTrue(result.isVerified)
    }

    func testFixedPolicyRepeatsTheFixedRateInsteadOfWalkingMultiples() async {
        let session = NegotiatorSessionStub(snapshots: [.active(rate: 48_000)])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)
        let request = makeRequest(sampleRate: 44_100, fixedSampleRate: 44_100)

        await negotiator.prepare(request)
        let result = await negotiator.verify(request)

        XCTAssertEqual(session.preferredSampleRates, [44_100, 44_100, 44_100], "never 88.2 kHz under a fixed rate")
        XCTAssertEqual(sleeps.durations, [0.5, 0.5])
        XCTAssertEqual(result.attempts, OutputNegotiator.defaultMaxAttempts)
        XCTAssertEqual(result.outcome, .resampled(sessionRate: 48_000))
        XCTAssertEqual(result.failureReasons, [.sampleRateMismatch(source: 44_100, output: 48_000)])
    }

    func testFixedPolicyOnAFixedRateRouteReportsWithoutWaiting() async {
        let session = NegotiatorSessionStub(snapshots: [
            .active(rate: 48_000, port: AVAudioSession.Port.bluetoothA2DP.rawValue),
        ])
        let sleeps = SleepRecorder()
        let negotiator = makeNegotiator(session: session, sleeps: sleeps)
        let request = makeRequest(sampleRate: 44_100, fixedSampleRate: 44_100)

        let result = await negotiator.verify(request)

        XCTAssertEqual(result.outcome, .resampled(sessionRate: 48_000))
        XCTAssertEqual(result.attempts, 0)
        XCTAssertEqual(sleeps.durations, [])
        XCTAssertEqual(session.preferredSampleRates, [])
    }

    func testFixedRateIsTheOnlyCandidateAndInvalidRatesFollowTheSource() {
        let fixed = makeRequest(sampleRate: 96_000, fixedSampleRate: 48_000)
        XCTAssertEqual(fixed.sampleRateCandidates, [48_000])
        XCTAssertEqual(fixed.requestedSampleRate, 48_000)
        XCTAssertEqual(fixed.sampleRate, 96_000)

        let source = fixed.with(fixedSampleRate: nil)
        XCTAssertEqual(source.requestedSampleRate, 96_000)
        XCTAssertEqual(source.sampleRateCandidates, [96_000, 192_000])
        XCTAssertEqual(source.with(fixedSampleRate: 48_000), fixed)

        XCTAssertNil(makeRequest(sampleRate: 44_100, fixedSampleRate: 0).fixedSampleRate)
        XCTAssertNil(makeRequest(sampleRate: 44_100, fixedSampleRate: .nan).fixedSampleRate)
        XCTAssertEqual(makeRequest(sampleRate: 44_100, fixedSampleRate: -1).requestedSampleRate, 44_100)
    }

    func testReleaseRestoresTheCapturedBufferDurationOnce() async {
        let session = NegotiatorSessionStub(snapshots: [.active(rate: 44_100)])
        session.ioBufferDuration = 0.0232
        let negotiator = makeNegotiator(session: session)
        let request = makeRequest(sampleRate: 44_100)

        await negotiator.release()
        XCTAssertEqual(session.preferredIOBufferDurations, [])

        await negotiator.prepare(request)
        session.ioBufferDuration = 0.0116
        await negotiator.prepare(request)
        await negotiator.release()
        await negotiator.release()

        XCTAssertEqual(session.preferredIOBufferDurations.count, 3)
        XCTAssertEqual(session.preferredIOBufferDurations[2], 0.0232, accuracy: 1e-9)

        // After a release the next prepare captures the then-current value.
        await negotiator.prepare(request)
        await negotiator.release()
        XCTAssertEqual(session.preferredIOBufferDurations.count, 5)
        XCTAssertEqual(session.preferredIOBufferDurations[4], 0.0116, accuracy: 1e-9)
    }

    // MARK: - Helpers

    private func makeNegotiator(
        session: NegotiatorSessionStub,
        sleeps: SleepRecorder = SleepRecorder(),
        maxAttempts: Int = OutputNegotiator.defaultMaxAttempts
    ) -> OutputNegotiator {
        OutputNegotiator(
            sessionManager: session,
            settleTimeout: 0.5,
            maxAttempts: maxAttempts,
            sleeper: { duration in try sleeps.record(duration) }
        )
    }

    private func makeRequest(
        sampleRate: Double,
        channels: Int = 2,
        performanceMode: PerformanceMode = .balanced,
        fixedSampleRate: Double? = nil
    ) -> OutputRequest {
        OutputRequest(
            sampleRate: sampleRate,
            channelCount: channels,
            bitDepth: 24,
            performanceMode: performanceMode,
            fixedSampleRate: fixedSampleRate
        )
    }
}

@MainActor
private final class SleepRecorder {
    private(set) var durations: [TimeInterval] = []
    var error: (any Error)?

    func record(_ duration: TimeInterval) throws {
        durations.append(duration)
        if let error {
            throw error
        }
    }
}

private extension AudioSessionOutputSnapshot {
    static func active(
        rate: Double,
        channels: Int = 2,
        port: String = AVAudioSession.Port.usbAudio.rawValue,
        otherAudioPlaying: Bool = false
    ) -> AudioSessionOutputSnapshot {
        AudioSessionOutputSnapshot(
            isActive: true,
            sampleRate: rate,
            channels: channels,
            ioBufferDuration: 0.0116,
            outputLatency: 0.01,
            otherAudioPlaying: otherAudioPlaying,
            secondaryAudioShouldBeSilenced: false,
            routePortType: port
        )
    }

    static let inactive = AudioSessionOutputSnapshot(
        isActive: false,
        sampleRate: 0,
        channels: 0,
        ioBufferDuration: 0,
        outputLatency: 0,
        otherAudioPlaying: false,
        secondaryAudioShouldBeSilenced: false,
        routePortType: nil
    )
}

/// Scripted session: each `outputSnapshot()` consumes the next scripted
/// snapshot and the last one repeats.
@MainActor
private final class NegotiatorSessionStub: AudioSessionService {
    private var snapshots: [AudioSessionOutputSnapshot]
    private(set) var preferredSampleRates: [Double] = []
    private(set) var preferredIOBufferDurations: [TimeInterval] = []
    private(set) var preferredOutputChannels: [Int] = []
    private(set) var eventLog: [String] = []
    var ioBufferDuration: TimeInterval = 0.0116

    init(snapshots: [AudioSessionOutputSnapshot]) {
        self.snapshots = snapshots
    }

    func configureAudioSession() async throws {}
    func activateAudioSession() async throws {}

    func setPreferredSampleRate(_ sampleRate: Double) async {
        preferredSampleRates.append(sampleRate)
        eventLog.append("setPreferredSampleRate")
    }

    func setPreferredIOBufferDuration(_ duration: TimeInterval) async {
        preferredIOBufferDurations.append(duration)
        eventLog.append("setPreferredIOBufferDuration")
    }

    func setPreferredOutputChannels(_ count: Int) async {
        preferredOutputChannels.append(count)
        eventLog.append("setPreferredOutputChannels")
    }

    var currentIOBufferDuration: TimeInterval {
        get async {
            eventLog.append("currentIOBufferDuration")
            return ioBufferDuration
        }
    }

    func outputSnapshot() async -> AudioSessionOutputSnapshot {
        eventLog.append("outputSnapshot")
        if snapshots.count > 1 {
            return snapshots.removeFirst()
        }
        return snapshots.first ?? .inactive
    }

    func deactivateAudioSession() async throws {}
    var isSessionActive: Bool { get async { snapshots.first?.isActive ?? false } }
    var currentRoute: String { get async { "Stub Route" } }
    var isBackgroundAudioEnabled: Bool { get async { true } }
    func handleInterruption(_: AudioInterruptionType) async {}
    func handleRouteChange(_: AudioRouteChange) async {}
    func updateNowPlayingInfo(_: [String: Any]) async {}
    func clearNowPlayingInfo() async {}
    func enableRemoteCommands() async {}
    func disableRemoteCommands() async {}
    func getAvailableOutputs() async -> [AudioDevice] { [] }
    func setPreferredOutput(_: AudioDevice) async throws {}
}
