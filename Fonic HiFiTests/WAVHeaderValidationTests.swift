@testable import Fonic_HiFi
import Foundation
import XCTest

final class WAVHeaderValidationTests: XCTestCase {
    func testStreamingRIFFSizePlaceholderIsTreatedAsUnknownLength() async throws {
        // FFmpeg writing WAV to a pipe leaves 0xFFFFFFFF in the RIFF size, and
        // may leave it in the data chunk size too. The audio is complete.
        for alsoDataChunk in [false, true] {
            var wav = makeValidPCMTestWAVData(frameCount: 22_050)
            wav.replaceSubrange(4 ..< 8, with: [0xFF, 0xFF, 0xFF, 0xFF])
            if alsoDataChunk, let data = wav.range(of: Data("data".utf8)) {
                wav.replaceSubrange(data.upperBound ..< data.upperBound + 4, with: [0xFF, 0xFF, 0xFF, 0xFF])
            }
            let url = try write(wav)

            let info = try await AudioFormatDetectionManager().detectFormat(at: url)

            XCTAssertEqual(info.format, .wav)
            XCTAssertEqual(info.duration, 0.5, accuracy: 0.01, "data chunk placeholder: \(alsoDataChunk)")
        }
    }

    func testZeroRIFFSizeIsNotReportedAsAnIncompletePayload() async throws {
        var wav = makeValidPCMTestWAVData(frameCount: 22_050)
        wav.replaceSubrange(4 ..< 8, with: [0, 0, 0, 0])
        let url = try write(wav)

        // CoreAudio itself rejects a RIFF size of 0, so detection still fails,
        // but in the decoder: the header check no longer calls it incomplete.
        do {
            _ = try await AudioFormatDetectionManager().detectFormat(at: url)
            XCTFail("CoreAudio rejects a RIFF size of 0")
        } catch let DetectionError.invalidFile(reason) {
            XCTAssertEqual(reason, "Audio file could not be decoded")
        }
    }

    func testTruncatedPayloadIsStillRejected() async throws {
        let url = try write(makeValidPCMTestWAVData(frameCount: 22_050).dropLast(10_000))

        do {
            _ = try await AudioFormatDetectionManager().detectFormat(at: url)
            XCTFail("A WAV missing part of its declared payload must be rejected")
        } catch let DetectionError.invalidFile(reason) {
            XCTAssertEqual(reason, "Incomplete WAV payload")
        }
    }

    private func write(_ data: Data) throws -> URL {
        let directory = try makeTemporaryTestDirectory(named: "WAVHeaderValidation", testCase: self)
        let url = directory.appendingPathComponent("streamed.wav")
        try data.write(to: url)
        return url
    }
}
