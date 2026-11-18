@testable import Fonic_HiFi
import XCTest

final class SignalPathTextTests: XCTestCase {
    func testIssuesAreWordedFromTypedValuesNotModelStrings() {
        let mismatch = ValidationIssue(
            type: .formatMismatch,
            description: "Sample rate mismatch: source 44100.0Hz vs output 48000Hz",
            severity: .error,
            suggestedResolution: "Configure output device to match source sample rate",
            cause: .sampleRateMismatch(sourceHz: 44100, outputHz: 48000)
        )
        XCTAssertEqual(SignalPathText.issue(mismatch), "Sample rate mismatch: source 44.1 kHz vs output 48 kHz")

        let channels = ValidationIssue(
            type: .formatMismatch, description: "Channel mismatch: source 2 vs output 1", severity: .error,
            suggestedResolution: "", cause: .channelMismatch(source: 2, output: 1)
        )
        XCTAssertEqual(SignalPathText.issue(channels), "Channel mismatch: source Stereo vs output Mono")

        let volume = ValidationIssue(
            type: .volumeScaling, description: "System volume is not at 100%", severity: .warning,
            suggestedResolution: "", cause: .systemVolume(0.5)
        )
        XCTAssertEqual(SignalPathText.issue(volume), "System volume is at 50%, not 100%")

        let freeText = ValidationIssue(type: .clockDrift, description: "Clock drift", severity: .warning, suggestedResolution: "")
        XCTAssertEqual(SignalPathText.issue(freeText), "Clock drift", "an untyped issue keeps its text")
    }

    func testStagesAreWordedFromTypedValues() {
        let conversion = AudioProcessingStage(
            type: .sampleRateConversion,
            description: "Sample rate conversion from 96000.0Hz to 48000Hz",
            affectsBitPerfect: true,
            performanceImpact: 0.3,
            detail: .sampleRateConversion(fromHz: 96000, toHz: 48000)
        )
        XCTAssertEqual(SignalPathText.stage(conversion), "Sample rate conversion from 96 kHz to 48 kHz")

        let rate = AudioProcessingStage(
            type: .sampleRateConversion, description: "Playback rate 1.25x", affectsBitPerfect: true,
            performanceImpact: 0.2, detail: .playbackRate(1.25)
        )
        XCTAssertEqual(SignalPathText.stage(rate), "Playback rate 1.25x")

        let gain = AudioProcessingStage(
            type: .replayGain, description: "", affectsBitPerfect: true, performanceImpact: 0,
            detail: .replayGain(db: 2, cappedAtTruePeak: true)
        )
        XCTAssertEqual(SignalPathText.stage(gain), "Replay Gain +2.0 dB (capped at true peak)")

        let mixing = AudioProcessingStage(
            type: .channelMixing, description: "", affectsBitPerfect: true, performanceImpact: 0,
            detail: .channelMixing(from: 6, to: 2)
        )
        XCTAssertEqual(SignalPathText.stage(mixing), "Channel mixing from 6 channels to Stereo")
    }

    func testDeviceValuesAreFormattedLikeTheReadout() {
        let dac = AudioDevice.usbDAC(name: "A Reference USB Digital-to-Analog Converter")
        XCTAssertEqual(SignalPathText.deviceCapability(dac), "192 kHz / 32-bit")
        XCTAssertEqual(SignalPathText.bitDepths([16, 16]), "16-bit")
        let both = SignalPathText.bitDepths([24, 16, 24])
        XCTAssertTrue(both.hasPrefix("16-bit"), both)
        XCTAssertEqual(both.components(separatedBy: "24-bit").count, 2, "each depth once: \(both)")
    }

    func testRouteNodeShowsTheFullDeviceNameAndTheGradedRoute() throws {
        let name = "A Reference USB Digital-to-Analog Converter"
        let model = SignalPathTimelineModel(snapshot: makeSnapshot(device: .usbDAC(name: name), routes: [.usbAudio]))
        let route = try XCTUnwrap(model.nodes.first { $0.kind == .routeDevice })

        XCTAssertEqual(route.summary, "\(name) · USB audio · 192 kHz / 32-bit")
        XCTAssertEqual(route.evidence.first { $0.id == "connection" }?.value, "USB audio")
        XCTAssertEqual(route.evidence.first { $0.id == "bit-depths" }?.value.components(separatedBy: "16-bit").count, 2)
    }

