@testable import Fonic_HiFi
import XCTest

final class LoudnessMeterTests: XCTestCase {
    /// The analysis rate, where a 100 ms hop is 1,102.5 frames.
    private let analysisRate = LoudnessAnalysisService.analysisSampleRate

    func testHopsStayOnTheHundredMillisecondGridAtTheAnalysisRate() throws {
        // 300 s of silence, then a steady tone to the last sample at 600 s.
        let meter = try XCTUnwrap(LoudnessMeter(sampleRate: analysisRate, channelCount: 2))
        let onset = frames(seconds: 300)
        feed(meter, frameCount: frames(seconds: 600)) { $0 >= onset ? 0.1 : 0 }
        let measurement = meter.finish()

        // 600 s is exactly 6,000 hops of 100 ms, so 5,997 complete blocks.
        XCTAssertEqual(measurement.momentaryLUFS.count, 5_997)
        let loudest = try XCTUnwrap(measurement.momentaryLUFS.max())
        let firstFullBlock = try XCTUnwrap(measurement.momentaryLUFS.firstIndex { $0 >= loudest - 0.5 })
        XCTAssertEqual(firstFullBlock, 3_000, "the first block wholly inside the tone starts at 300 s")

        let endRamp = LoudnessRamps.endRamp(
            momentary: measurement.momentaryLUFS,
            duration: Float(measurement.duration)
        )
        let loudestEndPoint = try XCTUnwrap(endRamp.last)
        XCTAssertEqual(loudestEndPoint.seconds, 0, accuracy: 0.001, "a track loud to its last sample reaches every level at 0")
    }

    func testTrailingPartialHopEndsTheCurveButStaysOutOfTheGatedLoudness() throws {
        // 10 s is exactly 100 hops; the loud 50 ms after it is half a hop.
        let steadyFrames = frames(seconds: 10)
        let tailFrames = frames(seconds: 0.05)
        let steady = try XCTUnwrap(LoudnessMeter(sampleRate: analysisRate, channelCount: 2))
        feed(steady, frameCount: steadyFrames) { _ in 0.1 }
        let steadyMeasurement = steady.finish()
        let withTail = try XCTUnwrap(LoudnessMeter(sampleRate: analysisRate, channelCount: 2))
        feed(withTail, frameCount: steadyFrames + tailFrames) { $0 < steadyFrames ? 0.1 : 0.9 }
        let measurement = withTail.finish()

        XCTAssertEqual(steadyMeasurement.momentaryLUFS.count, 97)
        XCTAssertEqual(measurement.momentaryLUFS.count, 98, "the partial hop closes the curve with one more block")
        let tailBlock = try XCTUnwrap(measurement.momentaryLUFS.last)
        XCTAssertGreaterThan(tailBlock, measurement.momentaryLUFS[96] + 3, "the last block includes the loud tail")
        XCTAssertEqual(
            measurement.integratedLUFS,
            steadyMeasurement.integratedLUFS,
            accuracy: 0.001,
            "only complete blocks are gated"
        )

        let endRamp = LoudnessRamps.endRamp(
            momentary: measurement.momentaryLUFS,
            duration: Float(measurement.duration)
        )
        let loudestEndPoint = try XCTUnwrap(endRamp.last)
        XCTAssertEqual(loudestEndPoint.seconds, 0, accuracy: 0.001, "the tail is counted up to the final sample")
    }

    private func frames(seconds: Double) -> Int {
        Int((seconds * analysisRate).rounded())
    }

    /// Feeds a stereo 1 kHz sine whose amplitude `amplitude(frame)` gives,
    /// in chunks of the size the analysis service reads.
    private func feed(_ meter: LoudnessMeter, frameCount: Int, amplitude: (Int) -> Float) {
        let chunkSize = 16_384
        var start = 0
        while start < frameCount {
            let count = min(chunkSize, frameCount - start)
            let samples = (start ..< start + count).map { frame in
                amplitude(frame) * Float(sin(2 * Double.pi * 1_000 * Double(frame) / analysisRate))
            }
            meter.process(channels: [samples, samples])
            start += count
        }
    }
}
