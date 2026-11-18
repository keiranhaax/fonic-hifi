import AVFoundation
@testable import Fonic_HiFi
import XCTest

@MainActor
final class BitPerfectValidatorTests: XCTestCase {
    func testValidateBitPerfectPlaybackAggregatesCollaboratorData() async {
        let capabilities = DeviceCapabilities(
            supportedSampleRates: [44100, 96000],
            maxBitDepth: 32,
            maxChannels: 2,
            supportsHardwareVolume: true,
            bypassesSystemMixer: true,
            bufferSizeRange: 64 ... 256,
            supportsExclusiveMode: true,
        )
        let deviceInfo = DeviceValidationInfo(
            id: "usb-dac",
            name: "Reference DAC",
            type: .usb,
            isDefault: true,
            capabilities: capabilities,
            connectionType: .usb,
        )
        let deviceManager = MockDeviceManager(
            capabilities: capabilities,
            deviceInfo: deviceInfo,
            bitDepthEstimate: 24,
        )
        let processingStage = AudioProcessingStage(
            type: .systemMixer,
            description: "System mixer active",
            affectsBitPerfect: true,
            performanceImpact: 0.4,
        )
        let analyzer = MockProcessingAnalyzer(
            detection: BitPerfectProcessingDetection(hasProcessing: true, stages: [processingStage]),
        )
        let expectedSettings = BitPerfectSettings(
            sampleRate: 96000,
            bitDepth: 24,
            bufferSize: 64,
            useExclusiveMode: true,
            bypassSystemVolume: true,
            sessionCategory: AVAudioSession.Category.playback.rawValue,
        )
        let alternative = AlternativeConfiguration(
            description: "USB DAC native",
            outputFormat: AudioOutputFormat(sampleRate: 96000, bitDepth: 24, channels: 2),
            benefits: ["Matches source format"],
            tradeoffs: [],
        )
        let recommendationEngine = MockRecommendationEngine(
            recommendedSettings: expectedSettings,
            alternatives: [alternative],
            performanceImpact: .high,
            confidence: 0.82,
        )
        let validator = BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: deviceManager,
            processingAnalyzer: analyzer,
            recommendationEngine: recommendationEngine,
        )
        let sourceFormat = AudioFileInfo(
            url: URL(fileURLWithPath: "/music/hires.flac"),
            format: .flac,
            duration: 180,
            bitDepth: 24,
            sampleRate: 96000,
            channels: 2,
            fileSize: 42_000_000,
        )