    func testResolutionsNameTheActionsThatClearEachIssue() {
        let application = ValidationIssue(
            type: .processingDetected, description: "Application audio processing is active", severity: .warning,
            suggestedResolution: "Disable EQ, set the playback rate to 1.00x",
            cause: .applicationProcessing(actions: [.disableEqualizer, .resetPlaybackRate])
        )
        XCTAssertEqual(
            SignalPathText.resolutions(for: application),
            ["Turn off the equalizer.", "Set the playback rate to 1.00x."]
        )

        let session = ValidationIssue(
            type: .processingDetected, description: "Audio processing detected in signal path", severity: .warning,
            suggestedResolution: "Disable audio processing features",
            cause: .sessionProcessing(stages: [.spatialAudio, .movieMode, .bluetoothCodec, .spatialAudio])
        )
        XCTAssertEqual(SignalPathText.resolutions(for: session), [
            "Turn off Spatial Audio for this output in Control Center.",
            "Use a wired or USB output; Bluetooth always uses a lossy codec.",
        ], "one action per clearable stage, each once; a mode that changes nothing has none")

        let route = ValidationIssue(
            type: .deviceLimitation, description: "", severity: .warning, suggestedResolution: "",
            cause: .outputRouteUnverifiable
        )
        XCTAssertEqual(
            SignalPathText.resolutions(for: route),
            ["Use wired headphones, a USB DAC, or a line output to assess eligibility."]
        )

        let freeText = ValidationIssue(type: .clockDrift, description: "Drift", severity: .warning, suggestedResolution: "Restart")
        XCTAssertEqual(SignalPathText.resolutions(for: freeText), ["Restart"])
        let none = ValidationIssue(type: .clockDrift, description: "Drift", severity: .warning, suggestedResolution: "")
        XCTAssertTrue(SignalPathText.resolutions(for: none).isEmpty)
    }

    func testEveryApplicationActionHasWording() {
        for action in ApplicationProcessingAction.allCases {
            XCTAssertTrue(SignalPathText.applicationAction(action).hasSuffix("."), "\(action)")
        }
    }

    func testExpandedNodeSpeaksEachIssueWithItsResolution() throws {
        let issue = ValidationIssue(
            type: .volumeScaling, description: "System volume is not at 100%", severity: .warning,
            suggestedResolution: "Set system volume to 100%", cause: .systemVolume(0.5)
        )
        let node = SignalPathTimelineNode(
            kind: .dsp, title: "DSP", summary: "Bypassed", systemImage: "slider.vertical.3",
            evidence: [], issues: [issue], isProblem: true
        )
        let value = SignalPathTimelineModel.accessibilityValue(for: node, isExpanded: true)
        XCTAssertTrue(
            value.contains("System volume is at 50%, not 100%. Set the system volume to 100%."),
            value
        )
    }

    func testUnverifiedSessionReasonsAreWordedAndUnknownOnesAreNotShownRaw() {
        XCTAssertEqual(
            SignalPathText.negotiationUnverified(reason: "Audio session is not active"),
            "Session unverified: the audio session is not active"
        )
        XCTAssertEqual(
            SignalPathText.negotiationUnverified(reason: "Audio session reported no sample rate"),
            "Session unverified: the audio session reported no sample rate"
        )
        XCTAssertEqual(
            SignalPathText.negotiationUnverified(reason: "Negotiation cancelled"),
            "Session unverified: negotiation was cancelled"
        )
        XCTAssertEqual(SignalPathText.negotiationUnverified(reason: "Some new English text"), "Session unverified")
    }

    func testEveryMismatchReasonHasAPresentedTitle() {
        for reason in BitPerfectMismatchReason.allCases {
            XCTAssertFalse(SignalPathText.mismatchReason(reason).isEmpty, reason.rawValue)
        }
        XCTAssertEqual(SignalPathText.mismatchReason(.outputRouteUnverifiable), "The output route can't be verified")
    }

    private func makeSnapshot(device: AudioDevice, routes: [OutputRouteClass]) -> SignalPathSnapshot {
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )
        return SignalPathSnapshot(
            sourceFormat: AudioFileInfo(
                url: URL(fileURLWithPath: "/tmp/text.flac"),
                format: .flac,
                duration: 1,
                bitDepth: 24,
                sampleRate: 96000,
                channels: 2,
                fileSize: 1,
                codec: "FLAC"
            ),
            context: BitPerfectEligibilityContext(
                engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
                applicationVolume: 1,
                playbackRate: 1,
                replayGainEnabled: false,
                equalizerEnabled: false,
                engineEvidence: evidence
            ),
            validationResult: BitPerfectValidationResult(
                isValid: true,
                measurementEvidence: [.sourceFormat, .actualEngineOutputFormat],
                expectedSampleRate: 96000,
                actualSampleRate: 96000,
                expectedBitDepth: 24,
                actualBitDepth: 24,
                outputRoutes: routes
            ),
            device: device
        )
    }
}
