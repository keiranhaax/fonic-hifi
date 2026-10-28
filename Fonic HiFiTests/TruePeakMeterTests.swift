@testable import Fonic_HiFi
import XCTest

/// Below 0.4535 of the source rate the interpolator stays within 0.005 dB of
/// an ideal one, so tones whose peaks land on an oversampled point are held
/// to 0.01 dB.
final class TruePeakMeterTests: XCTestCase {
    func testQuarterRateSineReadsItsTruePeakRatherThanItsSamplePeak() throws {
        for sampleRate in [44_100.0, 48_000, 88_200, 96_000] {
            let samples = Self.faded(seconds: 1, sampleRate: sampleRate, TruePeakTestSignals.quarterRateSine)
            let samplePeak = try XCTUnwrap(samples.map(\.magnitude).max())
            XCTAssertEqual(TruePeakTestSignals.decibels(samplePeak), -3.01, accuracy: 0.01)
            let truePeak = try XCTUnwrap(Self.measure([samples], sampleRate: sampleRate))
            XCTAssertEqual(truePeak, 0, accuracy: 0.01, "\(sampleRate) Hz")
        }
    }

    func testRatesFrom176k4UpReadTheSamplePeakWithoutOversampling() throws {
        for sampleRate in [176_400.0, 192_000] {
            XCTAssertEqual(TruePeakMeter.oversamplingFactor(forSampleRate: sampleRate), 1)
            let samples = Self.faded(seconds: 1, sampleRate: sampleRate, TruePeakTestSignals.quarterRateSine)
            let truePeak = try XCTUnwrap(Self.measure([samples], sampleRate: sampleRate))
            XCTAssertEqual(truePeak, -3.01, accuracy: 0.01, "\(sampleRate) Hz")
        }
    }

    func testOversamplingLiftsEachSourceRateTo176k4() {
        let expected: [(rate: Double, factor: Int)] = [
            (44_100, 4), (48_000, 4), (88_200, 2), (96_000, 2),
            (176_400, 1), (192_000, 1), (352_800, 1), (32_000, 6), (22_050, 8),
        ]
        for (rate, factor) in expected {
            XCTAssertEqual(TruePeakMeter.oversamplingFactor(forSampleRate: rate), factor, "\(rate) Hz")
            XCTAssertGreaterThanOrEqual(Double(factor) * rate, TruePeakMeter.minimumOversampledRate)
        }
        XCTAssertEqual(
            TruePeakMeter.oversamplingFactor(forSampleRate: 8_000),
            TruePeakMeter.maximumOversamplingFactor,
            "very low rates stop at the cap"
        )
    }

    func testHalfAmplitudeToneReadsMinus6dBTP() throws {
        let samples = Self.faded(seconds: 1, sampleRate: 44_100) { frame in
            0.5 * TruePeakTestSignals.tone(frame: frame, sampleRate: 44_100)
        }
        let truePeak = try XCTUnwrap(Self.measure([samples], sampleRate: 44_100))
        XCTAssertEqual(truePeak, -6.02, accuracy: 0.01)
    }

    func testLouderChannelSetsTheReading() throws {
        let quiet = Self.faded(seconds: 1, sampleRate: 44_100) { 0.25 * TruePeakTestSignals.quarterRateSine(frame: $0) }
        let loud = Self.faded(seconds: 1, sampleRate: 44_100) { 0.5 * TruePeakTestSignals.quarterRateSine(frame: $0) }

        let quietFirst = try XCTUnwrap(Self.measure([quiet, loud], sampleRate: 44_100))
        let loudFirst = try XCTUnwrap(Self.measure([loud, quiet], sampleRate: 44_100))
        XCTAssertEqual(quietFirst, -6.02, accuracy: 0.01)
        XCTAssertEqual(loudFirst, -6.02, accuracy: 0.01)
    }

    func testFilterStateCarriesAcrossChunksOfAnySize() throws {
        // Dense content, so inter-sample peaks straddle chunk boundaries.
        let samples = (0 ..< 20_000).map { frame in
            0.45 * TruePeakTestSignals.quarterRateSine(frame: frame) +
                0.45 * TruePeakTestSignals.tone(frame: frame, sampleRate: 44_100, frequency: 15_013)
        }
        let whole = try XCTUnwrap(
            Self.measure([samples], sampleRate: 44_100, chunk: samples.count, capacity: samples.count)
        )
        for (chunk, capacity) in [(1, 16_384), (7, 64), (1_000, 64), (4_097, 16_384)] {
            let chunked = try XCTUnwrap(Self.measure([samples], sampleRate: 44_100, chunk: chunk, capacity: capacity))
            XCTAssertEqual(chunked, whole, accuracy: 1e-4, "chunks of \(chunk), capacity \(capacity)")
        }
    }

    func testDigitalSilenceHasNoTruePeak() throws {
        XCTAssertNil(try Self.measure([[Float](repeating: 0, count: 4_096)], sampleRate: 44_100))
        let unfed = try XCTUnwrap(TruePeakMeter(sampleRate: 44_100, channelCount: 2))
        XCTAssertNil(unfed.finish(), "nothing fed is silence too")
    }

    func testNonFiniteSamplesHaveNoTruePeak() throws {
        var samples = [Float](repeating: 0.5, count: 1_000)
        samples[500] = .infinity
        XCTAssertNil(try Self.measure([samples], sampleRate: 44_100))
    }

    // MARK: - Helpers

    private static func faded(seconds: Double, sampleRate: Double, _ signal: (Int) -> Float) -> [Float] {
        let frameCount = Int(seconds * sampleRate)
        return (0 ..< frameCount).map { frame in
            signal(frame) * TruePeakTestSignals.edgeFade(frame: frame, frameCount: frameCount, sampleRate: sampleRate)
        }
    }

    /// Feeds each channel in `chunk`-frame calls and returns the reading.
    private static func measure(
        _ channels: [[Float]],
        sampleRate: Double,
        chunk: Int = 16_384,
        capacity: Int = 16_384
    ) throws -> Float? {
        let meter = try XCTUnwrap(
            TruePeakMeter(sampleRate: sampleRate, channelCount: channels.count, maximumFrameCount: capacity)
        )
        for (channel, samples) in channels.enumerated() {
            samples.withUnsafeBufferPointer { buffer in
                var offset = 0
                while offset < buffer.count {
                    let count = min(chunk, buffer.count - offset)
                    meter.process(UnsafeBufferPointer(rebasing: buffer[offset ..< offset + count]), channel: channel)
                    offset += count
                }
            }
        }
        return meter.finish()
    }
}
