@testable import Fonic_HiFi
import Foundation
import XCTest

private struct ArmedOverlapCase: CustomStringConvertible {
    var requested: TimeInterval
    var sourceRemaining: TimeInterval
    var incomingDuration: TimeInterval

    var description: String {
        "requested \(requested)s, source remaining \(sourceRemaining)s, incoming \(incomingDuration)s"
    }
}

private struct ArmedOverlapEngineCase: CustomStringConvertible {
    var requested: TimeInterval
    var sourceDuration: TimeInterval
    var incomingDuration: TimeInterval

    var description: String {
        "requested \(requested)s, source \(sourceDuration)s, incoming \(incomingDuration)s"
    }
}

/// Property tests for the length of an armed overlap (P-PLY-08): the native engine arms
/// min(requested, outgoing remaining, half the incoming length), never below zero.
@MainActor
final class PlaybackArmedOverlapPropertyTests: XCTestCase {
    /// A request, a remaining time and a length from the places where each cap binds, including
    /// negative and zero values, and from the continuous range between them.
    private static func armedOverlapCase(using generator: inout QueueSeededRandomNumberGenerator) -> ArmedOverlapCase {
        func value(_ edges: [Double], upTo limit: Double, using generator: inout QueueSeededRandomNumberGenerator) -> Double {
            Int.random(in: 0 ..< 10, using: &generator) < 3
                ? edges.pick(using: &generator)
                : Double.random(in: 0 ... limit, using: &generator)
        }
        return ArmedOverlapCase(
            requested: value([-5, -0.0001, 0, 0.05, 6, 30], upTo: 20, using: &generator),
            sourceRemaining: value([-3, 0, 0.5, 4, 30], upTo: 30, using: &generator),
            incomingDuration: value([-1, 0, 0.1, 5, 200], upTo: 40, using: &generator)
        )
    }

    /// P-PLY-08: the armed overlap is the smallest of the request, the outgoing track's remaining
    /// time and half the incoming track, and is never negative, whichever of them is negative,
    /// zero or the cap that binds.
    func testTheArmedOverlapIsTheSmallestOfTheThreeLimitsAndNeverNegative() async {
        let rates = PropertyHitRates(
            ["boundByRequest", "boundByRemaining", "boundByHalfTheIncomingTrack", "clampedToZero"],
            minimumShare: 0.1
        )
        await forAll(cases: 300, { generator in Self.armedOverlapCase(using: &generator) }, { input in
            let armed = AVAudioEngineAdapter.armedOverlap(
                requested: input.requested,
                sourceRemaining: input.sourceRemaining,
                incomingDuration: input.incomingDuration
            )
            let limits = [input.requested, input.sourceRemaining, input.incomingDuration / 2]
            let expected = max(0, limits.min() ?? 0)
            try require(armed == expected, "armed \(armed)s for \(input), expected \(expected)s")
            try require(armed >= 0, "a negative overlap \(armed)s for \(input)")
            try require(
                armed <= max(0, input.requested) && armed <= max(0, input.sourceRemaining) && armed <= max(0, input.incomingDuration) / 2,
                "\(armed)s exceeds a limit for \(input)"
            )
            rates.beginCase()
            rates.hit("boundByRequest", when: expected > 0 && expected == input.requested)
            rates.hit("boundByRemaining", when: expected > 0 && expected == input.sourceRemaining)
            rates.hit("boundByHalfTheIncomingTrack", when: expected > 0 && expected == input.incomingDuration / 2)
            rates.hit("clampedToZero", when: expected == 0)
        })
        rates.assertReached()
    }

    /// P-PLY-08: on the real engine, arming a successor over generated files records the overlap
    /// the rule gives: the request, held to half the incoming track. The outgoing track has more
    /// time left than any request, so only the request and the incoming length can bind here.
    func testTheEngineRecordsTheOverlapItArmedWithinTheIncomingLimit() async {
        let rates = PropertyHitRates(["boundByRequest", "boundByHalfTheIncomingTrack", "boundary"], minimumShare: 0.1)
        await forAll(cases: 10, { generator in
            ArmedOverlapEngineCase(
                requested: [0, 0.05, 0.3, 0.6].pick(using: &generator),
                sourceDuration: [5.0, 6.0].pick(using: &generator),
                incomingDuration: [0.1, 0.2, 0.5, 2.0].pick(using: &generator)
            )
        }, { input in
            let sourceURL = try makePCMTestAudioFile(duration: input.sourceDuration, fileExtension: "wav", testCase: self)
            let targetURL = try makePCMTestAudioFile(duration: input.incomingDuration, fileExtension: "wav", testCase: self)
            let adapter = try AVAudioEngineAdapter()
            try await adapter.load(url: sourceURL)
            try await adapter.play()
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(3))
            var rendered = false
            while !rendered, clock.now < deadline {
                rendered = await adapter.currentTime >= 0.02
                if !rendered { try? await Task.sleep(for: .milliseconds(5)) }
            }
            guard rendered else {
                await adapter.stop()
                throw PropertyViolation(description: "the adapter did not render in time for \(input)")
            }

            await adapter.scheduleTransition(to: targetURL, overlap: input.requested, gainStage: .defaultSettings(requestedDB: 0))
            let armed = await adapter.armedTransitionOverlap
            await adapter.stop()

            let expected = min(input.requested, input.incomingDuration / 2)
            guard let armed else {
                throw PropertyViolation(description: "the engine declined the arm for \(input)")
            }
            try require(abs(armed - expected) < 0.001, "armed \(armed)s for \(input), expected \(expected)s")
            rates.beginCase()
            rates.hit("boundByRequest", when: input.requested > 0 && expected == input.requested)
            rates.hit("boundByHalfTheIncomingTrack", when: expected < input.requested)
            rates.hit("boundary", when: input.requested == 0)
        })
        rates.assertReached()
    }
}
