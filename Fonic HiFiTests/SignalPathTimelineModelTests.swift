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

    func testDSPAndOutputNodesCarryGradeWords() throws {
        let model = SignalPathTimelineModel(snapshot: makeSnapshot(
            issues: [],
            stages: [
                AudioProcessingStage(
                    type: .bluetoothCodec, description: "Bluetooth codec", affectsBitPerfect: true,
                    performanceImpact: 0.2, quality: .lossy
                ),
                AudioProcessingStage(
                    type: .movieMode, description: "Movie mode", affectsBitPerfect: false, performanceImpact: 0.05
                ),
            ]
        ))
        let dsp = try XCTUnwrap(model.nodes.first { $0.kind == .dsp })
        XCTAssertTrue(dsp.summary.contains("Lossy"), dsp.summary)
        XCTAssertEqual(dsp.evidence.first { $0.id == "stage-0" }?.value, "Bluetooth codec · Lossy")
        XCTAssertEqual(dsp.evidence.first { $0.id == "stage-1" }?.value, "Movie mode · Lossless")
        XCTAssertTrue(dsp.isProblem)

        let output = try XCTUnwrap(model.nodes.first { $0.kind == .engineOutput })
        let grade = try XCTUnwrap(output.evidence.first { $0.id == "output-grade" })
        XCTAssertEqual(grade.value, "Shared system output · High")
        XCTAssertEqual(grade.level, .estimated)

        let bypassed = SignalPathTimelineModel(snapshot: makeSnapshot(issues: []))
        let cleanDSP = try XCTUnwrap(bypassed.nodes.first { $0.kind == .dsp })
        XCTAssertTrue(cleanDSP.summary.hasPrefix("Bypassed · Lossless"), cleanDSP.summary)
    }

    @MainActor
    func testLimiterAndHeadroomRowsSayTheStageIsInThePathNotWhatItPrevented() throws {
        let plan = GainStagePolicy.plan(
            requestedDB: 9, truePeakDBTP: nil, context: .make(positiveGainEnabled: true, headroomEnabled: true)
        )
        let context = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1,
            replayGainEnabled: true,
            equalizerEnabled: false,
            appliedGainDB: plan.appliedDB,
            limiterEngaged: plan.limiterEngaged,
            headroomDB: plan.headroomDB,
            gainLimit: plan.limit
        )
        let model = SignalPathTimelineModel(snapshot: makeSnapshot(
            issues: [],
            stages: BitPerfectValidationEngine.applicationProcessingStages(for: context)
        ))
        let dsp = try XCTUnwrap(model.nodes.first { $0.kind == .dsp })
        let rows = dsp.evidence.filter { $0.id.hasPrefix("stage-") }.map(\.value)
        XCTAssertEqual(rows, [
            "Replay Gain +6.0 dB · High",
            "Peak limiter engaged (peak level unknown) · High",
            "Headroom -3.0 dB · High",
        ])
        XCTAssertTrue(dsp.isProblem)
        for row in rows {
            for claim in ["prevented", "no clipping", "limited", "limiter active"] {
                XCTAssertFalse(row.lowercased().contains(claim), "\(row) claims \(claim)")
            }
        }
    }

    func testEngineOutputNodeCarriesTheNegotiationRowOnlyWhenPresent() throws {
        let without = SignalPathTimelineModel(snapshot: makeSnapshot(issues: []))
        let plainOutput = try XCTUnwrap(without.nodes.first { $0.kind == .engineOutput })
        XCTAssertFalse(plainOutput.evidence.contains { $0.id == "negotiation" })

        let resampled = OutputNegotiationResult(
            outcome: .resampled(sessionRate: 48_000),
            sessionSampleRate: 48_000,
            sessionChannels: 2,
            ioBufferDuration: 0.0107,
            otherAudioPlaying: false,
            attempts: 2,
            settledAfter: 1.004,
            failureReasons: [.sampleRateMismatch(source: 96_000, output: 48_000)]
        )
        let with = SignalPathTimelineModel(snapshot: makeSnapshot(issues: [], negotiation: resampled))
        let output = try XCTUnwrap(with.nodes.first { $0.kind == .engineOutput })
        let row = try XCTUnwrap(output.evidence.first { $0.id == "negotiation" })
        XCTAssertEqual(row.level, .reported)
        XCTAssertEqual(row.value, SignalPathTimelineModel.negotiationSummary(resampled))
        XCTAssertTrue(row.value.contains("48 kHz"))
        XCTAssertTrue(row.value.contains("2"))

        let unverified = OutputNegotiationResult(
            outcome: .unverified(reason: "Audio session is not active"),
            sessionSampleRate: 0,
            sessionChannels: 0,
            ioBufferDuration: 0,
            otherAudioPlaying: false,
            attempts: 0,
            settledAfter: 0,
            failureReasons: []
        )
        let unverifiedModel = SignalPathTimelineModel(snapshot: makeSnapshot(issues: [], negotiation: unverified))
        let unverifiedRow = try XCTUnwrap(
            unverifiedModel.nodes.first { $0.kind == .engineOutput }?.evidence.first { $0.id == "negotiation" }
        )
        XCTAssertEqual(unverifiedRow.level, .unavailable)
        XCTAssertTrue(unverifiedRow.value.contains("not active"))
    }

    private func descriptions(
        in kind: SignalPathTimelineNodeKind,
        model: SignalPathTimelineModel
    ) -> [String] {
        model.nodes.first { $0.kind == kind }?.issues.map(\.description) ?? []
    }

    private func makeSnapshot(
        issues: [ValidationIssue],
        negotiation: OutputNegotiationResult? = nil,
        stages: [AudioProcessingStage] = []
    ) -> SignalPathSnapshot {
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
            negotiation: negotiation,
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
            hasAudioProcessing: !stages.isEmpty,
            processingStages: stages,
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
