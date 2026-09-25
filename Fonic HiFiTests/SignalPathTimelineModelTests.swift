@testable import Fonic_HiFi
import Foundation
import XCTest

final class SignalPathTimelineModelTests: XCTestCase {
    func testValidationIssuesStayAttachedToTheirOwningTimelineNode() {
        let issueTypes: [ValidationIssueType] = [
            .codecIssue,
            .configurationError,
            .processingDetected,
            .volumeScaling,
            .formatMismatch,
            .bufferMismatch,
            .noiseFloor,
            .deviceLimitation,
            .systemLimitation,
            .clockDrift,
        ]
        let issues = issueTypes.map { issueType in
            ValidationIssue(
                type: issueType,
                description: issueType.rawValue,
                severity: .warning,
                suggestedResolution: "Review the signal path"
            )
        }
        let model = SignalPathTimelineModel(snapshot: makeSnapshot(issues: issues))

        XCTAssertEqual(
            model.nodes.map(\.kind),
            [.source, .decoded, .dsp, .engineOutput, .routeDevice]
        )
        XCTAssertEqual(
            descriptions(in: .source, model: model),
            [ValidationIssueType.codecIssue.rawValue]
        )
        XCTAssertEqual(
            descriptions(in: .decoded, model: model),
            [ValidationIssueType.configurationError.rawValue]
        )
        XCTAssertEqual(
            descriptions(in: .dsp, model: model),
            [
                ValidationIssueType.processingDetected.rawValue,
                ValidationIssueType.volumeScaling.rawValue,
            ]
        )
        XCTAssertEqual(
            descriptions(in: .engineOutput, model: model),
            [
                ValidationIssueType.formatMismatch.rawValue,
                ValidationIssueType.bufferMismatch.rawValue,
                ValidationIssueType.noiseFloor.rawValue,
            ]
        )
        XCTAssertEqual(
            descriptions(in: .routeDevice, model: model),
            [
                ValidationIssueType.deviceLimitation.rawValue,
                ValidationIssueType.systemLimitation.rawValue,
                ValidationIssueType.clockDrift.rawValue,
            ]
        )
    }

    func testTimelineUsesKilohertzFormatterAndKeepsEvidenceLevels() throws {
        let model = SignalPathTimelineModel(snapshot: makeSnapshot(issues: []))
        let source = try XCTUnwrap(model.nodes.first { $0.kind == .source })

        XCTAssertEqual(source.summary, "FLAC · 96 kHz / 24-bit / Stereo")
        XCTAssertEqual(
            source.evidence.map(\.level),
            [.reported, .reported, .reported]
        )
    }

    private func descriptions(
        in kind: SignalPathTimelineNodeKind,
        model: SignalPathTimelineModel
    ) -> [String] {
        model.nodes.first { $0.kind == kind }?.issues.map(\.description) ?? []
    }

    private func makeSnapshot(issues: [ValidationIssue]) -> SignalPathSnapshot {
        let source = AudioFileInfo(
            url: URL(fileURLWithPath: "/tmp/timeline.flac"),
            format: .flac,
            duration: 1,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1,
            codec: "FLAC"
        )
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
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
        let validation = BitPerfectValidationResult(
            isValid: issues.isEmpty,
            measurementEvidence: [.sourceFormat, .actualEngineOutputFormat],
            expectedSampleRate: 96_000,
            actualSampleRate: 96_000,
            expectedBitDepth: 24,
            actualBitDepth: 24,
            actualBitDepthIsEstimated: false,
            expectedChannels: 2,
            actualChannels: 2,
            mismatchReason: issues.isEmpty ? nil : .unknownIssue,
            validationIssues: issues,
            deviceSupportsFormat: true,
            deviceCapabilitiesAreEstimated: true,
            hasAudioProcessing: false,
            systemVolume: 1,
            applicationVolume: 1
        )
        return SignalPathSnapshot(
            sourceFormat: source,
            context: context,
            validationResult: validation,
            device: nil
        )
    }
}