        let result = await validator.validateBitPerfectPlayback(sourceFormat: sourceFormat, outputDevice: nil)

        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.mismatchReason, .sampleRateMismatch)
        XCTAssertTrue(result.hasAudioProcessing)
        XCTAssertTrue(result.processingStages.contains(processingStage))
        XCTAssertTrue(result.processingStages.contains { $0.type == .sampleRateConversion })
        XCTAssertEqual(result.recommendedSettings, expectedSettings)
        XCTAssertEqual(result.alternatives, [alternative])
        XCTAssertEqual(result.performanceImpact, .high)
        XCTAssertEqual(result.deviceInfo, deviceInfo)
        XCTAssertEqual(result.confidence, 0.82, accuracy: 0.0001)
        XCTAssertTrue(result.actualBitDepthIsEstimated)
        XCTAssertTrue(result.deviceCapabilitiesAreEstimated)
        XCTAssertTrue(result.detailedReport.contains("Bit Depth (estimated)"))
        XCTAssertTrue(result.detailedReport.contains("Supports Format (estimated)"))
        XCTAssertEqual(deviceManager.currentCapabilitiesCallCount, 1)
        XCTAssertEqual(analyzer.detectCallCount, 1)
        XCTAssertEqual(recommendationEngine.recommendedCallCount, 1)
        XCTAssertEqual(recommendationEngine.alternativesCallCount, 1)
        XCTAssertEqual(recommendationEngine.performanceImpactCallCount, 1)
        XCTAssertEqual(recommendationEngine.validationConfidenceCallCount, 1)
    }

    func testValidateBitPerfectPlaybackReturnsCachedResult() async {
        let capabilities = DeviceCapabilities(
            supportedSampleRates: [44100, 48000],
            maxBitDepth: 24,
            maxChannels: 2,
        )
        let deviceManager = MockDeviceManager(
            capabilities: capabilities,
            deviceInfo: nil,
            bitDepthEstimate: 24,
        )
        let analyzer = MockProcessingAnalyzer(
            detection: BitPerfectProcessingDetection(hasProcessing: false, stages: []),
        )
        let recommendationEngine = MockRecommendationEngine(
            recommendedSettings: BitPerfectSettings(
                sampleRate: 44100,
                bitDepth: 16,
                bufferSize: 128,
                useExclusiveMode: false,
                bypassSystemVolume: false,
                sessionCategory: AVAudioSession.Category.playback.rawValue,
            ),
            alternatives: [],
            performanceImpact: .low,
            confidence: 0.75,
        )
        let validator = BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: deviceManager,
            processingAnalyzer: analyzer,
            recommendationEngine: recommendationEngine,
        )
        let sourceFormat = AudioFileInfo(
            url: URL(fileURLWithPath: "/music/cd.flac"),
            format: .flac,
            duration: 200,
            bitDepth: 16,
            sampleRate: 44100,
            channels: 2,
            fileSize: 30_000_000,
        )

        let first = await validator.validateBitPerfectPlayback(sourceFormat: sourceFormat, outputDevice: nil)
        let second = await validator.validateBitPerfectPlayback(sourceFormat: sourceFormat, outputDevice: nil)

        XCTAssertEqual(first, second)
        XCTAssertEqual(deviceManager.currentCapabilitiesCallCount, 1)
        XCTAssertEqual(analyzer.detectCallCount, 1)
        XCTAssertEqual(recommendationEngine.recommendedCallCount, 1)

        let changedDSPContext = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1,
            replayGainEnabled: false,
            equalizerEnabled: true
        )
        _ = await validator.validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: changedDSPContext
        )

        XCTAssertEqual(deviceManager.currentCapabilitiesCallCount, 2)
        XCTAssertEqual(analyzer.detectCallCount, 2)
        XCTAssertEqual(recommendationEngine.recommendedCallCount, 2)
    }

    func testEligibleResultDoesNotClaimMeasuredOutputWithoutCompleteEvidence() {
        let eligible = BitPerfectValidationResult(
            isValid: true,
            expectedSampleRate: 96_000,
            actualSampleRate: 96_000,
            expectedBitDepth: 24,
            actualBitDepth: 24
        )

        XCTAssertEqual(eligible.claimLevel, .eligible)
        XCTAssertEqual(eligible.statusSummary, "Bit-perfect eligible (not measured)")
        XCTAssertTrue(
            eligible.missingMeasurementEvidence.contains(.physicalOutputBitComparison)
        )

        let measured = BitPerfectValidationResult(
            isValid: true,
            measurementEvidence: Set(BitPerfectMeasurementEvidence.allCases),
            expectedSampleRate: 96_000,
            actualSampleRate: 96_000,
            expectedBitDepth: 24,
            actualBitDepth: 24
        )

        XCTAssertEqual(measured.claimLevel, .measured)
        XCTAssertEqual(measured.statusSummary, "Bit-perfect output measured")
    }

    func testValidationResultKeepsEligibilityAndFormatDetailsConsistent() {
        let result = BitPerfectValidationResult(
            isValid: true,
            expectedSampleRate: 44100,
            actualSampleRate: 44150,
            expectedBitDepth: 16,
            actualBitDepth: 24,
            expectedChannels: 1,
            actualChannels: 2
        )

        XCTAssertFalse(result.sampleRateMatches)
        XCTAssertTrue(result.bitDepthMatches)
        XCTAssertFalse(result.channelCountMatches)
        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.mismatchReason, .sampleRateMismatch)
    }

    func testCrossfadeSettingAloneKeepsEligibilityUntilATransitionRenders() {
        let configured = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1,
            replayGainEnabled: false,
            equalizerEnabled: false,
            crossfadeEnabled: true
        )
        XCTAssertTrue(configured.crossfadeEnabled)
        XCTAssertFalse(configured.crossfadeActive)
        XCTAssertFalse(configured.hasDSP)

        let rendering = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1,
            replayGainEnabled: false,
            equalizerEnabled: false,
            crossfadeEnabled: true,
            crossfadeActive: true
        )
        XCTAssertTrue(rendering.hasDSP)
    }

    func testReplayGainSettingAtUnityGainKeepsEligibility() {
        let untagged = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1,
            replayGainEnabled: true,
            equalizerEnabled: false,
            appliedGainDB: 0
        )
        XCTAssertTrue(untagged.replayGainEnabled)
        XCTAssertFalse(untagged.replayGainActive)
        XCTAssertFalse(untagged.hasDSP)

        let tagged = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1,
            replayGainEnabled: true,
            equalizerEnabled: false,
            appliedGainDB: -4
        )
        XCTAssertTrue(tagged.replayGainActive)
        XCTAssertTrue(tagged.hasDSP)
    }

    func testReplayGainStageFollowsAppliedGainNotTheSetting() async {
        let sourceFormat = makeHiResSourceFormat()
        let evidence = makeLoadedEvidence()

        let unity = await makeStandardValidator().validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: makeEvidenceContext(evidence: evidence, replayGainEnabled: true, appliedGainDB: 0)
        )
        XCTAssertFalse(unity.hasAudioProcessing)
        XCTAssertFalse(unity.processingStages.contains { $0.type == .replayGain })
        XCTAssertFalse(unity.validationIssues.contains { $0.type == .processingDetected })

        let attenuated = await makeStandardValidator().validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: makeEvidenceContext(evidence: evidence, replayGainEnabled: true, appliedGainDB: -4)
        )
        XCTAssertTrue(attenuated.hasAudioProcessing)
        XCTAssertFalse(attenuated.isValid)
        XCTAssertEqual(
            attenuated.processingStages.first { $0.type == .replayGain }?.description,
            "Replay Gain -4.0 dB"
        )
        XCTAssertFalse(attenuated.processingStages.contains { $0.type == .equalization || $0.type == .crossfade })
        XCTAssertEqual(
            attenuated.validationIssues.first { $0.type == .processingDetected }?.suggestedResolution,
            "Set Replay Gain to Off"
        )
    }

    func testCrossfadeStageAppearsOnlyWhileATransitionRenders() async {
        let sourceFormat = makeHiResSourceFormat()
        let evidence = makeLoadedEvidence()

        let idle = await makeStandardValidator().validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: makeEvidenceContext(evidence: evidence, crossfadeEnabled: true)
        )
        XCTAssertFalse(idle.hasAudioProcessing)
        XCTAssertFalse(idle.processingStages.contains { $0.type == .crossfade })

        let rendering = await makeStandardValidator().validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: makeEvidenceContext(evidence: evidence, crossfadeEnabled: true, crossfadeActive: true)
        )
        XCTAssertTrue(rendering.hasAudioProcessing)
        XCTAssertFalse(rendering.isValid)
        XCTAssertEqual(
            rendering.processingStages.first { $0.type == .crossfade }?.description,
            "Crossfade in progress"
        )
        XCTAssertEqual(
            rendering.validationIssues.first { $0.type == .processingDetected }?.suggestedResolution,
            "Let the crossfade finish"
        )
    }

    func testStageQualityDefaultsFromBitPerfectEffectAndOrdersBySeverity() {
        let transparent = AudioProcessingStage(type: .movieMode, description: "mode", affectsBitPerfect: false, performanceImpact: 0)
        let changing = AudioProcessingStage(type: .equalization, description: "eq", affectsBitPerfect: true, performanceImpact: 0.2)
        let codec = AudioProcessingStage(
            type: .bluetoothCodec, description: "bt", affectsBitPerfect: true, performanceImpact: 0.2, quality: .lossy
        )

        XCTAssertEqual(transparent.quality, .lossless)
        XCTAssertEqual(changing.quality, .high)
        XCTAssertEqual(codec.quality, .lossy)
        XCTAssertTrue(StageQuality.lossless < .high)
        XCTAssertTrue(StageQuality.high < .lossy)
        XCTAssertEqual([codec, transparent, changing].map(\.quality).max(), .lossy)
    }

    func testApplicationProcessingStagesAreGradedHigh() {
        let context = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1.25,
            replayGainEnabled: true,
            equalizerEnabled: true,
            crossfadeEnabled: true,
            appliedGainDB: -2,
            crossfadeActive: true
        )

        let stages = BitPerfectValidationEngine.applicationProcessingStages(for: context)

        XCTAssertEqual(stages.map(\.type), [.equalization, .replayGain, .sampleRateConversion, .crossfade])
        XCTAssertEqual(Set(stages.map(\.quality)), [.high])
        XCTAssertEqual(
            BitPerfectValidationEngine.applicationProcessingResolution(for: context),
            "Disable EQ, set Replay Gain to Off, set the playback rate to 1.00x, let the crossfade finish"
        )
    }

    func testLimiterAndHeadroomStagesFollowTheGainPlan() {
        func context(for plan: GainStagePlan, playbackRate: Double = 1) -> BitPerfectEligibilityContext {
            BitPerfectEligibilityContext(
                engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
                applicationVolume: 1,
                playbackRate: playbackRate,
                replayGainEnabled: true,
                equalizerEnabled: false,
                appliedGainDB: plan.appliedDB,
                limiterEngaged: plan.limiterEngaged,
                headroomDB: plan.headroomDB,
                gainLimit: plan.limit
            )
        }

        let measured = context(for: GainStagePolicy.plan(
            requestedDB: 4.5, truePeakDBTP: -9, context: .make(positiveGainEnabled: true, headroomEnabled: true)
        ))
        let measuredStages = BitPerfectValidationEngine.applicationProcessingStages(for: measured)
        XCTAssertEqual(measuredStages.map(\.type), [.replayGain, .peakLimiter, .headroom])
        XCTAssertEqual(measuredStages.map(\.description), [
            "Replay Gain +4.5 dB",
            "Peak limiter in path (measured peak stays below full scale)",
            "Headroom -3.0 dB",
        ])
        XCTAssertEqual(Set(measuredStages.map(\.quality)), [.high], "limiting is processing, never lossy")
        XCTAssertTrue(measuredStages.allSatisfy(\.affectsBitPerfect))
        XCTAssertTrue(measured.hasDSP)
        XCTAssertEqual(
            BitPerfectValidationEngine.applicationProcessingResolution(for: measured),
            "Set Replay Gain to Off, turn off Raise Quiet Tracks"
        )

        let capped = context(for: GainStagePolicy.plan(
            requestedDB: 4.5, truePeakDBTP: -2, context: .make(positiveGainEnabled: true)
        ))
        XCTAssertEqual(
            BitPerfectValidationEngine.applicationProcessingStages(for: capped).map(\.description),
            ["Replay Gain +2.0 dB (capped at true peak)", "Peak limiter in path (measured peak stays below full scale)"]
        )

        let unknown = context(for: GainStagePolicy.plan(
            requestedDB: 9, truePeakDBTP: nil, context: .make(positiveGainEnabled: true)
        ))
        XCTAssertEqual(
            BitPerfectValidationEngine.applicationProcessingStages(for: unknown).map(\.description),
            ["Replay Gain +6.0 dB", "Peak limiter engaged (peak level unknown)"]
        )

        // Headroom has no action of its own: it disappears with its cause.
        let slowed = context(
            for: GainStagePolicy.plan(requestedDB: 0, truePeakDBTP: nil, context: .make(headroomEnabled: true, playbackRate: 1.25)),
            playbackRate: 1.25
        )
        XCTAssertEqual(
            BitPerfectValidationEngine.applicationProcessingStages(for: slowed).map(\.type),
            [.headroom, .sampleRateConversion]
        )
        XCTAssertEqual(
            BitPerfectValidationEngine.applicationProcessingResolution(for: slowed),
            "Set the playback rate to 1.00x"
        )
    }

    func testUnityPlansStayEligibleWithEveryStageBypassed() {
        let plans = [
            GainStagePlan.defaultSettings(requestedDB: 0),
            GainStagePlan.defaultSettings(requestedDB: 4.5),
            GainStagePolicy.plan(requestedDB: 4.5, truePeakDBTP: 0.8, context: .make(positiveGainEnabled: true)),
            GainStagePolicy.plan(
                requestedDB: 4.5, truePeakDBTP: nil, context: .make(positiveGainEnabled: true, engineSupportsBoost: false)
            ),
            GainStagePolicy.plan(requestedDB: 4.5, truePeakDBTP: nil, context: .make(positiveGainEnabled: true, channelCount: 6)),
            GainStagePolicy.plan(requestedDB: 0, truePeakDBTP: nil, context: .make(headroomEnabled: true)),
        ]
        for plan in plans {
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
            XCTAssertTrue(plan.isUnity, "\(plan)")
            XCTAssertFalse(context.hasDSP, "\(plan)")
            XCTAssertTrue(BitPerfectValidationEngine.applicationProcessingStages(for: context).isEmpty, "\(plan)")
        }
    }

    func testNegotiatedSessionRateIsUsedUntilTheEngineMeasuresItsOutput() async {
        let sourceFormat = makeHiResSourceFormat()
        let preLoad = AudioEngineFormatEvidence(
            isTrackLoaded: false,
            loadedSampleRate: nil,
            loadedChannelCount: nil,
            engineOutputSampleRate: nil,
            engineOutputChannelCount: nil,
            hasEngineProcessing: false
        )

        let matched = await makeStandardValidator().validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: makeEvidenceContext(
                evidence: preLoad,
                negotiation: makeNegotiation(outcome: .matched, sessionSampleRate: 96000)
            )
        )
        XCTAssertEqual(matched.actualSampleRate, 96000)
        XCTAssertTrue(matched.sampleRateMatches)
        XCTAssertFalse(matched.validationIssues.contains { $0.description == "Another app is playing audio" })

        let resampled = await makeStandardValidator().validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: makeEvidenceContext(
                evidence: preLoad,
                negotiation: makeNegotiation(outcome: .resampled(sessionRate: 48000), sessionSampleRate: 48000)
            )
        )
        XCTAssertEqual(resampled.actualSampleRate, 48000)
        XCTAssertFalse(resampled.sampleRateMatches)
        XCTAssertEqual(resampled.mismatchReason, .sampleRateMismatch)

        let shared = await makeStandardValidator().validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: makeEvidenceContext(
                evidence: preLoad,
                negotiation: makeNegotiation(outcome: .matched, sessionSampleRate: 96000, otherAudioPlaying: true)
            )
        )
        XCTAssertTrue(shared.validationIssues.contains { $0.description == "Another app is playing audio" })

        let measured = await makeStandardValidator().validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: makeEvidenceContext(
                evidence: makeLoadedEvidence(),
                negotiation: makeNegotiation(outcome: .resampled(sessionRate: 48000), sessionSampleRate: 48000)
            )
        )
        XCTAssertEqual(measured.actualSampleRate, 96000, "measured engine output outranks the negotiation")
    }

    private func makeNegotiation(
        outcome: OutputNegotiationResult.Outcome,
        sessionSampleRate: Double,
        otherAudioPlaying: Bool = false
    ) -> OutputNegotiationResult {
        OutputNegotiationResult(
            outcome: outcome,
            sessionSampleRate: sessionSampleRate,
            sessionChannels: 2,
            ioBufferDuration: 0.0107,
            otherAudioPlaying: otherAudioPlaying,
            attempts: 1,
            settledAfter: 0.5,
            failureReasons: []
        )
    }

    private func makeStandardValidator() -> BitPerfectValidator {
        BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: MockDeviceManager(
                capabilities: DeviceCapabilities(
                    supportedSampleRates: [44100, 48000, 96000],
                    maxBitDepth: 24,
                    maxChannels: 2
                ),
                deviceInfo: nil,
                bitDepthEstimate: 24
            ),
            processingAnalyzer: MockProcessingAnalyzer(
                detection: BitPerfectProcessingDetection(hasProcessing: false, stages: [])
            ),
            recommendationEngine: MockRecommendationEngine(
                recommendedSettings: BitPerfectSettings(),
                alternatives: [],
                performanceImpact: .low,
                confidence: 0.9
            )
        )
    }

    private func makeHiResSourceFormat() -> AudioFileInfo {
        AudioFileInfo(
            url: URL(fileURLWithPath: "/music/hires.flac"),
            format: .flac,
            duration: 180,
            bitDepth: 24,
            sampleRate: 96000,
            channels: 2,
            fileSize: 42_000_000
        )
    }

    private func makeLoadedEvidence() -> AudioEngineFormatEvidence {
        AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )
    }

    func testPostLoadEngineEvidenceInvalidatesValidationCache() async {
        let capabilities = DeviceCapabilities(
            supportedSampleRates: [44100, 48000, 96000],
            maxBitDepth: 24,
            maxChannels: 2
        )
        let deviceManager = MockDeviceManager(
            capabilities: capabilities,
            deviceInfo: nil,
            bitDepthEstimate: 24
        )
        let analyzer = MockProcessingAnalyzer(
            detection: BitPerfectProcessingDetection(hasProcessing: false, stages: [])
        )
        let recommendationEngine = MockRecommendationEngine(
            recommendedSettings: BitPerfectSettings(),
            alternatives: [],
            performanceImpact: .low,
            confidence: 0.9
        )
        let validator = BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: deviceManager,
            processingAnalyzer: analyzer,
            recommendationEngine: recommendationEngine
        )
        let sourceFormat = AudioFileInfo(
            url: URL(fileURLWithPath: "/music/hires.flac"),
            format: .flac,
            duration: 180,
            bitDepth: 24,
            sampleRate: 96000,
            channels: 2,
            fileSize: 42_000_000
        )
        let preLoadContext = makeEvidenceContext(
            evidence: AudioEngineFormatEvidence(
                isTrackLoaded: false,
                loadedSampleRate: nil,
                loadedChannelCount: nil,
                engineOutputSampleRate: 48000,
                engineOutputChannelCount: 2,
                hasEngineProcessing: false
            )
        )

        _ = await validator.validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: preLoadContext
        )
        _ = await validator.validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: preLoadContext
        )
        XCTAssertEqual(deviceManager.currentCapabilitiesCallCount, 1)

        let postLoadContext = makeEvidenceContext(
            evidence: AudioEngineFormatEvidence(
                isTrackLoaded: true,
                loadedSampleRate: 96000,
                loadedChannelCount: 2,
                engineOutputSampleRate: 96000,
                engineOutputChannelCount: 2,
                hasEngineProcessing: false
            )
        )
        _ = await validator.validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: postLoadContext
        )

        XCTAssertEqual(deviceManager.currentCapabilitiesCallCount, 2)
        XCTAssertEqual(analyzer.detectCallCount, 2)
    }

    func testLoadedEngineEvidenceOverridesSessionOutputFormat() async {
        let capabilities = DeviceCapabilities(
            supportedSampleRates: [44100, 48000, 96000],
            maxBitDepth: 24,
            maxChannels: 2
        )
        let validator = BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: MockDeviceManager(
                capabilities: capabilities,
                deviceInfo: nil,
                bitDepthEstimate: 24
            ),
            processingAnalyzer: MockProcessingAnalyzer(
                detection: BitPerfectProcessingDetection(hasProcessing: false, stages: [])
            ),
            recommendationEngine: MockRecommendationEngine(
                recommendedSettings: BitPerfectSettings(),
                alternatives: [],
                performanceImpact: .low,
                confidence: 0.9
            )
        )
        let sourceFormat = AudioFileInfo(
            url: URL(fileURLWithPath: "/music/hires.flac"),
            format: .flac,
            duration: 180,
            bitDepth: 24,
            sampleRate: 96000,
            channels: 2,
            fileSize: 42_000_000
        )
        let context = makeEvidenceContext(
            evidence: AudioEngineFormatEvidence(
                isTrackLoaded: true,
                loadedSampleRate: 96000,
                loadedChannelCount: 2,
                engineOutputSampleRate: 48000,
                engineOutputChannelCount: 2,
                hasEngineProcessing: false
            )
        )

        let result = await validator.validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: context
        )

        XCTAssertEqual(result.actualSampleRate, 48000)
        XCTAssertFalse(result.sampleRateMatches)
        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.mismatchReason, .sampleRateMismatch)
        XCTAssertTrue(result.processingStages.contains { $0.type == .sampleRateConversion })
        XCTAssertTrue(result.measurementEvidence.contains(.sourceFormat))
        XCTAssertTrue(result.measurementEvidence.contains(.actualEngineOutputFormat))
        XCTAssertEqual(result.claimLevel, .ineligible)
    }

    func testEngineProcessingEvidenceForcesIneligibility() async {
        let capabilities = DeviceCapabilities(
            supportedSampleRates: [44100, 48000, 96000],
            maxBitDepth: 24,
            maxChannels: 2
        )
        let validator = BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: MockDeviceManager(
                capabilities: capabilities,
                deviceInfo: nil,
                bitDepthEstimate: 24
            ),
            processingAnalyzer: MockProcessingAnalyzer(
                detection: BitPerfectProcessingDetection(hasProcessing: false, stages: [])
            ),
            recommendationEngine: MockRecommendationEngine(
                recommendedSettings: BitPerfectSettings(),
                alternatives: [],
                performanceImpact: .low,
                confidence: 0.9
            )
        )
        let sourceFormat = AudioFileInfo(
            url: URL(fileURLWithPath: "/music/hires.flac"),
            format: .flac,
            duration: 180,
            bitDepth: 24,
            sampleRate: 96000,
            channels: 2,
            fileSize: 42_000_000
        )
        let context = makeEvidenceContext(
            evidence: AudioEngineFormatEvidence(
                isTrackLoaded: true,
                loadedSampleRate: 96000,
                loadedChannelCount: 2,
                engineOutputSampleRate: 96000,
                engineOutputChannelCount: 2,
                hasEngineProcessing: true
            )
        )

        let result = await validator.validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil,
            context: context
        )

        XCTAssertFalse(result.isValid)
        XCTAssertTrue(result.hasAudioProcessing)
        XCTAssertTrue(
            result.validationIssues.contains { $0.description == "Engine-side audio processing is active" }
        )
        XCTAssertTrue(
            result.processingStages.contains { $0.description == "Engine graph processing active" }
        )
    }

    /// A 16-bit 44.1 kHz stereo source on a path that matches it everywhere
    /// Fonic can see: measured engine output at the source rate, unity
    /// volumes, no processing. Only the route differs between cases.
    private func validateMatchedCDPath(
        routes: [OutputRouteClass],
        stages: [AudioProcessingStage] = []
    ) async -> (result: BitPerfectValidationResult, snapshot: SignalPathSnapshot) {
        let validator = BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: MockDeviceManager(
                capabilities: DeviceCapabilities(supportedSampleRates: [44100, 48000], maxBitDepth: 16, maxChannels: 2),
                deviceInfo: nil,
                bitDepthEstimate: 16
            ),
            processingAnalyzer: MockProcessingAnalyzer(
                detection: BitPerfectProcessingDetection(
                    hasProcessing: !stages.isEmpty,
                    stages: stages,
                    outputRoutes: routes,
                    systemVolume: 1
                )
            ),
            recommendationEngine: MockRecommendationEngine(
                recommendedSettings: BitPerfectSettings(),
                alternatives: [],
                performanceImpact: .low,
                confidence: 0.9
            )
        )
        let source = AudioFileInfo(
            url: URL(fileURLWithPath: "/music/cd.flac"),
            format: .flac,
            duration: 180,
            bitDepth: 16,
            sampleRate: 44100,
            channels: 2,
            fileSize: 30_000_000
        )
        let context = makeEvidenceContext(evidence: AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 44100,
            loadedChannelCount: 2,
            engineOutputSampleRate: 44100,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        ))
        let result = await validator.validateBitPerfectPlayback(sourceFormat: source, outputDevice: nil, context: context)
        let snapshot = SignalPathSnapshot(sourceFormat: source, context: context, validationResult: result, device: nil)
        return (result, snapshot)
    }

    private func validateUSBPath(
        capabilities: DeviceCapabilities,
        sourceRate: Double,
        sourceBitDepth: UInt16,
        measuredOutputRate: Double,
        bitDepthEstimate: Int = 24
    ) async -> BitPerfectValidationResult {
        let validator = BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: MockDeviceManager(capabilities: capabilities, deviceInfo: nil, bitDepthEstimate: bitDepthEstimate),
            processingAnalyzer: MockProcessingAnalyzer(
                detection: BitPerfectProcessingDetection(hasProcessing: false, stages: [], outputRoutes: [.usbAudio])
            ),
            recommendationEngine: MockRecommendationEngine(
                recommendedSettings: BitPerfectSettings(),
                alternatives: [],
                performanceImpact: .low,
                confidence: 0.9
            )
        )
        return await validator.validateBitPerfectPlayback(
            sourceFormat: AudioFileInfo(
                url: URL(fileURLWithPath: "/music/family.flac"),
                format: .flac,
                duration: 180,
                bitDepth: sourceBitDepth,
                sampleRate: sourceRate,
                channels: 2,
                fileSize: 42_000_000
            ),
            outputDevice: nil,
            context: makeEvidenceContext(evidence: AudioEngineFormatEvidence(
                isTrackLoaded: true,
                loadedSampleRate: sourceRate,
                loadedChannelCount: 2,
                engineOutputSampleRate: measuredOutputRate,
                engineOutputChannelCount: 2,
                hasEngineProcessing: false
            ))
        )
    }

    func testMeasuredSourceRateOverridesAnEstimatedTableThatLacksIt() async {
        // The table shipped before the 44.1 kHz family was added.
        let oldTable = DeviceCapabilities(supportedSampleRates: [44100, 48000, 96000, 192_000], maxBitDepth: 24, maxChannels: 2)
        for rate in [88200.0, 176_400] {
            let measured = await validateUSBPath(
                capabilities: oldTable, sourceRate: rate, sourceBitDepth: 24, measuredOutputRate: rate
            )
            XCTAssertTrue(measured.deviceSupportsFormat, "\(rate)")
            XCTAssertFalse(measured.validationIssues.contains { $0.type == .deviceLimitation }, "\(rate)")
            XCTAssertTrue(measured.isValid, "\(rate)")
            XCTAssertNil(measured.mismatchReason, "\(rate)")

            let resampled = await validateUSBPath(
                capabilities: oldTable, sourceRate: rate, sourceBitDepth: 24, measuredOutputRate: 48000
            )
            XCTAssertFalse(resampled.deviceSupportsFormat, "nothing measured contradicts the estimate: \(rate)")
            XCTAssertEqual(resampled.mismatchReason, .sampleRateMismatch, "\(rate)")
        }
    }

    func testUSBEstimateCoversBothRateFamilies() async {
        let table = BitPerfectDeviceManager.estimatedCapabilities(for: .usbAudio)
        for rate in [44100, 48000, 88200, 96000, 176_400, 192_000] {
            XCTAssertTrue(table.supportedSampleRates.contains(rate), "\(rate)")
        }
        let resampled = await validateUSBPath(
            capabilities: table, sourceRate: 176_400, sourceBitDepth: 24, measuredOutputRate: 48000
        )
        XCTAssertTrue(resampled.deviceSupportsFormat, "the estimate lists 176.4 kHz")
        XCTAssertEqual(resampled.mismatchReason, .sampleRateMismatch)
    }

    func testEstimatedBitDepthStillLimitsBecauseNothingMeasuresIt() async {
        let table = BitPerfectDeviceManager.estimatedCapabilities(for: .usbAudio)
        let result = await validateUSBPath(
            capabilities: table, sourceRate: 96000, sourceBitDepth: 32, measuredOutputRate: 96000, bitDepthEstimate: 24
        )
        XCTAssertFalse(result.bitDepthMatches)
        XCTAssertFalse(result.deviceSupportsFormat)
        XCTAssertEqual(result.mismatchReason, .bitDepthMismatch)
    }

    func testSystemVolumeBelowUnityIsGradedOnce() async {
        let validator = BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: MockDeviceManager(
                capabilities: DeviceCapabilities(supportedSampleRates: [96000], maxBitDepth: 24, maxChannels: 2),
                deviceInfo: nil,
                bitDepthEstimate: 24
            ),
            processingAnalyzer: MockProcessingAnalyzer(
                detection: BitPerfectProcessingDetection(
                    hasProcessing: false, stages: [], outputRoutes: [.usbAudio], systemVolume: 0.5
                )
            ),
            recommendationEngine: MockRecommendationEngine(
                recommendedSettings: BitPerfectSettings(),
                alternatives: [],
                performanceImpact: .low,
                confidence: 0.9
            )
        )

        let result = await validator.validateBitPerfectPlayback(
            sourceFormat: makeHiResSourceFormat(),
            outputDevice: nil,
            context: makeEvidenceContext(evidence: makeLoadedEvidence())
        )

        XCTAssertEqual(result.systemVolume, 0.5)
        XCTAssertEqual(result.mismatchReason, .systemVolumeNotUnity)
        XCTAssertEqual(result.processingStages.filter { $0.type == .volumeControl }.count, 1)
        XCTAssertEqual(result.validationIssues.filter { $0.type == .volumeScaling }.count, 1)
        XCTAssertFalse(result.validationIssues.contains { $0.type == .processingDetected })
    }

    func testUnverifiableRoutesCannotGradeEligibleOnAMatchingPath() async {
        let cases: [[OutputRouteClass]] = [[.airPlay], [.carAudio], [.hdmi], [.builtIn], [.other], [], [.usbAudio, .hdmi]]
        for routes in cases {
            let (result, snapshot) = await validateMatchedCDPath(routes: routes)
            let label = routes.map(\.rawValue).joined(separator: "+")

            XCTAssertFalse(result.isValid, label)
            XCTAssertEqual(result.mismatchReason, .outputRouteUnverifiable, label)
            XCTAssertEqual(result.outputRoutes, routes, label)
            XCTAssertTrue(result.sampleRateMatches && result.bitDepthMatches && result.channelCountMatches, label)
            XCTAssertEqual(
                result.validationIssues.filter { $0.type == .deviceLimitation }.map(\.description),
                ["This output route can't be verified"],
                label
            )
            XCTAssertEqual(snapshot.eligibility, .unavailable, "an unverifiable route caps the verdict: \(label)")
            XCTAssertEqual(snapshot.outputRoutes, routes, label)
        }
    }

    func testSoftwareVerifiableRoutesKeepEligibilityOnAMatchingPath() async {
        for route in [OutputRouteClass.usbAudio, .wiredHeadphones, .lineOut, .thunderbolt] {
            let (result, snapshot) = await validateMatchedCDPath(routes: [route])

            XCTAssertTrue(result.isValid, route.rawValue)
            XCTAssertNil(result.mismatchReason, route.rawValue)
            XCTAssertTrue(result.validationIssues.isEmpty, route.rawValue)
            XCTAssertEqual(snapshot.eligibility, .eligible, route.rawValue)
        }
    }

    func testUnverifiableRouteStaysIneligibleWhenSomethingFonicSeesAlsoBlocks() async {
        let spatial = AudioProcessingStage(
            type: .spatialAudio, description: "Spatial Audio processing is enabled", affectsBitPerfect: true, performanceImpact: 0.4
        )
        let (result, snapshot) = await validateMatchedCDPath(routes: [.airPlay], stages: [spatial])

        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.mismatchReason, .audioProcessingActive, "the route reason ranks last")
        XCTAssertEqual(snapshot.eligibility, .ineligible)
    }

    func testBluetoothRouteGradesThroughItsCodecStageNotTheUnverifiableCap() async {
        let codec = AudioProcessingStage(
            type: .bluetoothCodec, description: "Bluetooth audio codec compression (AAC/SBC)",
            affectsBitPerfect: true, performanceImpact: 0.2, quality: .lossy
        )
        let (result, snapshot) = await validateMatchedCDPath(routes: [.bluetooth], stages: [codec])

        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.mismatchReason, .audioProcessingActive)
        XCTAssertFalse(result.validationIssues.contains { $0.type == .deviceLimitation })
        XCTAssertEqual(snapshot.eligibility, .ineligible)
        XCTAssertEqual(snapshot.processing.worstQuality, .lossy)
    }

    private func makeEvidenceContext(
        evidence: AudioEngineFormatEvidence,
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

    func testChannelMismatchPreventsEligibilityAndRecordsConversion() async {
        let audioSession = AVAudioSession.sharedInstance()
        let routeChannels = audioSession.currentRoute.outputs.first?.channels?.count ?? 2
        let outputChannels = audioSession.outputNumberOfChannels > 0
            ? Int(audioSession.outputNumberOfChannels)
            : routeChannels
        let sourceChannels = UInt8(outputChannels == 1 ? 2 : 1)
        let sampleRate = Int(audioSession.sampleRate)
        let capabilities = DeviceCapabilities(
            supportedSampleRates: [sampleRate],
            maxBitDepth: 16,
            maxChannels: max(outputChannels, Int(sourceChannels))
        )
        let validator = BitPerfectValidator(
            audioSession: audioSession,
            deviceManager: MockDeviceManager(
                capabilities: capabilities,
                deviceInfo: nil,
                bitDepthEstimate: 16
            ),
            processingAnalyzer: MockProcessingAnalyzer(
                detection: BitPerfectProcessingDetection(hasProcessing: false, stages: [])
            ),
            recommendationEngine: MockRecommendationEngine(
                recommendedSettings: BitPerfectSettings(),
                alternatives: [],
                performanceImpact: .low,
                confidence: 0.5
            )
        )
        let sourceFormat = AudioFileInfo(
            url: URL(fileURLWithPath: "/synthetic/channel-check.wav"),
            format: .wav,
            duration: 1,
            bitDepth: 16,
            sampleRate: Double(sampleRate),
            channels: sourceChannels,
            fileSize: 1
        )

        let result = await validator.validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: nil
        )

        XCTAssertFalse(result.channelCountMatches)
        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.mismatchReason, .channelCountMismatch)
        XCTAssertTrue(result.validationIssues.contains { $0.type == .formatMismatch })
        XCTAssertTrue(result.processingStages.contains { $0.type == .channelMixing })
    }

    func testAnalyzeAudioPathUsesValidationEngineCollaborators() async {
        let capabilities = DeviceCapabilities(
            supportedSampleRates: [44100, 48000],
            maxBitDepth: 24,
            maxChannels: 2,
            supportsHardwareVolume: true,
            bypassesSystemMixer: false,
            bufferSizeRange: 128 ... 1024,
            supportsExclusiveMode: false
        )
        let deviceInfo = DeviceValidationInfo(
            id: "built-in",
            name: "Built-in",
            type: .builtin,
            isDefault: true,
            capabilities: capabilities,
            connectionType: .builtin
        )
        let deviceManager = MockDeviceManager(
            capabilities: capabilities,
            deviceInfo: deviceInfo,
            bitDepthEstimate: 16
        )
        let stage = AudioProcessingStage(
            type: .systemMixer,
            description: "Mixer",
            affectsBitPerfect: true,
            performanceImpact: 0.2
        )
        let analyzer = MockProcessingAnalyzer(
            detection: BitPerfectProcessingDetection(hasProcessing: true, stages: [stage])
        )
        let recommendationEngine = MockRecommendationEngine(
            recommendedSettings: BitPerfectSettings(
                sampleRate: 44100,
                bitDepth: 16,
                bufferSize: 128,
                useExclusiveMode: false,
                bypassSystemVolume: false,
                sessionCategory: AVAudioSession.Category.playback.rawValue
            ),
            alternatives: [],
            performanceImpact: .low,
            confidence: 0.6
        )

        let validator = BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: deviceManager,
            processingAnalyzer: analyzer,
            recommendationEngine: recommendationEngine
        )

        let analysis = await validator.analyzeAudioPath()

        XCTAssertEqual(deviceManager.currentDeviceInfoCallCount, 1)
        XCTAssertEqual(analyzer.detectCallCount, 1)
        XCTAssertTrue(analysis.processingStages.contains(stage))
    }

    func testGetOptimalConfigurationRequestsRecommendations() async {
        let capabilities = DeviceCapabilities(
            supportedSampleRates: [44100, 96000],
            maxBitDepth: 24,
            maxChannels: 2,
            supportsHardwareVolume: true,
            bypassesSystemMixer: true,
            bufferSizeRange: 64 ... 256,
            supportsExclusiveMode: true
        )
        let deviceManager = MockDeviceManager(
            capabilities: capabilities,
            deviceInfo: nil,
            bitDepthEstimate: 24
        )
        let analyzer = MockProcessingAnalyzer(
            detection: BitPerfectProcessingDetection(hasProcessing: false, stages: [])
        )
        let recommendationEngine = MockRecommendationEngine(
            recommendedSettings: BitPerfectSettings(
                sampleRate: 96000,
                bitDepth: 24,
                bufferSize: 64,
                useExclusiveMode: true,
                bypassSystemVolume: true,
                sessionCategory: AVAudioSession.Category.playback.rawValue
            ),
            alternatives: [],
            performanceImpact: .medium,
            confidence: 0.7
        )
        let validator = BitPerfectValidator(
            audioSession: AVAudioSession.sharedInstance(),
            deviceManager: deviceManager,
            processingAnalyzer: analyzer,
            recommendationEngine: recommendationEngine
        )
        let sourceFormat = AudioFileInfo(
            url: URL(fileURLWithPath: "/music/hires.flac"),
            format: .flac,
            duration: 120,
            bitDepth: 24,
            sampleRate: 96000,
            channels: 2,
            fileSize: 40_000_000
        )

        _ = await validator.getOptimalConfiguration(for: sourceFormat)

        XCTAssertEqual(deviceManager.currentCapabilitiesCallCount, 1)
        XCTAssertEqual(recommendationEngine.recommendedCallCount, 1)
        XCTAssertEqual(recommendationEngine.expectedImprovementDescriptionCallCount, 1)
    }
}

