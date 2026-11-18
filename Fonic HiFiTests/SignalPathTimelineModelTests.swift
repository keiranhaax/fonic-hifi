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

    func testProblemNodesCarryAVisibleAndSpokenIssueMarker() throws {
        let issues = [
            ValidationIssue(type: .processingDetected, description: "Equalizer on", severity: .warning, suggestedResolution: "Disable EQ"),
            ValidationIssue(type: .volumeScaling, description: "Volume low", severity: .warning, suggestedResolution: "Raise it"),
            ValidationIssue(type: .deviceLimitation, description: "Route", severity: .warning, suggestedResolution: "Use USB"),
        ]
        let model = SignalPathTimelineModel(snapshot: makeSnapshot(issues: issues))
        let dsp = try XCTUnwrap(model.nodes.first { $0.kind == .dsp })
        let route = try XCTUnwrap(model.nodes.first { $0.kind == .routeDevice })
        let source = try XCTUnwrap(model.nodes.first { $0.kind == .source })

        XCTAssertEqual(dsp.problemLabel, "2 issues")
        XCTAssertEqual(route.problemLabel, "1 issue")
        XCTAssertNil(source.problemLabel)

        let collapsed = SignalPathTimelineModel.accessibilityValue(for: dsp, isExpanded: false)
        XCTAssertTrue(collapsed.hasPrefix("2 issues. \(dsp.summary)"), collapsed)
        XCTAssertTrue(collapsed.hasSuffix("Collapsed"), collapsed)
        XCTAssertFalse(collapsed.contains("Equalizer on"), "details stay behind the expansion")

        let expanded = SignalPathTimelineModel.accessibilityValue(for: dsp, isExpanded: true)
        XCTAssertTrue(expanded.hasPrefix("2 issues. "), expanded)
        XCTAssertTrue(expanded.contains("Equalizer on"), expanded)
        XCTAssertTrue(expanded.hasSuffix("Expanded"), expanded)

        let healthy = SignalPathTimelineModel.accessibilityValue(for: source, isExpanded: false)
        XCTAssertEqual(healthy, "\(source.summary). Collapsed")
    }

    func testOversOnlyEngineOutputIsMarkedWithoutAnIssueCount() throws {
        let model = SignalPathTimelineModel(snapshot: makeSnapshot(
            issues: [], overs: OutputOverSummary(sampleCount: 4, peakDBFS: 0.5, isCounting: true)
        ))
        let output = try XCTUnwrap(model.nodes.first { $0.kind == .engineOutput })
        XCTAssertTrue(output.isProblem)
        XCTAssertEqual(output.problemLabel, "Needs attention")
        XCTAssertTrue(
            SignalPathTimelineModel.accessibilityValue(for: output, isExpanded: false).hasPrefix("Needs attention. ")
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
        // The route codec has its own row rather than a generic stage row.
        // Rows are worded from the stage type, not the model's free text.
        XCTAssertEqual(
            dsp.evidence.first { $0.id == "route-0" }?.value,
            "Bluetooth audio codec compression (AAC/SBC) · Lossy"
        )
        XCTAssertEqual(
            dsp.evidence.first { $0.id == "stage-0" }?.value,
            "Movie playback mode - may apply dynamic range processing · Lossless"
        )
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
    func testDSPLabelFollowsFonicStateAndVolumeHasOneRow() throws {
        let volumeStage = AudioProcessingStage(
            type: .volumeControl, description: "Digital volume scaling at 50%", affectsBitPerfect: true, performanceImpact: 0.1
        )
        let lowered = SignalPathTimelineModel(snapshot: makeSnapshot(issues: [], stages: [volumeStage], systemVolume: 0.5))
        let dsp = try XCTUnwrap(lowered.nodes.first { $0.kind == .dsp })
        XCTAssertTrue(dsp.summary.hasPrefix("Bypassed · High"), dsp.summary)
        XCTAssertEqual(dsp.evidence.first { $0.id == "processing" }?.value, "Bypassed")
        XCTAssertEqual(dsp.evidence.first { $0.id == "processing" }?.level, .measured)
        XCTAssertEqual(dsp.evidence.first { $0.id == "volume" }?.value, "System volume 50% · App volume 100% · High")
        XCTAssertEqual(
            dsp.evidence.filter { $0.value.localizedCaseInsensitiveContains("volume") }.count, 1,
            "volume is listed once"
        )
        XCTAssertTrue(dsp.isProblem)

        let unity = SignalPathTimelineModel(snapshot: makeSnapshot(issues: []))
        XCTAssertEqual(
            unity.nodes.first { $0.kind == .dsp }?.evidence.first { $0.id == "volume" }?.value,
            "System volume 100% · App volume 100% · Lossless"
        )

        let unmeasured = SignalPathTimelineModel(snapshot: makeSnapshot(issues: [], hasEngineEvidence: false))
        let unmeasuredDSP = try XCTUnwrap(unmeasured.nodes.first { $0.kind == .dsp })
        XCTAssertEqual(unmeasuredDSP.evidence.first { $0.id == "processing" }?.value, "Unverified")
        XCTAssertEqual(unmeasuredDSP.evidence.first { $0.id == "processing" }?.level, .unavailable)

        let equalized = SignalPathTimelineModel(snapshot: makeSnapshot(issues: [], equalizerEnabled: true))
        XCTAssertEqual(
            equalized.nodes.first { $0.kind == .dsp }?.evidence.first { $0.id == "processing" }?.value, "Active"
        )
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

    func testEngineOutputNodeShowsTheOverRowForEachCountingState() throws {
        let clean = try overRow(OutputOverSummary(sampleCount: 0, peakDBFS: -0.4, isCounting: true))
        XCTAssertEqual(clean.row.value, "No overs detected this track")
        XCTAssertEqual(clean.row.level, .measured)
        XCTAssertFalse(clean.node.isProblem)

        let overs = try overRow(OutputOverSummary(sampleCount: 1_234, peakDBFS: 0.83, isCounting: true))
        XCTAssertEqual(overs.row.value, "Overs detected: 1,234 samples above full scale, highest +0.8 dBFS")
        XCTAssertEqual(overs.row.level, .measured)
        XCTAssertTrue(overs.node.isProblem)

        let single = try overRow(OutputOverSummary(sampleCount: 1, peakDBFS: 0.04, isCounting: true))
        XCTAssertEqual(single.row.value, "Overs detected: 1 sample above full scale, highest +0.0 dBFS")

        let notCounting = try overRow(nil)
        XCTAssertEqual(notCounting.row.value, "Overs not measured")
        XCTAssertEqual(notCounting.row.level, .unavailable)
        XCTAssertFalse(notCounting.node.isProblem)
    }

    func testOversCountedBeforeProcessingStoppedStayReportedAndStopsWithoutOversAreNotMeasured() throws {
        let earlier = try overRow(OutputOverSummary(sampleCount: 6, peakDBFS: 1.2, isCounting: false))
        XCTAssertEqual(earlier.row.value, "Overs detected: 6 samples above full scale, highest +1.2 dBFS")
        XCTAssertTrue(earlier.node.isProblem)

        let stoppedClean = try overRow(OutputOverSummary(sampleCount: 0, peakDBFS: -3, isCounting: false))
        XCTAssertEqual(stoppedClean.row.value, "Overs not measured", "A partial count cannot vouch for the track")
        XCTAssertEqual(stoppedClean.row.level, .unavailable)

        let unknownPeak = try overRow(OutputOverSummary(sampleCount: 2, peakDBFS: nil, isCounting: true))
        XCTAssertEqual(unknownPeak.row.value, "Overs detected: 2 samples above full scale")
    }

    func testEngineOutputNodeCarriesTheOverFootnote() throws {
        let model = SignalPathTimelineModel(snapshot: makeSnapshot(issues: [], overs: nil))
        let output = try XCTUnwrap(model.nodes.first { $0.kind == .engineOutput })
        XCTAssertEqual(
            output.footnote,
            "Counts samples above full scale leaving Fonic. Peaks between samples and processing after Fonic "
                + "(system mixer, Bluetooth, DAC) are not measured."
        )
        XCTAssertTrue(
            model.nodes.filter { $0.kind != .engineOutput }.allSatisfy { $0.footnote == nil },
            "Overs are shown where they are measured, on the engine output only"
        )
    }

    func testNoOverRowOrFootnoteClaimsPreventionOrLimiting() throws {
        let states: [OutputOverSummary?] = [
            nil,
            OutputOverSummary(sampleCount: 0, peakDBFS: -1, isCounting: true),
            OutputOverSummary(sampleCount: 0, peakDBFS: nil, isCounting: false),
            OutputOverSummary(sampleCount: 42, peakDBFS: 2.5, isCounting: true),
            OutputOverSummary(sampleCount: 42, peakDBFS: nil, isCounting: false),
        ]
        let forbidden = ["prevent", "no clipping", "peaks limited", "limiter active", "clipping"]
        for state in states {
            let model = SignalPathTimelineModel(snapshot: makeSnapshot(issues: [], overs: state))
            let output = try XCTUnwrap(model.nodes.first { $0.kind == .engineOutput })
            let texts = output.evidence.map(\.value) + [output.summary, output.footnote ?? ""]
            for text in texts {
                for phrase in forbidden {
                    XCTAssertFalse(
                        text.localizedCaseInsensitiveContains(phrase),
                        "\"\(text)\" must not claim \"\(phrase)\""
                    )
                }
            }
        }
    }

    func testRouteNodeShowsHowFarTheRouteCanBeVerified() throws {
        let cases: [([OutputRouteClass], String)] = [
            ([.usbAudio], "Eligibility can be assessed on this route"),
            ([.airPlay], "This route can't be verified"),
            ([.bluetooth], "Lossy codec in this route"),
        ]
        for (routes, expected) in cases {
            let model = SignalPathTimelineModel(snapshot: makeSnapshot(issues: [], outputRoutes: routes))
            let route = try XCTUnwrap(model.nodes.first { $0.kind == .routeDevice })
            let row = try XCTUnwrap(route.evidence.first { $0.id == "route-verification" })
            XCTAssertEqual(row.value, expected)
            XCTAssertEqual(row.level, .reported)
        }

        let ungraded = SignalPathTimelineModel(snapshot: makeSnapshot(issues: []))
        XCTAssertFalse(
            ungraded.nodes.contains { $0.evidence.contains { $0.id == "route-verification" } },
            "No row without a graded route"
        )
    }

    func testBannerClaimsACleanPathOnlyWhenTheRouteAloneCapsTheVerdict() {
        func snapshot(evidence: AudioEngineFormatEvidence?) -> SignalPathSnapshot {
            let context = BitPerfectEligibilityContext(
                engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
                applicationVolume: 1,
                playbackRate: 1,
                replayGainEnabled: false,
                equalizerEnabled: false,
                engineEvidence: evidence
            )
            let result = BitPerfectValidationResult(
                isValid: false,
                measurementEvidence: [.sourceFormat, .actualEngineOutputFormat],
                expectedSampleRate: 96_000,
                actualSampleRate: 96_000,
                expectedBitDepth: 24,
                actualBitDepth: 24,
                outputRoutes: [.airPlay]
            )
            let source = AudioFileInfo(
                url: URL(fileURLWithPath: "/tmp/banner.flac"), format: .flac, duration: 1,
                bitDepth: 24, sampleRate: 96_000, channels: 2, fileSize: 1, codec: "FLAC"
            )
            return SignalPathSnapshot(sourceFormat: source, context: context, validationResult: result, device: nil)
        }
        let measured = snapshot(evidence: AudioEngineFormatEvidence(
            isTrackLoaded: true, loadedSampleRate: 96_000, loadedChannelCount: 2,
            engineOutputSampleRate: 96_000, engineOutputChannelCount: 2, hasEngineProcessing: false
        ))
        XCTAssertEqual(measured.eligibility, .unavailable)
        XCTAssertTrue(measured.routeCapsEligibility)
        XCTAssertTrue(SignalPathTimelineModel.assessmentDetail(for: measured).contains("no conversion"))

        let unmeasured = snapshot(evidence: nil)
        XCTAssertEqual(unmeasured.eligibility, .unavailable)
        XCTAssertFalse(unmeasured.routeCapsEligibility)
        let detail = SignalPathTimelineModel.assessmentDetail(for: unmeasured)
        XCTAssertFalse(detail.contains("no conversion"), detail)
        XCTAssertTrue(detail.contains("Post-load engine output evidence is required"), detail)
        XCTAssertTrue(detail.contains("AirPlay"), "the unverifiable route is still named: \(detail)")
    }

    func testUnverifiableRouteDetailNamesTheRouteThatDecides() {
        XCTAssertTrue(SignalPathTimelineModel.unverifiableRouteDetail([.airPlay]).contains("AirPlay"))
        XCTAssertTrue(SignalPathTimelineModel.unverifiableRouteDetail([.usbAudio, .hdmi]).contains("display or receiver"))
        XCTAssertTrue(SignalPathTimelineModel.unverifiableRouteDetail([.builtIn]).contains("built-in speaker"))
        XCTAssertTrue(SignalPathTimelineModel.unverifiableRouteDetail([.carAudio]).contains("car"))
        XCTAssertTrue(SignalPathTimelineModel.unverifiableRouteDetail([]).contains("can't identify"))
    }

    private func overRow(
        _ overs: OutputOverSummary?
    ) throws -> (node: SignalPathTimelineNode, row: SignalPathTimelineEvidence) {
        let model = SignalPathTimelineModel(snapshot: makeSnapshot(issues: [], overs: overs))
        let node = try XCTUnwrap(model.nodes.first { $0.kind == .engineOutput })
        let row = try XCTUnwrap(node.evidence.first { $0.id == "output-overs" })
        return (node, row)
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
        stages: [AudioProcessingStage] = [],
        overs: OutputOverSummary? = nil,
        outputRoutes: [OutputRouteClass] = [],
        systemVolume: Float = 1,
        hasEngineEvidence: Bool = true,
        equalizerEnabled: Bool = false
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
            hasEngineProcessing: false,
            outputOvers: overs
        )
        let context = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1,
            replayGainEnabled: false,
            equalizerEnabled: equalizerEnabled,
            crossfadeEnabled: false,
            negotiation: negotiation,
            engineEvidence: hasEngineEvidence ? evidence : nil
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
            outputRoutes: outputRoutes,
            hasAudioProcessing: !stages.isEmpty,
            processingStages: stages,
            systemVolume: systemVolume,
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
