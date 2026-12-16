import Combine
import Foundation
@testable import Fonic_HiFi
import Synchronization
import XCTest

/// Property tests for the playback clusters: seeking at the engine adapters (P-PLY-06), the
/// progress continuity allowance (P-PLY-16) and the state manager's emission rule (PRIV-STATE-1).
@MainActor
final class PlaybackPropertyTests: XCTestCase {
    // MARK: - P-PLY-06 seek positions

    private enum AdapterKind: CaseIterable {
        case native
        case audioKit
    }

    private enum SeekOutcome: Equatable {
        case rejected
        case finishedTheTrack
        case landedInside
    }

    private struct SeekInput {
        var longFile: Bool
        var position: Double
    }

    private static let shortDuration: TimeInterval = 0.5
    private static let longDuration: TimeInterval = 1

    private static func seekInput(using generator: inout QueueSeededRandomNumberGenerator) -> SeekInput {
        let longFile = Bool.random(using: &generator)
        let duration = longFile ? longDuration : shortDuration
        // One case in five is NaN, one a negative position, one at or past the end.
        let choices: [Double] = switch Int.random(in: 0 ..< 5, using: &generator) {
        case 0: [.nan]
        case 1: [-.infinity, -1, -0.001]
        case 2: [.infinity, duration, duration + 0.001, duration + 5, 1e30, .greatestFiniteMagnitude]
        default: [
            0, 0.000_001, 0.25 * duration, 0.5 * duration, duration - 0.25,
            Double.random(in: 0 ... (duration - 0.02), using: &generator),
        ]
        }
        return SeekInput(longFile: longFile, position: choices.pick(using: &generator))
    }

    private func makeAdapter(_ kind: AdapterKind) throws -> any AudioEngineService {
        switch kind {
        case .native:
            return try AVAudioEngineAdapter()
        case .audioKit:
            let adapter = AudioKitEngineAdapter()
            guard adapter.isInitialized else {
                throw AudioError.engineInitializationFailed(reason: "AudioKit unavailable in the standard test environment")
            }
            return adapter
        }
    }

    private final class CompletionCount: Sendable {
        private let storage = Mutex(0)

        var value: Int { storage.withLock { $0 } }

        func increment() {
            storage.withLock { $0 += 1 }
        }
    }

