@testable import Fonic_HiFi
import AVFoundation
import XCTest

/// Reference cases follow EBU Tech 3341: stereo 1 kHz tones whose dBFS level
/// (RMS, full-scale sine reference) must read the same number in LUFS.
final class LoudnessAnalysisServiceTests: XCTestCase {
    func testStereoToneAtMinus23dBFSReadsMinus23LUFS() async throws {
        let url = try makeToneFile(duration: 10, amplitude: { _ in Self.amplitude(dBFS: -23) })
        let profile = try await analyze(url)

        XCTAssertEqual(profile.integratedLoudnessLUFS, -23, accuracy: 0.1)
        // A hard start reaches every level in the first block, so the ramp
        // collapses to one point at the highest level the tone reaches.
        XCTAssertEqual(profile.startRamp, [LoudnessRampPoint(seconds: 0, loudnessLUFS: -24)])
        XCTAssertEqual(profile.endRamp.last?.loudnessLUFS, -24)
        XCTAssertEqual(profile.endRamp.last?.seconds ?? 1, 0, accuracy: 0.11, "loud to the last sample")
    }

    func testQuietLeadInAndOutAreRemovedByTheRelativeGate() async throws {
        // Tech 3341 sequence 3: 10 s at -36, 60 s at -23, 10 s at -36 dBFS.
        let url = try makeToneFile(duration: 80, amplitude: { time in
            Self.amplitude(dBFS: time < 10 || time >= 70 ? -36 : -23)
        })
        let profile = try await analyze(url)
        XCTAssertEqual(profile.integratedLoudnessLUFS, -23, accuracy: 0.1)
    }

    func testBlocksAreWeightedByPowerWhenNothingIsGated() async throws {
        // Tech 3341 sequence 5: 20 s at -26, 20.1 s at -20, 20 s at -26 dBFS.
        let url = try makeToneFile(duration: 60.1, amplitude: { time in
            Self.amplitude(dBFS: time >= 20 && time < 40.1 ? -20 : -26)
        })
        let profile = try await analyze(url)
        XCTAssertEqual(profile.integratedLoudnessLUFS, -23, accuracy: 0.1)
    }

    func testFadeOutProducesAnEndRampInsideTheFade() async throws {
        // 10 s at -20 dBFS whose last 3 s fade linearly to silence.
        let url = try makeToneFile(duration: 10, amplitude: { time in
            let remaining = 10 - time
            let envelope = remaining < 3 ? Float(remaining / 3) : 1
            return Self.amplitude(dBFS: -20) * envelope
        })
        let profile = try await analyze(url)

        // Blocks inside the fade that stay within 10 LU of the plateau pass
        // the relative gate and pull the integrated value a little below it.
        XCTAssertEqual(profile.integratedLoudnessLUFS, -20.5, accuracy: 0.6)
        let quiet = try XCTUnwrap(LoudnessRamps.time(onRamp: profile.endRamp, reaching: -55))
        XCTAssertLessThan(quiet, 0.6, "-40 LU below the reference is reached just before the end")
        let loud = try XCTUnwrap(profile.endRamp.last)
        XCTAssertEqual(loud.loudnessLUFS, -21)
        XCTAssertEqual(loud.seconds, 2.6, accuracy: 0.5, "the -21 LUFS crossing sits where the ramp is at -1 dB")
        XCTAssertTrue(profile.endRamp.allSatisfy { $0.seconds <= 3.5 })
        XCTAssertTrue(zip(profile.endRamp, profile.endRamp.dropFirst()).allSatisfy { $0.seconds <= $1.seconds })
    }

    func testCancellationBeforeAnalysisThrowsAndLeavesNothing() async throws {
        let url = try makeToneFile(duration: 2, amplitude: { _ in Self.amplitude(dBFS: -23) })
        let service = LoudnessAnalysisService()
        let task = Task {
            try await service.analyze(url: url, trackID: UUID(), fileSize: 1, dateModified: Date())
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // expected
        }
    }

    func testKWeightingMatchesTheReferenceTableAt48kHz() {
        let coefficients = LoudnessMeter.kWeightingCoefficients(sampleRate: 48_000)
        let expected = [
            1.535_124_859_586_97, -2.691_696_189_406_38, 1.198_392_810_852_85,
            -1.690_659_293_182_41, 0.732_480_774_215_85,
            1.0, -2.0, 1.0,
            -1.990_047_705_119_19, 0.990_072_250_880_71,
        ]
        XCTAssertEqual(coefficients.count, expected.count)
        for (actual, reference) in zip(coefficients, expected) {
            XCTAssertEqual(actual, reference, accuracy: 1e-6)
        }
    }

    // MARK: - Helpers

    private func analyze(_ url: URL) async throws -> TrackLoudnessProfile {
        try await LoudnessAnalysisService().analyze(url: url, trackID: UUID(), fileSize: 1, dateModified: Date())
    }

    private static func amplitude(dBFS: Float) -> Float {
        pow(10, dBFS / 20)
    }

    /// Writes a stereo 1 kHz tone with a per-sample amplitude envelope.
    private func makeToneFile(
        duration: TimeInterval,
        sampleRate: Double = 44_100,
        amplitude: (TimeInterval) -> Float
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Loudness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let frameCount = AVAudioFrameCount(duration * sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channels = try XCTUnwrap(buffer.floatChannelData)
        let phaseStep = 2 * Float.pi * 1_000 / Float(sampleRate)
        for frame in 0 ..< Int(frameCount) {
            let sample = sinf(phaseStep * Float(frame)) * amplitude(Double(frame) / sampleRate)
            channels[0][frame] = sample
            channels[1][frame] = sample
        }
        let url = directory.appendingPathComponent("tone.caf")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}