@MainActor
private final class MockDeviceManager: BitPerfectDeviceManaging {
    var capabilities: DeviceCapabilities
    var deviceInfo: DeviceValidationInfo?
    var bitDepthEstimate: Int

    private(set) var currentCapabilitiesCallCount = 0
    private(set) var currentDeviceInfoCallCount = 0
    private var dacCompatibility: [String: DACCompatibilityInfo] = [:]

    init(capabilities: DeviceCapabilities, deviceInfo: DeviceValidationInfo?, bitDepthEstimate: Int) {
        self.capabilities = capabilities
        self.deviceInfo = deviceInfo
        self.bitDepthEstimate = bitDepthEstimate
    }

    func currentCapabilities(using _: AVAudioSession) async -> DeviceCapabilities {
        currentCapabilitiesCallCount += 1
        return capabilities
    }

    func availableDevices(using _: AVAudioSession) async -> [DeviceWithCapabilities] { [] }

    func supportsBitPerfectPlayback(device _: AudioDevice) async -> Bool { true }

    func updateDACCompatibility(_ dacInfo: DACCompatibilityInfo) async {
        dacCompatibility[dacInfo.deviceIdentifier] = dacInfo
    }

    func dacCompatibility(for deviceIdentifier: String) async -> DACCompatibilityInfo? {
        dacCompatibility[deviceIdentifier]
    }