    /// P-PLY-06: a seek to any Double is either rejected as an invalid position or lands in
    /// [0, duration]. NaN is rejected, +infinity and every position at or past the end finish
    /// the track exactly once, a position inside the file lands there, and a negative position is
    /// rejected or clamped to the start. Both adapters give the same outcome for every NaN and
    /// non-negative position, and a rejected seek leaves playback running and untouched.
    func testASeekToAnyDoubleIsRejectedOrClampedIntoTheTrackOnBothAdapters() async throws {
        let shortFile = try makePCMTestAudioFile(duration: Self.shortDuration, testCase: self)
        let longFile = try makePCMTestAudioFile(duration: Self.longDuration, testCase: self)
        let rates = PropertyHitRates(
            ["rejectedPosition", "pastTheEnd", "insideTheFile", "negativePosition"],
            minimumShare: 0.15
        )
        await forAll(cases: 40, { generator in Self.seekInput(using: &generator) }, { input in
            let duration = input.longFile ? Self.longDuration : Self.shortDuration
            rates.beginCase()
            rates.hit("rejectedPosition", when: input.position.isNaN)
            rates.hit("pastTheEnd", when: input.position >= duration)
            rates.hit("insideTheFile", when: input.position >= 0 && input.position < duration)
            rates.hit("negativePosition", when: input.position < 0)

            var outcomes: [AdapterKind: SeekOutcome] = [:]
            for kind in AdapterKind.allCases {
                let adapter = try self.makeAdapter(kind)
                let completions = CompletionCount()
                adapter.setCompletionHandler { completions.increment() }
                try await adapter.load(url: input.longFile ? longFile : shortFile)
                try await adapter.play()
                let outcome: SeekOutcome
                do {
                    try await adapter.seek(to: input.position)
                    let playing = await adapter.isPlaying
                    outcome = completions.value == 1 && !playing ? .finishedTheTrack : .landedInside
                } catch let error as AudioError {
                    guard case .invalidSeekPosition = error else {
                        throw PropertyViolation(description: "\(kind) rejected \(input.position) with \(error), not an invalid position")
                    }
                    outcome = .rejected
                    let stillPlaying = await adapter.isPlaying
                    try require(stillPlaying && completions.value == 0, "\(kind) rejected \(input.position) but changed playback")
                }
                outcomes[kind] = outcome
                let time = await adapter.currentTime
                let total = await adapter.duration
                try require(time.isFinite && time >= 0 && time <= total + 0.01, "\(kind) reports \(time) s in a \(total) s file after \(input.position)")
                switch outcome {
                case .rejected:
                    try require(input.position.isNaN || input.position < 0, "\(kind) rejected the valid position \(input.position)")
                case .finishedTheTrack:
                    try require(input.position >= duration, "\(kind) finished the track for \(input.position) of \(duration) s")
                    try require(abs(time - total) < 0.01, "\(kind) finished at \(time) s, not the end \(total) s")
                case .landedInside:
                    try require(!input.position.isNaN && input.position < duration, "\(kind) landed inside the file for \(input.position)")
                    let expected = max(0, input.position)
                    try require(time >= expected - 0.02, "\(kind) landed at \(time) s for a seek to \(input.position)")
                }
                await adapter.stop()
            }
            if input.position.isNaN || input.position >= 0 {
                try require(outcomes[.native] == outcomes[.audioKit], "the adapters disagree on \(input.position): \(outcomes)")
            }
            if input.position.isNaN {
                try require(outcomes[.native] == .rejected, "NaN was not rejected")
            } else if input.position >= duration {
                try require(outcomes[.native] == .finishedTheTrack, "a seek past the end did not finish the track")
            } else if input.position >= 0 {
                try require(outcomes[.native] == .landedInside, "a position inside the file did not land")
            }
        })
        rates.assertReached()
    }

    // MARK: - P-PLY-16 continuity

    private static let allowanceRates: [Double] = [0.5, 1, 1.5, 2, 0, -1, .nan, .infinity]
    private static let allowancePolls: [Double] = [0.1, 0.25, 0.5, 1, 2, 0, -1, .nan]

