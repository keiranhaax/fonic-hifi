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

    func testTruePeakIsMeasuredAtTheSourceRate() async throws {
        // The tone sits at a quarter of the source rate, far above what the
        // 11,025 Hz analysis rate keeps. Its samples peak at -3.01 dBFS and
        // the waveform between them at 0 dBTP.
        for sampleRate in [44_100.0, 96_000] {
            let url = try makeFadedFile(duration: 2, sampleRate: sampleRate) { frame in
                let sample = TruePeakTestSignals.quarterRateSine(frame: frame)
                return (sample, sample)
            }
            let profile = try await analyze(url)
            let truePeak = try XCTUnwrap(profile.truePeakDBTP)
            XCTAssertEqual(truePeak, 0, accuracy: 0.01, "\(sampleRate) Hz")
            XCTAssertEqual(profile.analysisVersion, TrackLoudnessProfile.currentAnalysisVersion)
        }
    }

    func testHalfAmplitudeToneReadsMinus6dBTP() async throws {
        let url = try makeFadedFile(duration: 2) { frame in
            let sample = 0.5 * TruePeakTestSignals.tone(frame: frame, sampleRate: 44_100)
            return (sample, sample)
        }
        let profile = try await analyze(url)
        XCTAssertEqual(try XCTUnwrap(profile.truePeakDBTP), -6.02, accuracy: 0.01)
    }

    func testStereoFileReportsTheLouderChannel() async throws {
        // Left: 1 kHz at -12.04 dBTP. Right: samples at -9.03 dBFS whose
        // waveform peaks at -6.02 dBTP.
        let url = try makeFadedFile(duration: 2) { frame in
            (
                0.25 * TruePeakTestSignals.tone(frame: frame, sampleRate: 44_100),
                0.5 * TruePeakTestSignals.quarterRateSine(frame: frame)
            )
        }
        let profile = try await analyze(url)
        XCTAssertEqual(try XCTUnwrap(profile.truePeakDBTP), -6.02, accuracy: 0.01)
    }

    func testSilentFileHasNoTruePeak() async throws {
        let url = try makeStereoFile(duration: 2) { _ in (0, 0) }
        let profile = try await analyze(url)
        XCTAssertNil(profile.truePeakDBTP, "digital silence has no peak to report")
        XCTAssertEqual(profile.integratedLoudnessLUFS, LoudnessRamps.silenceLUFS)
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

    func testCancellationMidFileThrowsAndLeavesNothing() async throws {
        // Three minutes of stereo 44.1 kHz. A full run first sets the cancel
        // point, so the cancel lands a quarter of the way into the file on any
        // machine; the run time is kept as evidence.
        let url = try makeToneFile(duration: 180, amplitude: { _ in Self.amplitude(dBFS: -23) })
        let clock = ContinuousClock()
        let start = clock.now
        _ = try await analyze(url)
        let fullRun = clock.now - start
        await MainActor.run {
            XCTContext.runActivity(named: "full-analysis-180s-stereo-44k1") { activity in
                let attachment = XCTAttachment(string: "seconds=\(fullRun)")
                attachment.lifetime = .keepAlways
                activity.add(attachment)
            }
        }

        let service = LoudnessAnalysisService()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let task = Task {
            startedContinuation.yield()
            return try await service.analyze(url: url, trackID: UUID(), fileSize: 1, dateModified: Date())
        }
        for await _ in started {
            break
        }
        try await Task.sleep(for: fullRun / 4)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // expected: no profile, partial or otherwise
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
        let phaseStep = 2 * Float.pi * 1_000 / Float(sampleRate)
        return try makeStereoFile(duration: duration, sampleRate: sampleRate) { frame in
            let sample = sinf(phaseStep * Float(frame)) * amplitude(Double(frame) / sampleRate)
            return (sample, sample)
        }
    }

    /// Writes a stereo file that fades in and out over 10 ms, so its edges
    /// add no true-peak overshoot of their own.
    private func makeFadedFile(
        duration: TimeInterval,
        sampleRate: Double = 44_100,
        sample: (Int) -> (left: Float, right: Float)
    ) throws -> URL {
        let frameCount = Int(duration * sampleRate)
        return try makeStereoFile(duration: duration, sampleRate: sampleRate) { frame in
            let fade = TruePeakTestSignals.edgeFade(frame: frame, frameCount: frameCount, sampleRate: sampleRate)
            let (left, right) = sample(frame)
            return (left * fade, right * fade)
        }
    }

    /// Writes a stereo file whose frame `n` holds `sample(n)`.
    private func makeStereoFile(
        duration: TimeInterval,
        sampleRate: Double = 44_100,
        sample: (Int) -> (left: Float, right: Float)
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
        for frame in 0 ..< Int(frameCount) {
            let (left, right) = sample(frame)
            channels[0][frame] = left
            channels[1][frame] = right
        }
        let url = directory.appendingPathComponent("tone.caf")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}
