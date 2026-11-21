@testable import Fonic_HiFi
import Foundation
import XCTest

/// `TransitionPlanner.transitionWeights` against the equal-power curve the
/// native crossfade and overlap ramp rendered before they used it, and the
/// amplitude-safe contract.
@MainActor
final class TransitionWeightsTests: XCTestCase {
    private typealias Weights = (source: Float, target: Float)

    /// Ramp windows the native engine sees: shorter than one step, the 50 ms
    /// step boundary, every crossfade slider value and the smart-overlap bounds.
    private static let rampDurations: [TimeInterval] = [
        0.0005, 0.001, 0.02, TransitionPlanner.minimumOverlap, 0.051, 0.37, 2.5, TransitionPlanner.maximumOverlap,
    ] + (1 ... 12).map { TimeInterval($0) }

    private static let grid: [Double] = (0 ... 1_000).map { Double($0) / 1_000 }
    private static let belowRange: [Double] = [-0.0, -.ulpOfOne, -0.5, -.infinity]
    /// NaN counts as complete, as the engines' existing clamp yields.
    private static let aboveRangeOrNaN: [Double] = [1 + .ulpOfOne, 1.5, .infinity, .nan]

    func testEqualPowerReproducesTheNativeRampsAtEveryStep() {
        for duration in Self.rampDurations {
            let steps = Self.nativeRampSteps(duration: duration)
            for step in 1 ... steps {
                let progress = min(1, Double(step) / Double(steps))
                let weights = TransitionPlanner.transitionWeights(progress: progress, amplitudeSafe: false)
                // `performCrossfade` computed its weights inline with this expression.
                assertBitIdentical(
                    weights,
                    (Float(cos(progress * .pi / 2)), Float(sin(progress * .pi / 2))),
                    "crossfade \(duration)s, step \(step) of \(steps)"
                )
                // `performOverlapRamp` called the adapter's clamped copy.
                assertBitIdentical(
                    weights,
                    Self.formerOverlapWeights(progress: progress),
                    "overlap \(duration)s, step \(step) of \(steps)"
                )
            }
        }
    }

    func testEqualPowerMatchesTheExistingClampForAnyInput() {
        for progress in Self.grid + Self.belowRange + Self.aboveRangeOrNaN {
            assertBitIdentical(
                TransitionPlanner.transitionWeights(progress: progress, amplitudeSafe: false),
                Self.formerOverlapWeights(progress: progress),
                "progress \(progress)"
            )
        }
    }

    func testAmplitudeSafeWeightsSumToOneAtEveryStep() {
        var progresses = Self.grid
        for duration in Self.rampDurations {
            let steps = Self.nativeRampSteps(duration: duration)
            progresses += (1 ... steps).map { min(1, Double($0) / Double(steps)) }
        }
        for progress in progresses {
            let weights = TransitionPlanner.transitionWeights(progress: progress, amplitudeSafe: true)
            XCTAssertGreaterThanOrEqual(weights.source, 0, "progress \(progress)")
            XCTAssertGreaterThanOrEqual(weights.target, 0, "progress \(progress)")
            XCTAssertEqual(
                Double(weights.source) + Double(weights.target),
                1,
                accuracy: Double(Float.ulpOfOne),
                "progress \(progress)"
            )
        }
    }

    func testAmplitudeSafeEndpointsAreExact() {
        let start = TransitionPlanner.transitionWeights(progress: 0, amplitudeSafe: true)
        XCTAssertEqual(start.source, 1)
        XCTAssertEqual(start.target, 0)
        let end = TransitionPlanner.transitionWeights(progress: 1, amplitudeSafe: true)
        XCTAssertEqual(end.source, 0, "cos(π/2) is not zero in floating point; the end is pinned")
        XCTAssertEqual(end.target, 1)
    }