    /// P-PLY-16: a progress tick is continuous when its forward step stays under twice the
    /// playback rate times the poll interval, never under the 2 s default, and any other step
    /// is a seek. A rate or interval that is not a positive number reads as 1x and the
    /// foreground poll. A step to another duration or another state is never continuous.
    func testProgressTicksAreContinuousWithinTheRateAndPollAllowance() async {
        let rates = PropertyHitRates(
            ["justBelowTheAllowance", "atOrAboveTheAllowance", "backwardStep", "invalidRateOrPoll"],
            minimumShare: 0.15
        )
        await forAll({ generator in
            (
                Self.allowanceRates.pick(using: &generator),
                Self.allowancePolls.pick(using: &generator),
                Int.random(in: 0 ..< 8, using: &generator),
                Double.random(in: 0 ... 1, using: &generator)
            )
        }, { rate, poll, stepKind, fraction in
            let threshold = PlaybackController.progressContinuityThreshold(playbackRate: rate, pollInterval: poll)
            let usableRate = rate.isFinite && rate > 0 ? rate : 1
            let usablePoll = poll.isFinite && poll > 0 ? poll : 0.1
            try require(threshold == max(2, 2 * usableRate * usablePoll), "threshold \(threshold) for rate \(rate) and poll \(poll)")

            let step: Double = switch stepKind {
            case 0: threshold.nextDown
            case 1: threshold
            case 2: threshold.nextUp
            case 3: -0.001
            case 4: 0
            case 5: threshold * fraction
            case 6: threshold * (1 + fraction)
            default: -threshold * fraction
            }
            rates.beginCase()
            rates.hit("justBelowTheAllowance", when: step < threshold && step >= 0 && stepKind != 4)
            rates.hit("atOrAboveTheAllowance", when: step >= threshold)
            rates.hit("backwardStep", when: step < 0)
            rates.hit("invalidRateOrPoll", when: !(rate.isFinite && rate > 0) || !(poll.isFinite && poll > 0))

            let start = 40.0
            let from = PlaybackState.playing(currentTime: start, duration: 300)
            let tick = PlaybackStateChange(
                from: from,
                to: .playing(currentTime: start + step, duration: 300),
                timestamp: Date(),
                continuityThreshold: threshold
            )
            try require(
                tick.isContinuousProgressUpdate == (step >= 0 && start + step - start < threshold),
                "a step of \(step) s against an allowance of \(threshold) s"
            )
            let longer = PlaybackStateChange(from: from, to: .playing(currentTime: start, duration: 301), timestamp: Date(), continuityThreshold: threshold)
            try require(!longer.isContinuousProgressUpdate, "a duration change counted as continuous")
            let paused = PlaybackStateChange(from: from, to: .paused(currentTime: start, duration: 300), timestamp: Date(), continuityThreshold: threshold)
            try require(!paused.isContinuousProgressUpdate, "a pause counted as continuous")
        })
        rates.assertReached()
    }

    // MARK: - PRIV-STATE-1 emission

    private static func playbackState(kind: Int, time: Double, duration: Double, progress: Double) -> PlaybackState {
        switch kind {
        case 0: .playing(currentTime: time, duration: duration)
        case 1: .paused(currentTime: time, duration: duration)
        case 2: .loading(progress: progress)
        case 3: .buffering(progress: progress, currentTime: time)
        case 4: .idle
        default: .stopped
        }
    }

    /// Whether the held state and the requested one differ by more than the tolerance, judged
    /// from the payloads alone: 0.1 s on a moving time, 0.01 on a progress, any change of duration
    /// or kind.
    private static func differsBeyondTheTolerance(_ held: PlaybackState, _ requested: PlaybackState) -> Bool {
        switch (held, requested) {
        case let (.playing(time1, duration1), .playing(time2, duration2)),
             let (.paused(time1, duration1), .paused(time2, duration2)):
            duration1 != duration2 || abs(time1 - time2) >= 0.1
        case let (.loading(progress1), .loading(progress2)):
            abs(progress1 - progress2) >= 0.01
        case let (.buffering(progress1, time1), .buffering(progress2, time2)):
            abs(progress1 - progress2) >= 0.01 || abs(time1 - time2) >= 0.1
        case (.idle, .idle), (.stopped, .stopped):
            false
        default:
            true
        }
    }

    /// The payload of a state as numbers, for exact comparison: the state compares within a
    /// tolerance and describes itself in whole seconds, so neither can tell two states apart.
    private static func payload(_ state: PlaybackState) -> [Double] {
        switch state {
        case let .playing(time, duration): [0, time, duration]
        case let .paused(time, duration): [1, time, duration]
        case let .loading(progress): [2, progress]
        case let .buffering(progress, time): [3, progress, time]
        case .idle: [4]
        case .stopped: [5]
        default: [9]
        }
    }

    private struct EmissionStep {
        var kind: Int
        var timeStep: Double
        var duration: Double
        var progressStep: Double
    }