    func clearDACCompatibilityCache() async {
        dacCompatibility.removeAll()
    }

    func currentDeviceInfo(using _: AVAudioSession) async -> DeviceValidationInfo? {
        currentDeviceInfoCallCount += 1
        return deviceInfo
    }

    func estimateOutputBitDepth(for _: AVAudioSession, capabilities _: DeviceCapabilities) -> Int {
        bitDepthEstimate
    }
}

@MainActor
private final class MockProcessingAnalyzer: BitPerfectProcessingAnalyzing {
    var detection: BitPerfectProcessingDetection
    private(set) var detectCallCount = 0

    init(detection: BitPerfectProcessingDetection) {
        self.detection = detection
    }

    func detectProcessing(in _: AVAudioSession) async -> BitPerfectProcessingDetection {
        detectCallCount += 1
        return detection
    }
}

@MainActor
private final class MockRecommendationEngine: BitPerfectRecommendationGenerating {
    let recommendedSettingsResult: BitPerfectSettings
    let alternativesResult: [AlternativeConfiguration]
    let performanceImpactResult: PerformanceImpact
    let confidenceResult: Double

    private(set) var recommendedCallCount = 0
    private(set) var alternativesCallCount = 0
    private(set) var performanceImpactCallCount = 0
    private(set) var validationConfidenceCallCount = 0
    private(set) var expectedImprovementDescriptionCallCount = 0

