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

    func testMeasuredSourceWinsOverStoredRateAndDepthOnlyForTheCurrentTrack() {
        let track = PlayableTrackSnapshot(
            id: UUID(),
            resolvedURL: URL(fileURLWithPath: "/tmp/stored.wav"),
            title: "Stored",
            artist: "Artist",
            album: "Album",
            audioFormat: "WAV",
            duration: 1,
            sampleRate: 44_100,
            bitDepth: 16,
            isLossless: true
        )
        let measured = TechnicalReadout(
            currentTrack: track,
            signalPath: makeSignalPath(codec: "WAV", sampleRate: 48_000, bitDepth: 32, trackID: track.id)
        )
        let stale = TechnicalReadout(
            currentTrack: track,
            signalPath: makeSignalPath(codec: "FLAC", sampleRate: 96_000, bitDepth: 24, trackID: UUID())
        )

        XCTAssertEqual(measured.sampleRate, 48_000)
        XCTAssertEqual(measured.bitDepth, 32)
        XCTAssertEqual(stale.sampleRate, 44_100, "Another track's path never overrides the catalog")
        XCTAssertEqual(stale.bitDepth, 16)
    }

    func testAnotherTracksPathFillsNothingTheCatalogLacks() {
        let track = PlayableTrackSnapshot(
            id: UUID(),
            resolvedURL: URL(fileURLWithPath: "/tmp/unknown.flac"),
            title: "Unknown",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 1,
            sampleRate: 0,
            bitDepth: 0,
            isLossless: true
        )
        let stale = TechnicalReadout(
            currentTrack: track,
            signalPath: makeSignalPath(codec: "FLAC", sampleRate: 96_000, bitDepth: 24, trackID: UUID())
        )

        XCTAssertNil(stale.sampleRate)
        XCTAssertNil(stale.bitDepth)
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

    func testLossyAndUnknownSourcesShowNoLosslessBadge() {
        XCTAssertNil(TechnicalReadout(format: "MP3", sampleRate: 96_000, bitDepth: 24).losslessTier)
        XCTAssertNil(TechnicalReadout(format: nil, sampleRate: nil, bitDepth: nil).losslessTier)
    }

    // The tier used to be a source label on every path. It now describes the
    // playback only when the path grades lossless at the source rate.
    func testCDQualityLosslessShowsLosslessBadgeOnlyOnALosslessPath() {
        let readout = TechnicalReadout(
            format: "FLAC", sampleRate: 44_100, bitDepth: 16, isLossless: true, pathIsLosslessAtSourceRate: true
        )
        let fortyEight = TechnicalReadout(
            format: "ALAC", sampleRate: 48_000, bitDepth: 16, isLossless: true, pathIsLosslessAtSourceRate: true
        )
        let unknownDetails = TechnicalReadout(
            format: "WAV", sampleRate: nil, bitDepth: nil, isLossless: true, pathIsLosslessAtSourceRate: true
        )
        let sourceOnly = TechnicalReadout(format: "FLAC", sampleRate: 44_100, bitDepth: 16, isLossless: true)

        XCTAssertEqual(readout.losslessTier, .lossless)
        XCTAssertEqual(fortyEight.losslessTier, .lossless)
        XCTAssertEqual(unknownDetails.losslessTier, .lossless)
        XCTAssertEqual(sourceOnly.losslessTier, .losslessSource)
        XCTAssertEqual(LosslessTier.lossless.title, "Lossless")
        XCTAssertEqual(LosslessTier.losslessSource.title, "Lossless Source")
    }

    func testHighRateOrDepthLosslessShowsHiResBadgeOnlyOnALosslessPath() {
        let highRate = TechnicalReadout(
            format: "FLAC", sampleRate: 96_000, bitDepth: 16, isLossless: true, pathIsLosslessAtSourceRate: true
        )
        let highDepth = TechnicalReadout(
            format: "FLAC", sampleRate: 48_000, bitDepth: 24, isLossless: true, pathIsLosslessAtSourceRate: true
        )
        let sourceOnly = TechnicalReadout(format: "FLAC", sampleRate: 96_000, bitDepth: 24, isLossless: true)

        XCTAssertEqual(highRate.losslessTier, .hiResLossless)
        XCTAssertEqual(highDepth.losslessTier, .hiResLossless)
        XCTAssertEqual(sourceOnly.losslessTier, .hiResLosslessSource)
        XCTAssertEqual(LosslessTier.hiResLossless.title, "Hi-Res Lossless")
        XCTAssertEqual(LosslessTier.hiResLosslessSource.title, "Hi-Res Lossless Source")
    }

    func testHiResFLACNamesTheSourceWhenThePathDoesNotGradeLossless() {
        let track = PlayableTrackSnapshot(
            id: UUID(),
            resolvedURL: URL(fileURLWithPath: "/tmp/hires.flac"),
            title: "Hi-Res",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 1,
            sampleRate: 96_000,
            bitDepth: 24,
            isLossless: true
        )
        let processed = makeSignalPath(
            codec: "FLAC", sampleRate: 96_000, bitDepth: 24, replayGainEnabled: true, appliedGainDB: -4, trackID: track.id
        )
        XCTAssertEqual(processed.eligibility, .ineligible)
        let otherRate = makeSignalPath(codec: "FLAC", sampleRate: 48_000, bitDepth: 24, trackID: track.id)
        XCTAssertEqual(otherRate.eligibility, .eligible)
        // The controller publishes the next track before its path is
        // re-measured: a same-rate snapshot of another track cannot vouch.
        let previousTrack = makeSignalPath(codec: "FLAC", sampleRate: 96_000, bitDepth: 24, trackID: UUID())
        XCTAssertEqual(previousTrack.eligibility, .eligible)
        let unattributed = makeSignalPath(codec: "FLAC", sampleRate: 96_000, bitDepth: 24)
        XCTAssertEqual(unattributed.eligibility, .eligible)

        for signalPath in [processed, otherRate, previousTrack, unattributed, nil] as [SignalPathSnapshot?] {
            let readout = TechnicalReadout(currentTrack: track, signalPath: signalPath)
            XCTAssertEqual(readout.losslessTier, .hiResLosslessSource, String(describing: signalPath?.eligibility))
            XCTAssertFalse(readout.losslessTier?.describesPlayback ?? true)
        }

        let clean = TechnicalReadout(
            currentTrack: track, signalPath: makeSignalPath(codec: "FLAC", sampleRate: 96_000, bitDepth: 24, trackID: track.id)
        )
        XCTAssertEqual(clean.losslessTier, .hiResLossless)
        XCTAssertTrue(clean.losslessTier?.describesPlayback ?? false)
    }

    func testHiResBadgeUsesSignalPathFallbackFields() {
        let track = PlayableTrackSnapshot(
            id: UUID(),
            resolvedURL: URL(fileURLWithPath: "/tmp/fallback.flac"),
            title: "Fallback",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 1,
            sampleRate: .nan,
            bitDepth: 0,
            isLossless: true
        )
        let readout = TechnicalReadout(
            currentTrack: track,
            signalPath: makeSignalPath(codec: "FLAC", sampleRate: 192_000, bitDepth: 24, trackID: track.id)
        )

        XCTAssertEqual(readout.losslessTier, .hiResLossless)
    }

    func testAccessibilityValueSpeaksTierReadoutAndEligibility() {
        XCTAssertEqual(
            SignalPathBadge.accessibilityValue(
                eligibility: .eligible,
                technicalReadout: "FLAC · 96 kHz / 24-bit",
                losslessTier: .hiResLossless
            ),
            "Hi-Res Lossless. FLAC · 96 kHz / 24-bit. "
                + "Eligible based on measured engine evidence. Physical output is not measured."
        )
        XCTAssertEqual(
            SignalPathBadge.accessibilityValue(
                eligibility: .unavailable,
                technicalReadout: nil,
                losslessTier: nil
            ),
            "Signal path has not been verified for the loaded track."
        )
    }

    func testBadgeStaysEligibleWhenReplayGainIsOnButResolvesToUnity() {
        let untagged = makeSignalPath(
            codec: "FLAC",
            sampleRate: 96_000,
            bitDepth: 24,
            replayGainEnabled: true,
            appliedGainDB: 0
        )
        XCTAssertEqual(untagged.eligibility, .eligible)
        XCTAssertEqual(SignalPathBadge.presentation(for: untagged.eligibility).title, "Eligible")

        let tagged = makeSignalPath(
            codec: "FLAC",
            sampleRate: 96_000,
            bitDepth: 24,
            replayGainEnabled: true,
            appliedGainDB: -4
        )
        XCTAssertEqual(tagged.eligibility, .ineligible)
        XCTAssertEqual(SignalPathBadge.presentation(for: tagged.eligibility).title, "Needs Changes")
    }

    func testOverRowsLeaveTheBadgeUnchangedAndNeverClaimPrevention() {
        let states: [(overs: OutputOverSummary?, row: String)] = [
            (nil, "Overs not measured"),
            (OutputOverSummary(sampleCount: 0, peakDBFS: -0.5, isCounting: true), "No overs detected this track"),
            (
                OutputOverSummary(sampleCount: 12, peakDBFS: 0.8, isCounting: true),
                "Overs detected: 12 samples above full scale, highest +0.8 dBFS"
            ),
        ]
        let baseline = makeSignalPath(codec: "FLAC", sampleRate: 96_000, bitDepth: 24)
        let baselineBadge = SignalPathBadge.presentation(for: baseline.eligibility)

        for state in states {
            let signalPath = makeSignalPath(codec: "FLAC", sampleRate: 96_000, bitDepth: 24, overs: state.overs)
            let badge = SignalPathBadge.presentation(for: signalPath.eligibility)
            XCTAssertEqual(signalPath.eligibility, baseline.eligibility, "Overs are not a stage: \(state.row)")
            XCTAssertEqual(badge.title, baselineBadge.title)
            XCTAssertEqual(badge.accessibilityValue, baselineBadge.accessibilityValue)

            let row = SignalPathTimelineModel.outputOversSummary(signalPath.outputOvers)
            XCTAssertEqual(row, state.row)
            for text in [row, SignalPathTimelineModel.outputOversFootnote, badge.accessibilityValue] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains("prevent"), text)
                XCTAssertFalse(text.localizedCaseInsensitiveContains("no clipping"), text)
                XCTAssertFalse(text.localizedCaseInsensitiveContains("peaks limited"), text)
                XCTAssertFalse(text.localizedCaseInsensitiveContains("limiter active"), text)
            }
        }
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
        bitDepth: Int,
        replayGainEnabled: Bool = false,
        appliedGainDB: Float = 0,
        overs: OutputOverSummary? = nil,
        trackID: UUID? = nil
    ) -> SignalPathSnapshot {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: sampleRate,
            loadedChannelCount: 2,
            engineOutputSampleRate: sampleRate,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false,
            outputOvers: overs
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
            replayGainEnabled: replayGainEnabled,
            equalizerEnabled: false,
            crossfadeEnabled: false,
            appliedGainDB: appliedGainDB,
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
            outputRoutes: [.usbAudio],
            hasAudioProcessing: false,
            systemVolume: 1,
            applicationVolume: 1
        )
        return SignalPathSnapshot(
            sourceFormat: source,
            context: context,
            validationResult: result,
            device: nil,
            trackID: trackID
        )
    }
}