    private static func emissionSteps(using generator: inout QueueSeededRandomNumberGenerator) -> [EmissionStep] {
        let timeSteps: [Double] = [0.02, 0.06, 0.09, 0.099, 0.1, 0.101, 0.2, 1, -0.06, -0.1, -0.5, 0.03]
        var kind = Int.random(in: 0 ..< 2, using: &generator)
        return (0 ..< Int.random(in: 6 ... 24, using: &generator)).map { _ in
            switch Int.random(in: 0 ..< 10, using: &generator) {
            case 0: kind = Int.random(in: 0 ..< 6, using: &generator)
            default: break
            }
            return EmissionStep(
                kind: kind,
                timeStep: timeSteps.pick(using: &generator),
                duration: Int.random(in: 0 ..< 12, using: &generator) == 0 ? 301 : 300,
                progressStep: [0.004, 0.009, 0.01, 0.02, -0.005].pick(using: &generator)
            )
        }
    }

    /// PRIV-STATE-1: the state manager publishes a change exactly when the requested state
    /// differs from the held one by more than the tolerance, and then holds the requested state.
    /// Small steps are absorbed against the held state, so a run of them drifts until it crosses
    /// the tolerance and is published; no two consecutive published states are equal, each
    /// published change starts from the previously published state, and a step beyond the
    /// tolerance is never swallowed.
    func testTheStateManagerPublishesExactlyTheChangesBeyondTheTolerance() async {
        let rates = PropertyHitRates(
            ["smallStepHeld", "stepAtTheTolerance", "driftCrossesTheTolerance", "kindChange"],
            minimumShare: 0.2
        )
        await forAll({ generator in Self.emissionSteps(using: &generator) }, { steps in
            let manager = PlaybackStateManager(initialState: .playing(currentTime: 50, duration: 300), enableTransitionValidation: false)
            var changes: [PlaybackStateChange] = []
            let subscription = manager.statePublisher.sink { changes.append($0) }
            defer { subscription.cancel() }
            var held = PlaybackState.playing(currentTime: 50, duration: 300)
            var previousRequest = held
            var time = 50.0
            var progress = 0.5
            var sawSmallHeld = false
            var sawAtTolerance = false
            var sawDrift = false
            var sawKindChange = false
            for step in steps {
                time = max(0, time + step.timeStep)
                progress = min(1, max(0, progress + step.progressStep))
                let requested = Self.playbackState(kind: step.kind, time: time, duration: step.duration, progress: progress)
                let shouldEmit = Self.differsBeyondTheTolerance(held, requested)
                let before = changes.count
                manager.forceUpdateState(requested)
                let emitted = changes.count - before

                try require(emitted == (shouldEmit ? 1 : 0), "\(emitted) changes for \(Self.payload(held)) to \(Self.payload(requested))")
                if shouldEmit {
                    if !Self.differsBeyondTheTolerance(previousRequest, requested) { sawDrift = true }
                    if Self.payload(held).first != Self.payload(requested).first { sawKindChange = true }
                    try require(Self.payload(changes[changes.count - 1].from) == Self.payload(held), "a change did not start from the held state")
                    try require(Self.payload(changes[changes.count - 1].nextState) == Self.payload(requested), "a change did not end at the requested state")
                    held = requested
                } else if case .playing = requested {
                    sawSmallHeld = true
                }
                if case .playing = held, case .playing = requested, abs(step.timeStep) >= 0.099, abs(step.timeStep) <= 0.101 {
                    sawAtTolerance = true
                }
                try require(Self.payload(manager.currentState) == Self.payload(held), "the manager holds \(Self.payload(manager.currentState)), expected \(Self.payload(held))")
                previousRequest = requested
            }
            rates.beginCase()
            rates.hit("smallStepHeld", when: sawSmallHeld)
            rates.hit("stepAtTheTolerance", when: sawAtTolerance)
            rates.hit("driftCrossesTheTolerance", when: sawDrift)
            rates.hit("kindChange", when: sawKindChange)
            for (left, right) in zip(changes, changes.dropFirst()) {
                try require(left.nextState != right.nextState, "two consecutive published states are equal: \(Self.payload(left.nextState))")
                try require(Self.payload(left.nextState) == Self.payload(right.from), "published changes do not chain")
            }
        })
        rates.assertReached()
    }
}