    init(
        recommendedSettings: BitPerfectSettings,
        alternatives: [AlternativeConfiguration],
        performanceImpact: PerformanceImpact,
        confidence: Double,
    ) {
        recommendedSettingsResult = recommendedSettings
        alternativesResult = alternatives
        performanceImpactResult = performanceImpact
        confidenceResult = confidence
    }

    func recommendedSettings(sourceFormat _: AudioFileInfo, deviceCapabilities _: DeviceCapabilities) -> BitPerfectSettings {
        recommendedCallCount += 1
        return recommendedSettingsResult
    }

    func alternatives(sourceFormat _: AudioFileInfo, deviceCapabilities _: DeviceCapabilities) -> [AlternativeConfiguration] {
        alternativesCallCount += 1
        return alternativesResult
    }

    func conversionAnalysis(sourceFormat _: AudioFileInfo, outputCapabilities _: DeviceCapabilities) -> ConversionAnalysis {
        ConversionAnalysis(
            conversionRequired: false,
            conversionTypes: [],
            qualityImpact: .none,
            performanceImpact: 0,
            alternatives: [],
        )
    }

    func performanceImpact(processingStages _: [AudioProcessingStage], sourceFormat _: AudioFileInfo) -> PerformanceImpact {
        performanceImpactCallCount += 1
        return performanceImpactResult
    }

    func validationConfidence(
        deviceInfo _: DeviceValidationInfo?,
        sessionAnalysis _: AudioSessionAnalysis,
        hasKnownDAC _: Bool,
    ) -> Double {
        validationConfidenceCallCount += 1
        return confidenceResult
    }

    func expectedImprovementDescription(for _: [ConfigurationChange]) -> String {
        expectedImprovementDescriptionCallCount += 1
        return ""
    }
}
