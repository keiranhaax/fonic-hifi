@testable import Fonic_HiFi
import XCTest

@MainActor
final class SignalPathBadgePresentationTests: XCTestCase {
    func testEligibleBadgeNamesEligibilityWithoutClaimingMeasurement() {
        let presentation = SignalPathBadge.presentation(for: .eligible)

        XCTAssertEqual(presentation.title, "Eligible")
        XCTAssertEqual(presentation.systemImage, "checkmark.seal.fill")
        XCTAssertEqual(
            presentation.accessibilityValue,
            "Eligible based on measured engine evidence. Physical output is not measured."
        )
    }

    func testIneligibleBadgeCommunicatesActionWithoutColorAlone() {
        let presentation = SignalPathBadge.presentation(for: .ineligible)

        XCTAssertEqual(presentation.title, "Needs Changes")
        XCTAssertEqual(presentation.systemImage, "exclamationmark.triangle.fill")
        XCTAssertEqual(
            presentation.accessibilityValue,
            "Not eligible. Open the signal path for details."
        )
    }

    func testUnavailableBadgeDoesNotPresentEligibility() {
        let presentation = SignalPathBadge.presentation(for: .unavailable)

        XCTAssertEqual(presentation.title, "Unverified")
        XCTAssertEqual(presentation.systemImage, "questionmark.circle.fill")
        XCTAssertEqual(
            presentation.accessibilityValue,
            "Signal path has not been verified for the loaded track."
        )
    }

    func testTechnicalReadoutUsesTrackMetadataWhenEachFieldIsValid() {
        let readout = TechnicalReadout(
            format: "FLAC",
            sampleRate: 44_100,
            bitDepth: 16
        )

        XCTAssertEqual(readout.string(locale: Locale(identifier: "en_US")), "FLAC · 44.1 kHz / 16-bit")
    }

    func testTechnicalReadoutFallsBackPerFieldAndIgnoresInvalidValues() {
        let track = PlayableTrackSnapshot(
            id: UUID(),
            resolvedURL: URL(fileURLWithPath: "/tmp/fallback.flac"),
            title: "Fallback",
            artist: "Artist",
            album: "Album",
            audioFormat: "Unknown",
            duration: 1,
            sampleRate: .infinity,
            bitDepth: 0,
            isLossless: false
        )
        let readout = TechnicalReadout(
            currentTrack: track,
            signalPath: makeSignalPath(codec: "FLAC", sampleRate: 96_000, bitDepth: 24)
        )

        XCTAssertEqual(readout.format, "FLAC")
        XCTAssertEqual(readout.sampleRate, 96_000)
        XCTAssertEqual(readout.bitDepth, 24)
        XCTAssertEqual(readout.string(locale: Locale(identifier: "en_US")), "FLAC · 96 kHz / 24-bit")
    }

    func testTechnicalReadoutUsesGenericLosslessOnlyWithoutSpecificCodec() {
        let track = PlayableTrackSnapshot(
            id: UUID(),
            resolvedURL: URL(fileURLWithPath: "/tmp/lossless"),
            title: "Lossless",
            artist: "Artist",
            album: "Album",
            audioFormat: "",
            duration: 1,
            sampleRate: 192_000,
            bitDepth: 24,
            isLossless: true
        )
        let readout = TechnicalReadout(currentTrack: track, signalPath: nil)

        XCTAssertEqual(readout.format, "Lossless")
        XCTAssertEqual(readout.string(locale: Locale(identifier: "en_US")), "Lossless · 192 kHz / 24-bit")
    }

    func testTechnicalReadoutOmitsAllInvalidSegments() {
        let readout = TechnicalReadout(
            format: "Unknown",
            sampleRate: .nan,
            bitDepth: 0
        )

        XCTAssertNil(readout.format)
        XCTAssertNil(readout.sampleRate)
        XCTAssertNil(readout.bitDepth)
        XCTAssertNil(readout.string())
    }

    private func makeSignalPath(
        codec: String,
        sampleRate: Double,
        bitDepth: Int
    ) -> SignalPathSnapshot {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: sampleRate,
            loadedChannelCount: 2,
            engineOutputSampleRate: sampleRate,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )
        let source = AudioFileInfo(
            url: URL(fileURLWithPath: "/tmp/source.flac"),
            format: .flac,
            duration: 1,
            bitDepth: UInt16(bitDepth),
            sampleRate: sampleRate,
            channels: 2,
            fileSize: 1,
            codec: codec
        )
        let context = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1,
            replayGainEnabled: false,
            equalizerEnabled: false,
            crossfadeEnabled: false,
            engineEvidence: evidence
        )
        let result = BitPerfectValidationResult(
            isValid: true,
            measurementEvidence: [.sourceFormat, .actualEngineOutputFormat],
            expectedSampleRate: Int(sampleRate),
            actualSampleRate: Int(sampleRate),
            expectedBitDepth: bitDepth,
            actualBitDepth: bitDepth,
            actualBitDepthIsEstimated: true,
            expectedChannels: 2,
            actualChannels: 2,
            mismatchReason: nil,
            deviceSupportsFormat: true,
            deviceCapabilitiesAreEstimated: true,
            hasAudioProcessing: false,
            systemVolume: 1,
            applicationVolume: 1
        )
        return SignalPathSnapshot(
            sourceFormat: source,
            context: context,
            validationResult: result,
            device: nil
        )
    }
}
