@testable import Fonic_HiFi
import Foundation
import XCTest

final class SignalPathSnapshotTests: XCTestCase {
    func testEligibleSnapshotRequiresMeasuredLoadedEnginePath() {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )
        let result = makeValidationResult(
            isValid: true,
            measurementEvidence: [.sourceFormat, .actualEngineOutputFormat]
        )

        let snapshot = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence),
            validationResult: result,
            device: .usbDAC(name: "Test DAC"),
            updatedAt: Date(timeIntervalSince1970: 100)
        )

        XCTAssertEqual(snapshot.eligibility, .eligible)
        XCTAssertEqual(snapshot.source.codec, "FLAC")
        XCTAssertEqual(snapshot.loadedFormat?.sampleRate, 96_000)
        XCTAssertEqual(snapshot.loadedFormat?.sampleRateEvidence, .measured)
        XCTAssertEqual(snapshot.outputFormat.sampleRate, 96_000)
        XCTAssertEqual(snapshot.outputFormat.sampleRateEvidence, .measured)
        XCTAssertEqual(snapshot.outputFormat.bitDepthEvidence, .estimated)
        XCTAssertEqual(
            snapshot.device?.supportedSampleRates,
            [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
        )
        XCTAssertEqual(snapshot.device?.supportedBitDepths, [16, 24, 32])
        XCTAssertEqual(snapshot.device?.maxChannels, 2)
        XCTAssertTrue(snapshot.device?.supportsBitPerfect == true)
        XCTAssertTrue(snapshot.processing.isBypassed)
    }

    func testReplayGainSettingAtUnityGainKeepsEligibleSnapshot() {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )

        let untagged = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence, replayGainEnabled: true, appliedGainDB: 0),
            validationResult: makeValidationResult(
                isValid: true,
                measurementEvidence: [.sourceFormat, .actualEngineOutputFormat]
            ),
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertFalse(untagged.processing.applicationDSPActive)
        XCTAssertTrue(untagged.processing.isBypassed)
        XCTAssertEqual(untagged.eligibility, .eligible)

        let tagged = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence, replayGainEnabled: true, appliedGainDB: -4),
            validationResult: makeValidationResult(
                isValid: false,
                measurementEvidence: [.sourceFormat, .actualEngineOutputFormat],
                hasAudioProcessing: true
            ),
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertTrue(tagged.processing.applicationDSPActive)
        XCTAssertFalse(tagged.processing.isBypassed)
        XCTAssertEqual(tagged.eligibility, .ineligible)
    }

    func testConfiguredCrossfadeKeepsEligibleSnapshotUntilATransitionRenders() {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )
        let result = makeValidationResult(
            isValid: true,
            measurementEvidence: [.sourceFormat, .actualEngineOutputFormat]
        )

        let steady = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence, crossfadeEnabled: true),
            validationResult: result,
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertEqual(steady.eligibility, .eligible)

        let fading = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence, crossfadeEnabled: true, crossfadeActive: true),
            validationResult: result,
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertTrue(fading.processing.applicationDSPActive)
        XCTAssertEqual(fading.eligibility, .ineligible)
    }

    func testWorstStageGradeDecidesBypassAndOutputIsGradedHigh() {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )
        let transparentMode = AudioProcessingStage(
            type: .spokenAudioMode, description: "mode", affectsBitPerfect: false, performanceImpact: 0.1
        )
        let codec = AudioProcessingStage(
            type: .bluetoothCodec, description: "bt", affectsBitPerfect: false, performanceImpact: 0.2, quality: .lossy
        )

        let clean = SignalPathProcessingSnapshot(
            applicationDSPActive: false,
            engineProcessingActive: false,
            systemVolume: 1,
            applicationVolume: 1,
            stages: [transparentMode]
        )
        XCTAssertEqual(clean.worstQuality, .lossless)
        XCTAssertTrue(clean.isBypassed)

        let lossy = SignalPathProcessingSnapshot(
            applicationDSPActive: false,
            engineProcessingActive: false,
            systemVolume: 1,
            applicationVolume: 1,
            stages: [transparentMode, codec]
        )
        XCTAssertEqual(lossy.worstQuality, .lossy)
        XCTAssertFalse(lossy.isBypassed, "a lossy stage breaks the bypass even without a bit-perfect flag")

        let snapshot = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence),
            validationResult: makeValidationResult(
                isValid: true,
                measurementEvidence: [.sourceFormat, .actualEngineOutputFormat]
            ),
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertEqual(snapshot.outputQuality, .high)
        XCTAssertEqual(snapshot.processing.worstQuality, .lossless)
    }

    func testVerifiedNegotiationReportsOutputFormatUntilTheEngineMeasuresIt() {
        let unmeasuredOutput = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: nil,
            engineOutputChannelCount: nil,
            hasEngineProcessing: false
        )
        let matched = makeNegotiation(outcome: .matched)

        let negotiated = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: unmeasuredOutput, negotiation: matched),
            validationResult: makeValidationResult(isValid: true),
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertEqual(negotiated.outputNegotiation, matched)
        XCTAssertEqual(negotiated.outputFormat.sampleRateEvidence, .reported)
        XCTAssertEqual(negotiated.outputFormat.channelEvidence, .reported)
        XCTAssertEqual(negotiated.outputFormat.bitDepthEvidence, .estimated)

        let unverified = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(
                evidence: unmeasuredOutput,
                negotiation: makeNegotiation(outcome: .unverified(reason: "Audio session is not active"))
            ),
            validationResult: makeValidationResult(isValid: true),
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertEqual(unverified.outputFormat.sampleRateEvidence, .estimated)
        XCTAssertEqual(unverified.outputFormat.channelEvidence, .estimated)

        let unnegotiated = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: unmeasuredOutput),
            validationResult: makeValidationResult(isValid: true),
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertNil(unnegotiated.outputNegotiation)
        XCTAssertEqual(unnegotiated.outputFormat.sampleRateEvidence, .estimated)

        let measured = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(
                evidence: AudioEngineFormatEvidence(
                    isTrackLoaded: true,
                    loadedSampleRate: 96_000,
                    loadedChannelCount: 2,
                    engineOutputSampleRate: 96_000,
                    engineOutputChannelCount: 2,
                    hasEngineProcessing: false
                ),
                negotiation: matched
            ),
            validationResult: makeValidationResult(
                isValid: true,
                measurementEvidence: [.sourceFormat, .actualEngineOutputFormat]
            ),
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertEqual(measured.outputFormat.sampleRateEvidence, .measured)
        XCTAssertEqual(measured.eligibility, .eligible)
    }

    private func makeNegotiation(outcome: OutputNegotiationResult.Outcome) -> OutputNegotiationResult {
        OutputNegotiationResult(
            outcome: outcome,
            sessionSampleRate: 96_000,
            sessionChannels: 2,
            ioBufferDuration: 0.0213,
            otherAudioPlaying: false,
            attempts: 1,
            settledAfter: 0.5,
            failureReasons: []
        )
    }

    func testSnapshotIsUnavailableWithoutPostLoadEngineEvidence() {
        let result = makeValidationResult(isValid: true)

        let snapshot = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: nil),
            validationResult: result,
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )

        XCTAssertEqual(snapshot.eligibility, .unavailable)
        XCTAssertNil(snapshot.loadedFormat)
        XCTAssertEqual(snapshot.outputFormat.sampleRateEvidence, .estimated)
        XCTAssertNil(snapshot.outputOvers)
    }

    func testSnapshotCarriesOutputOversFromLoadedEngineEvidenceWithoutChangingEligibility() {
        let overs = OutputOverSummary(sampleCount: 17, peakDBFS: 0.8, isCounting: true)
        func snapshot(overs: OutputOverSummary?) -> SignalPathSnapshot {
            SignalPathSnapshot(
                sourceFormat: makeSourceFormat(),
                context: makeContext(evidence: AudioEngineFormatEvidence(
                    isTrackLoaded: true,
                    loadedSampleRate: 96_000,
                    loadedChannelCount: 2,
                    engineOutputSampleRate: 96_000,
                    engineOutputChannelCount: 2,
                    hasEngineProcessing: false,
                    outputOvers: overs
                )),
                validationResult: makeValidationResult(
                    isValid: true,
                    measurementEvidence: [.sourceFormat, .actualEngineOutputFormat]
                ),
                device: nil,
                updatedAt: Date(timeIntervalSince1970: 100)
            )
        }

        let counted = snapshot(overs: overs)
        let uncounted = snapshot(overs: nil)

        XCTAssertEqual(counted.outputOvers, overs)
        XCTAssertNil(uncounted.outputOvers)
        XCTAssertEqual(counted.eligibility, uncounted.eligibility, "Overs are an observation, not a stage")
        XCTAssertEqual(counted.processing, uncounted.processing)
        XCTAssertEqual(counted.outputQuality, uncounted.outputQuality)
    }

    func testSnapshotIgnoresOutputOversWithoutALoadedTrack() {
        let unloaded = AudioEngineFormatEvidence(
            isTrackLoaded: false,
            loadedSampleRate: nil,
            loadedChannelCount: nil,
            engineOutputSampleRate: 96_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false,
            outputOvers: OutputOverSummary(sampleCount: 3, peakDBFS: 1, isCounting: false)
        )

        let snapshot = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: unloaded),
            validationResult: makeValidationResult(isValid: true),
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )

        XCTAssertNil(snapshot.outputOvers, "Overs belong to a loaded track")
    }

    func testSnapshotIsIneligibleWhenMeasuredPathHasProcessing() {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: true
        )
        let result = makeValidationResult(
            isValid: false,
            measurementEvidence: [.sourceFormat, .actualEngineOutputFormat],
            hasAudioProcessing: true,
            mismatchReason: .audioProcessingActive
        )

        let snapshot = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence),
            validationResult: result,
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )

        XCTAssertEqual(snapshot.eligibility, .ineligible)
        XCTAssertFalse(snapshot.processing.isBypassed)
        XCTAssertEqual(snapshot.mismatchReason, .audioProcessingActive)
    }

    func testUnverifiableRouteCapsTheSnapshotOnlyWhenNothingElseBlocks() {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )
        let routeOnly = makeValidationResult(
            isValid: false,
            measurementEvidence: [.sourceFormat, .actualEngineOutputFormat],
            mismatchReason: .outputRouteUnverifiable,
            outputRoutes: [.airPlay]
        )

        let capped = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence),
            validationResult: routeOnly,
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertEqual(capped.eligibility, .unavailable)
        XCTAssertEqual(capped.mismatchReason, .outputRouteUnverifiable)

        let fading = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence, crossfadeEnabled: true, crossfadeActive: true),
            validationResult: routeOnly,
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertEqual(fading.eligibility, .ineligible, "processing Fonic sees outranks the route cap")
    }

    func testRouteCapRequiresTheRestOfThePathToBeClean() {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )
        // App volume below unity adds no stage, so only the clean check sees it.
        let lowAppVolume = BitPerfectValidationResult(
            isValid: false,
            measurementEvidence: [.sourceFormat, .actualEngineOutputFormat],
            expectedSampleRate: 96_000,
            actualSampleRate: 96_000,
            expectedBitDepth: 24,
            actualBitDepth: 24,
            outputRoutes: [.airPlay],
            applicationVolume: 0.8
        )
        XCTAssertEqual(lowAppVolume.mismatchReason, .outputRouteUnverifiable)
        XCTAssertFalse(lowAppVolume.softwarePathIsClean)

        let snapshot = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence),
            validationResult: lowAppVolume,
            device: nil,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        XCTAssertEqual(snapshot.eligibility, .ineligible)
    }

    func testSnapshotPreservesMeasuredOutputMismatchAndEstimatedBitDepth() {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 48_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )
        let result = makeValidationResult(
            isValid: false,
            measurementEvidence: [.sourceFormat, .actualEngineOutputFormat],
            actualSampleRate: 48_000,
            mismatchReason: .sampleRateMismatch
        )

        let snapshot = SignalPathSnapshot(
            sourceFormat: makeSourceFormat(),
            context: makeContext(evidence: evidence),
            validationResult: result,
            device: .builtInSpeaker(),
            updatedAt: Date(timeIntervalSince1970: 100)
        )

        XCTAssertEqual(snapshot.eligibility, .ineligible)
        XCTAssertEqual(snapshot.outputFormat.sampleRate, 48_000)
        XCTAssertEqual(snapshot.outputFormat.sampleRateEvidence, .measured)
        XCTAssertEqual(snapshot.outputFormat.bitDepth, 24)
        XCTAssertEqual(snapshot.outputFormat.bitDepthEvidence, .estimated)
        XCTAssertEqual(snapshot.mismatchReason, .sampleRateMismatch)
    }

    private func makeSourceFormat() -> AudioFileInfo {
        AudioFileInfo(
            url: URL(fileURLWithPath: "/synthetic/test.flac"),
            format: .flac,
            duration: 1,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1,
            codec: "FLAC"
        )
    }

    private func makeContext(
        evidence: AudioEngineFormatEvidence?,
        replayGainEnabled: Bool = false,
        appliedGainDB: Float = 0,
        crossfadeEnabled: Bool = false,
        crossfadeActive: Bool = false,
        negotiation: OutputNegotiationResult? = nil
    ) -> BitPerfectEligibilityContext {
        BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1,
            replayGainEnabled: replayGainEnabled,
            equalizerEnabled: false,
            crossfadeEnabled: crossfadeEnabled,
            appliedGainDB: appliedGainDB,
            crossfadeActive: crossfadeActive,
            negotiation: negotiation,
            engineEvidence: evidence
        )
    }

    private func makeValidationResult(
        isValid: Bool,
        measurementEvidence: Set<BitPerfectMeasurementEvidence> = [.sourceFormat],
        actualSampleRate: Int = 96_000,
        hasAudioProcessing: Bool = false,
        mismatchReason: BitPerfectMismatchReason? = nil,
        outputRoutes: [OutputRouteClass] = [.usbAudio]
    ) -> BitPerfectValidationResult {
        BitPerfectValidationResult(
            isValid: isValid,
            measurementEvidence: measurementEvidence,
            expectedSampleRate: 96_000,
            actualSampleRate: actualSampleRate,
            expectedBitDepth: 24,
            actualBitDepth: 24,
            actualBitDepthIsEstimated: true,
            expectedChannels: 2,
            actualChannels: 2,
            mismatchReason: mismatchReason,
            deviceSupportsFormat: true,
            deviceCapabilitiesAreEstimated: true,
            outputRoutes: outputRoutes,
            hasAudioProcessing: hasAudioProcessing,
            systemVolume: 1,
            applicationVolume: 1
        )
    }
}