    func testAmplitudeSafeWeightsAreMonotone() {
        let weights = Self.grid.map { TransitionPlanner.transitionWeights(progress: $0, amplitudeSafe: true) }
        for (index, (previous, next)) in zip(weights, weights.dropFirst()).enumerated() {
            XCTAssertLessThan(next.source, previous.source, "grid step \(index + 1)")
            XCTAssertGreaterThan(next.target, previous.target, "grid step \(index + 1)")
        }
    }

    func testAmplitudeSafePowerDipsByOneOverOnePlusSinTwoTheta() {
        for progress in Self.grid {
            let weights = TransitionPlanner.transitionWeights(progress: progress, amplitudeSafe: true)
            let theta = progress * .pi / 2
            XCTAssertEqual(Self.power(weights), 1 / (1 + sin(2 * theta)), accuracy: 1e-6, "progress \(progress)")
        }

        let mid = TransitionPlanner.transitionWeights(progress: 0.5, amplitudeSafe: true)
        XCTAssertEqual(mid.source, 0.5, accuracy: Float.ulpOfOne)
        XCTAssertEqual(mid.target, 0.5, accuracy: Float.ulpOfOne)
        XCTAssertEqual(10 * log10(Self.power(mid)), -3.0103, accuracy: 0.0001)

        // Equal-power keeps unit power, which is why its amplitudes overshoot.
        let equalPowerMid = TransitionPlanner.transitionWeights(progress: 0.5, amplitudeSafe: false)
        XCTAssertEqual(Self.power(equalPowerMid), 1, accuracy: 1e-6)
        XCTAssertEqual(Double(equalPowerMid.source) + Double(equalPowerMid.target), 2.0.squareRoot(), accuracy: 1e-6)
    }

    func testOutOfRangeAndNonFiniteProgressClampsInBothModes() {
        for amplitudeSafe in [false, true] {
            let start = TransitionPlanner.transitionWeights(progress: 0, amplitudeSafe: amplitudeSafe)
            let end = TransitionPlanner.transitionWeights(progress: 1, amplitudeSafe: amplitudeSafe)
            for progress in Self.belowRange {
                let weights = TransitionPlanner.transitionWeights(progress: progress, amplitudeSafe: amplitudeSafe)
                XCTAssertEqual(weights.source, start.source, "amplitudeSafe \(amplitudeSafe), progress \(progress)")
                XCTAssertEqual(weights.target, start.target, "amplitudeSafe \(amplitudeSafe), progress \(progress)")
            }
            for progress in Self.aboveRangeOrNaN {
                let weights = TransitionPlanner.transitionWeights(progress: progress, amplitudeSafe: amplitudeSafe)
                XCTAssertEqual(weights.source, end.source, "amplitudeSafe \(amplitudeSafe), progress \(progress)")
                XCTAssertEqual(weights.target, end.target, "amplitudeSafe \(amplitudeSafe), progress \(progress)")
            }
        }
    }

    /// The adapter's former `overlapWeights(progress:)`, kept verbatim as the
    /// reference for what the native ramps rendered with headroom off.
    private static func formerOverlapWeights(progress: Double) -> Weights {
        let clamped = max(0, min(1, progress))
        return (Float(cos(clamped * .pi / 2)), Float(sin(clamped * .pi / 2)))
    }

    /// Step count of `AVAudioEngineAdapter.performCrossfade` and
    /// `performOverlapRamp`: 50 ms steps, and one step for shorter windows.
    private static func nativeRampSteps(duration: TimeInterval) -> Int {
        let stepDuration = min(0.05, max(duration, 0.001))
        return max(1, Int(ceil(duration / stepDuration)))
    }

    private static func power(_ weights: Weights) -> Double {
        let source = Double(weights.source)
        let target = Double(weights.target)
        return source * source + target * target
    }

    private func assertBitIdentical(
        _ actual: Weights,
        _ expected: Weights,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.source.bitPattern, expected.source.bitPattern, "source, \(message)", file: file, line: line)
        XCTAssertEqual(actual.target.bitPattern, expected.target.bitPattern, "target, \(message)", file: file, line: line)
    }
}
