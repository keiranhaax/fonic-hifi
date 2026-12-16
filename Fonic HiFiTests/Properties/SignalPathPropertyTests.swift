import AVFoundation
@testable import Fonic_HiFi
import XCTest

/// Property tests for the signal-path clusters (P-SIG-*): route grading, snapshot attribution
/// and the gain the chain renders.
@MainActor
final class SignalPathPropertyTests: XCTestCase {
    private static let sampleRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
    private static let bitDepths = [16, 24, 32]

    // MARK: - P-SIG-01 route grading

    private struct GradedResultInput {
        var routes: [OutputRouteClass]
        var expectedRate: Int
        var actualRate: Int
        var expectedDepth: Int
        var actualDepth: Int
        var expectedChannels: Int
        var actualChannels: Int
        var deviceSupportsFormat: Bool
        var systemVolume: Float
        var applicationVolume: Float
        var hasAudioProcessing: Bool
        var claimedValid: Bool
        var givenReason: BitPerfectMismatchReason?
    }

    private static let verifiableRoutes = OutputRouteClass.allCases.filter { $0.verification == .softwareVerifiable }

    /// Half the routes are software-verifiable throughout, a quarter add one output that blocks
    /// the route, and the rest are an empty route or any mix, so every verdict is common.
    private static func routes(using generator: inout QueueSeededRandomNumberGenerator) -> [OutputRouteClass] {
        switch Int.random(in: 0 ..< 8, using: &generator) {
        case 0 ... 3:
            return (0 ..< Int.random(in: 1 ... 3, using: &generator)).map { _ in verifiableRoutes.pick(using: &generator) }
        case 4:
            return []
        case 5:
            return (0 ..< Int.random(in: 1 ... 3, using: &generator)).map { _ in OutputRouteClass.allCases.pick(using: &generator) }
        default:
            let blockers = OutputRouteClass.allCases.filter { $0.verification != .softwareVerifiable }
            return (0 ..< Int.random(in: 0 ... 2, using: &generator)).map { _ in verifiableRoutes.pick(using: &generator) }
                + [blockers.pick(using: &generator)]
        }
    }

    private static func gradedResultInput(using generator: inout QueueSeededRandomNumberGenerator) -> GradedResultInput {
        let rate = Int(sampleRates.pick(using: &generator))
        let depth = bitDepths.pick(using: &generator)
        let channels = Int.random(in: 1 ... 2, using: &generator)
        // Mostly clean software paths, so the route is the deciding input in most cases.
        let clean = Int.random(in: 0 ..< 3, using: &generator) != 0
        return GradedResultInput(
            routes: routes(using: &generator),
            expectedRate: rate,
            actualRate: clean ? rate : Int(sampleRates.pick(using: &generator)),
            expectedDepth: depth,
            actualDepth: clean ? depth : bitDepths.pick(using: &generator),
            expectedChannels: channels,
            actualChannels: clean ? channels : Int.random(in: 1 ... 2, using: &generator),
            deviceSupportsFormat: clean || Bool.random(using: &generator),
            systemVolume: clean || Bool.random(using: &generator) ? 1 : 0.5,
            applicationVolume: clean || Bool.random(using: &generator) ? 1 : 0.5,
            hasAudioProcessing: !clean && Bool.random(using: &generator),
            claimedValid: Int.random(in: 0 ..< 8, using: &generator) != 0,
            givenReason: Int.random(in: 0 ..< 8, using: &generator) == 0
                ? BitPerfectMismatchReason.allCases.pick(using: &generator)
                : nil
        )
    }

    /// P-SIG-01: the route grades first and fails closed. A result is eligible only when every
    /// output of a non-empty route is software-verifiable and the rest of the path is clean, and
    /// any other route names its own reason whatever the formats, volumes and processing say.
    func testRouteGradingFailsClosedAndTheRouteReasonRanksFirst() async {
        let rates = PropertyHitRates(["eligibleResult", "blockedRoute", "verifiableRouteDirtyPath"], relaxed: ["verifiableRouteDirtyPath": 0.1])
        await forAll({ generator in Self.gradedResultInput(using: &generator) }, { input in
            rates.beginCase()
            let result = BitPerfectValidationResult(
                isValid: input.claimedValid,
                expectedSampleRate: input.expectedRate,
                actualSampleRate: input.actualRate,
                expectedBitDepth: input.expectedDepth,
                actualBitDepth: input.actualDepth,
                expectedChannels: input.expectedChannels,
                actualChannels: input.actualChannels,
                mismatchReason: input.givenReason,
                deviceSupportsFormat: input.deviceSupportsFormat,
                outputRoutes: input.routes,
                hasAudioProcessing: input.hasAudioProcessing,
                systemVolume: input.systemVolume,
                applicationVolume: input.applicationVolume
            )
            let verification = input.routes.verification
            rates.hit("eligibleResult", when: result.isValid)
            rates.hit("verifiableRouteDirtyPath", when: verification == .softwareVerifiable && !result.softwarePathIsClean)
            if verification != .softwareVerifiable {
                rates.hit("blockedRoute")
                try require(!result.isValid, "a \(verification) route graded eligible")
                try require(
                    result.mismatchReason == verification.mismatchReason,
                    "route reason did not rank first: \(String(describing: result.mismatchReason))"
                )
            }
            if result.isValid {
                try require(!input.routes.isEmpty && verification == .softwareVerifiable, "eligible without a verifiable route")
                try require(result.softwarePathIsClean, "eligible with a conversion, volume or processing stage")
            }
            if verification == .softwareVerifiable, result.softwarePathIsClean, input.claimedValid, input.givenReason == nil {
                try require(result.isValid, "a verifiable route with a clean path was refused")
            }
        })
        rates.assertReached()
    }

    /// P-SIG-01: a route is only as verifiable as its worst output, whatever the order of its
    /// outputs, and an extra output never makes it more verifiable. A route with no output
    /// cannot be verified.
    func testRouteVerificationIsTheWorstOutputRegardlessOfOrder() async {
        let rates = PropertyHitRates(["emptyRoute", "mixedRoute", "allVerifiable"], minimumShare: 0.1)
        await forAll({ generator in
            (Self.routes(using: &generator), OutputRouteClass.allCases.pick(using: &generator), generator.next())
        }, { routes, extra, shuffleSeed in
            let verification = routes.verification
            rates.beginCase()
            rates.hit("emptyRoute", when: routes.isEmpty)
            rates.hit("mixedRoute", when: Set(routes.map(\.verification)).count > 1)
            rates.hit("allVerifiable", when: !routes.isEmpty && verification == .softwareVerifiable)
            try require(
                verification == (routes.map(\.verification).max() ?? .unverifiable),
                "verification is not the worst output of \(routes)"
            )
            var shuffleGenerator = QueueSeededRandomNumberGenerator(seed: shuffleSeed)
            try require(routes.shuffled(using: &shuffleGenerator).verification == verification, "verification depends on order")
            try require((routes + [extra]).verification >= verification || routes.isEmpty, "an extra output improved the route")
            if routes.isEmpty {
                try require(verification == .unverifiable, "an empty route was verifiable")
            }
        })
        rates.assertReached()
    }

    private struct MeasuredFormatInput {
        var sourceRate: Double
        var outputRate: Double
        var sourceChannels: Int
        var outputChannels: Int
        var depth: Int
        var tableRates: [Int]
        var maxChannels: Int
        var maxBitDepth: Int
    }

    private static func measuredFormatInput(using generator: inout QueueSeededRandomNumberGenerator) -> MeasuredFormatInput {
        let sourceRate = sampleRates.pick(using: &generator)
        let observed = Int.random(in: 0 ..< 5, using: &generator) < 3
        let channels = Int.random(in: 1 ... 2, using: &generator)
        return MeasuredFormatInput(
            sourceRate: sourceRate,
            outputRate: observed ? sourceRate : sampleRates.filter { $0 != sourceRate }.pick(using: &generator),
            sourceChannels: channels,
            outputChannels: Int.random(in: 0 ..< 4, using: &generator) != 0 ? channels : 3 - channels,
            depth: bitDepths.pick(using: &generator),
            tableRates: sampleRates.filter { _ in Int.random(in: 0 ..< 5, using: &generator) < 2 }.map(Int.init),
            maxChannels: Int.random(in: 1 ... 2, using: &generator),
            maxBitDepth: bitDepths.pick(using: &generator)
        )
    }

    /// P-SIG-01: the capability table is an estimate that may only narrow what is not observed.
    /// An output measured at the source rate and channel count cannot be vetoed by the table
    /// (bit depth is never reported, so the estimate still applies there), and an output that
    /// was not observed at the source format needs the table to list it.
    func testMeasuredOutputOverridesTheEstimatedCapabilityTable() async {
        let rates = PropertyHitRates(["observedFormat", "observedButUnlisted", "unobservedUnlisted", "depthAboveEstimate"])
        await forAll({ generator in Self.measuredFormatInput(using: &generator) }, { input in
            rates.beginCase()
            let engine = BitPerfectValidationEngine(
                deviceManager: SignalPathDeviceManager(
                    capabilities: DeviceCapabilities(
                        supportedSampleRates: input.tableRates,
                        maxBitDepth: input.maxBitDepth,
                        maxChannels: input.maxChannels
                    ),
                    bitDepthEstimate: input.maxBitDepth
                ),
                processingAnalyzer: SignalPathProcessingAnalyzer(),
                recommendationEngine: SignalPathRecommendationEngine()
            )
            let source = AudioFileInfo(
                url: URL(fileURLWithPath: "/synthetic/property.flac"),
                format: .flac,
                duration: 1,
                bitDepth: UInt16(input.depth),
                sampleRate: input.sourceRate,
                channels: UInt8(input.sourceChannels),
                fileSize: 1
            )
            let evidence = AudioEngineFormatEvidence(
                isTrackLoaded: true,
                loadedSampleRate: input.sourceRate,
                loadedChannelCount: input.sourceChannels,
                engineOutputSampleRate: input.outputRate,
                engineOutputChannelCount: input.outputChannels,
                hasEngineProcessing: false
            )
            let context = BitPerfectEligibilityContext(
                engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
                applicationVolume: 1,
                playbackRate: 1,
                replayGainEnabled: false,
                equalizerEnabled: false,
                engineEvidence: evidence
            )

            let result = await engine.validate(session: AVAudioSession.sharedInstance(), sourceFormat: source, context: context)

            let rateObserved = input.outputRate == input.sourceRate
            let channelsObserved = input.outputChannels == input.sourceChannels
            let depthFits = input.depth <= input.maxBitDepth
            rates.hit("depthAboveEstimate", when: !depthFits)
            if rateObserved, channelsObserved, depthFits {
                rates.hit("observedFormat")
                rates.hit("observedButUnlisted", when: !input.tableRates.contains(Int(input.sourceRate)))
                try require(result.deviceSupportsFormat, "the capability table vetoed an observed output format")
                try require(result.mismatchReason != .deviceNotCapable, "device-not-capable for an observed output format")
            }
            if !rateObserved, !input.tableRates.contains(Int(input.sourceRate)) {
                rates.hit("unobservedUnlisted")
                try require(!result.deviceSupportsFormat, "an unobserved rate absent from the table was supported")
            }
            if !depthFits {
                try require(!result.deviceSupportsFormat, "a bit depth above the estimate was supported")
            }
        })
        rates.assertReached()
    }

    // MARK: - P-SIG-02 attribution to the current track

    private enum SnapshotOwner: CaseIterable {
        case currentTrack
        case otherTrack
        case unknown
    }

    private struct ReadoutInput {
        var trackID: UUID
        var catalogRate: Double
        var catalogDepth: Int
        var catalogFormat: String
        var isLossless: Bool
        var owner: SnapshotOwner
        var otherTrackID: UUID
        var sourceRate: Double
        var sourceDepth: Int
        var sourceCodec: String
        var outputRate: Double?
        var hasOutputEvidence: Bool
        var routeVerifiable: Bool
        var hasProcessing: Bool
    }

    /// A quarter of the inputs are fully random. The rest describe a path that meets the grade
    /// (the track's own snapshot, measured at the source rate, on a verifiable route, with no
    /// processing) with at most one of those conditions broken, so each cause is tested alone.
    private static func readoutInput(using generator: inout QueueSeededRandomNumberGenerator) -> ReadoutInput {
        var input = randomReadoutInput(using: &generator)
        guard Int.random(in: 0 ..< 4, using: &generator) != 0 else { return input }
        input.owner = .currentTrack
        input.outputRate = input.sourceRate
        input.hasOutputEvidence = true
        input.routeVerifiable = true
        input.hasProcessing = false
        input.sourceCodec = ["FLAC", "WAV"].pick(using: &generator)
        input.catalogRate = [0, input.sourceRate].pick(using: &generator)
        switch Int.random(in: 0 ..< 11, using: &generator) {
        case 0: input.owner = .otherTrack
        case 1: input.owner = .unknown
        case 2: input.outputRate = nil
        case 3: input.outputRate = sampleRates.filter { $0 != input.sourceRate }.pick(using: &generator)
        case 4: input.hasOutputEvidence = false
        case 5: input.routeVerifiable = false
        case 6: input.hasProcessing = true
        case 7: input.sourceCodec = "MP3"
        case 8: input.catalogRate = sampleRates.filter { $0 != input.sourceRate }.pick(using: &generator)
        default: break
        }
        return input
    }

    private static func randomReadoutInput(using generator: inout QueueSeededRandomNumberGenerator) -> ReadoutInput {
        let sourceRate = sampleRates.pick(using: &generator)
        return ReadoutInput(
            trackID: UUID.random(using: &generator),
            catalogRate: ([0] + sampleRates).pick(using: &generator),
            catalogDepth: ([0] + bitDepths).pick(using: &generator),
            catalogFormat: ["FLAC", "WAV", "ALAC", "", "Unknown", "Lossless"].pick(using: &generator),
            isLossless: Bool.random(using: &generator),
            owner: SnapshotOwner.allCases.pick(using: &generator),
            otherTrackID: UUID.random(using: &generator),
            sourceRate: sourceRate,
            sourceDepth: bitDepths.pick(using: &generator),
            sourceCodec: ["FLAC", "WAV", "MP3"].pick(using: &generator),
            outputRate: [nil, sourceRate, 48_000].pick(using: &generator),
            hasOutputEvidence: Int.random(in: 0 ..< 4, using: &generator) != 0,
            routeVerifiable: Int.random(in: 0 ..< 4, using: &generator) != 0,
            hasProcessing: Int.random(in: 0 ..< 4, using: &generator) == 0
        )
    }

    private static func readout(for input: ReadoutInput) -> (track: PlayableTrackSnapshot, snapshot: SignalPathSnapshot, readout: TechnicalReadout) {
        let track = PlayableTrackSnapshot(
            id: input.trackID,
            resolvedURL: URL(fileURLWithPath: "/synthetic/current.flac"),
            title: "Current",
            artist: "Artist",
            album: "Album",
            audioFormat: input.catalogFormat,
            duration: 1,
            sampleRate: input.catalogRate,
            bitDepth: input.catalogDepth,
            isLossless: input.isLossless
        )
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: input.sourceRate,
            loadedChannelCount: 2,
            engineOutputSampleRate: input.outputRate,
            engineOutputChannelCount: 2,
            hasEngineProcessing: input.hasProcessing
        )
        let source = AudioFileInfo(
            url: URL(fileURLWithPath: "/synthetic/source.flac"),
            format: .flac,
            duration: 1,
            bitDepth: UInt16(input.sourceDepth),
            sampleRate: input.sourceRate,
            channels: 2,
            fileSize: 1,
            codec: input.sourceCodec
        )
        let context = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: 1,
            playbackRate: 1,
            replayGainEnabled: false,
            equalizerEnabled: false,
            engineEvidence: evidence
        )
        let result = BitPerfectValidationResult(
            isValid: true,
            measurementEvidence: input.hasOutputEvidence ? [.sourceFormat, .actualEngineOutputFormat] : [.sourceFormat],
            expectedSampleRate: Int(input.sourceRate),
            actualSampleRate: Int(input.outputRate ?? input.sourceRate),
            expectedBitDepth: input.sourceDepth,
            actualBitDepth: input.sourceDepth,
            outputRoutes: [input.routeVerifiable ? .usbAudio : .builtIn],
            hasAudioProcessing: input.hasProcessing
        )
        let owner: UUID? = switch input.owner {
        case .currentTrack: input.trackID
        case .otherTrack: input.otherTrackID
        case .unknown: nil
        }
        let snapshot = SignalPathSnapshot(
            sourceFormat: source,
            context: context,
            validationResult: result,
            device: nil,
            trackID: owner
        )
        return (track, snapshot, TechnicalReadout(currentTrack: track, signalPath: snapshot))
    }

    /// P-SIG-02: a signal-path snapshot describes only the track it was measured for. A readout
    /// built from a snapshot that names another track equals the readout built without any
    /// snapshot, and a snapshot with no track never vouches for playback.
    func testReadoutNeverTakesAnythingFromAnotherTracksSnapshot() async {
        let rates = PropertyHitRates(["otherTrackSnapshot", "unattributedSnapshot", "ownSnapshot"], minimumShare: 0.1)
        await forAll({ generator in Self.readoutInput(using: &generator) }, { input in
            let built = Self.readout(for: input)
            rates.beginCase()
            rates.hit("otherTrackSnapshot", when: input.owner == .otherTrack)
            rates.hit("unattributedSnapshot", when: input.owner == .unknown)
            rates.hit("ownSnapshot", when: input.owner == .currentTrack)
            switch input.owner {
            case .otherTrack:
                try require(
                    built.readout == TechnicalReadout(currentTrack: built.track, signalPath: nil),
                    "another track's snapshot changed the readout"
                )
            case .unknown:
                try require(!built.readout.pathIsLosslessAtSourceRate, "an unattributed snapshot vouched for playback")
            case .currentTrack:
                break
            }
        })
        rates.assertReached()
    }

    /// P-SIG-02: the Lossless pill describes playback only when the snapshot belongs to the
    /// track on screen, grades eligible, and its output was measured at the rate the readout
    /// shows; each of those conditions is also enough on its own to keep the pill honest, so a
    /// path that meets all of them is not refused.
    func testLosslessPillNeedsAnEligiblePathMeasuredAtTheSourceRate() async {
        let rates = PropertyHitRates(["vouched", "refused"], minimumShare: 0.15)
        await forAll({ generator in Self.readoutInput(using: &generator) }, { input in
            let built = Self.readout(for: input)
            rates.beginCase()
            let measuredAtReadoutRate = built.snapshot.outputFormat.sampleRateEvidence == .measured
                && built.snapshot.outputFormat.sampleRate == built.readout.sampleRate
            let vouches = built.snapshot.trackID == built.track.id
                && built.snapshot.eligibility == .eligible
                && measuredAtReadoutRate
            let catalogAgrees = input.catalogRate <= 0 || input.catalogRate == built.readout.sampleRate

            rates.hit("vouched", when: built.readout.pathIsLosslessAtSourceRate)
            rates.hit("refused", when: !built.readout.pathIsLosslessAtSourceRate)
            if vouches, let measured = built.snapshot.outputFormat.sampleRate {
                try require(
                    !TechnicalReadout.pathIsLossless(built.snapshot, trackID: built.track.id, atSourceRate: measured * 2),
                    "eligible output vouched for a different source rate"
                )
            }
            if built.readout.pathIsLosslessAtSourceRate {
                try require(vouches, "the pill vouched for a path that does not meet the grade")
            }
            if vouches, catalogAgrees {
                try require(built.readout.pathIsLosslessAtSourceRate, "a path that meets the grade was refused")
            }
            if built.readout.losslessTier?.describesPlayback == true {
                try require(built.readout.pathIsLosslessAtSourceRate && built.readout.isLossless, "a tier described playback without a lossless path")
            }
        })
        rates.assertReached()
    }

    // MARK: - P-SIG-03 the DSP label

    private enum EngineEvidenceKind: CaseIterable, CustomStringConvertible {
        case missing
        case noTrackLoaded
        case bypassing
        case processing

        var description: String {
            switch self {
            case .missing: "no engine evidence"
            case .noTrackLoaded: "engine with no track loaded"
            case .bypassing: "measured bypass"
            case .processing: "measured processing"
            }
        }
    }

    private struct DSPLabelInput: CustomStringConvertible {
        var engine: EngineEvidenceKind
        var equalizerEnabled: Bool
        var systemVolume: Float
        var applicationVolume: Float
        var routeCodec: Bool
        var systemMixer: Bool

        var description: String {
            "\(engine), equalizer \(equalizerEnabled), system volume \(systemVolume), app volume \(applicationVolume), "
                + "route codec \(routeCodec), system mixer \(systemMixer)"
        }
    }

    private static func dspLabelInput(using generator: inout QueueSeededRandomNumberGenerator) -> DSPLabelInput {
        DSPLabelInput(
            engine: EngineEvidenceKind.allCases.pick(using: &generator),
            equalizerEnabled: Int.random(in: 0 ..< 4, using: &generator) == 0,
            systemVolume: [Float(1), 1, 0, Float.random(in: 0 ... 1, using: &generator)].pick(using: &generator),
            applicationVolume: [Float(1), 1, Float.random(in: 0 ... 1, using: &generator)].pick(using: &generator),
            routeCodec: Bool.random(using: &generator),
            systemMixer: Bool.random(using: &generator)
        )
    }

    /// The DSP node of a snapshot built from `input`, through the real snapshot and timeline.
    private static func dspNode(for input: DSPLabelInput) throws -> SignalPathTimelineNode {
        func loaded(processing: Bool) -> AudioEngineFormatEvidence {
            AudioEngineFormatEvidence(
                isTrackLoaded: true,
                loadedSampleRate: 96_000,
                loadedChannelCount: 2,
                engineOutputSampleRate: 96_000,
                engineOutputChannelCount: 2,
                hasEngineProcessing: processing
            )
        }
        let evidence: AudioEngineFormatEvidence? = switch input.engine {
        case .missing: nil
        case .noTrackLoaded: AudioEngineFormatEvidence(
                isTrackLoaded: false,
                loadedSampleRate: nil,
                loadedChannelCount: nil,
                engineOutputSampleRate: nil,
                engineOutputChannelCount: nil,
                hasEngineProcessing: false
            )
        case .bypassing: loaded(processing: false)
        case .processing: loaded(processing: true)
        }
        var stages: [AudioProcessingStage] = []
        if input.systemVolume < 1 {
            stages.append(AudioProcessingStage(
                type: .volumeControl, description: "Digital volume scaling", affectsBitPerfect: true, performanceImpact: 0.1
            ))
        }
        if input.routeCodec {
            stages.append(AudioProcessingStage(
                type: .bluetoothCodec, description: "Bluetooth codec", affectsBitPerfect: true, performanceImpact: 0.2, quality: .lossy
            ))
        }
        if input.systemMixer {
            stages.append(AudioProcessingStage(
                type: .systemMixer, description: "System mixer", affectsBitPerfect: false, performanceImpact: 0.05
            ))
        }
        let source = AudioFileInfo(
            url: URL(fileURLWithPath: "/synthetic/dsp-label.flac"),
            format: .flac,
            duration: 1,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1,
            codec: "FLAC"
        )
        let context = BitPerfectEligibilityContext(
            engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
            applicationVolume: input.applicationVolume,
            playbackRate: 1,
            replayGainEnabled: false,
            equalizerEnabled: input.equalizerEnabled,
            engineEvidence: evidence
        )
        let result = BitPerfectValidationResult(
            isValid: true,
            measurementEvidence: [.sourceFormat, .actualEngineOutputFormat],
            expectedSampleRate: 96_000,
            actualSampleRate: 96_000,
            expectedBitDepth: 24,
            actualBitDepth: 24,
            outputRoutes: [input.routeCodec ? .bluetooth : .usbAudio],
            hasAudioProcessing: !stages.isEmpty,
            processingStages: stages,
            systemVolume: input.systemVolume,
            applicationVolume: input.applicationVolume
        )
        let snapshot = SignalPathSnapshot(sourceFormat: source, context: context, validationResult: result, device: nil)
        guard let node = SignalPathTimelineModel(snapshot: snapshot).nodes.first(where: { $0.kind == .dsp }) else {
            throw PropertyViolation(description: "the timeline has no DSP node")
        }
        return node
    }

    /// P-SIG-03: the DSP label is Fonic's own state and the engine's measured graph, nothing else.
    /// It reads Active when the application applies DSP or the measured graph processes, Bypassed
    /// when the graph was measured and neither does, and Unverified when the engine has not
    /// measured one. System volume, the application volume, the route codec and the system mixer
    /// each have a row of their own and never move it: the same Fonic and engine state with every
    /// one of them removed carries the same label and evidence level. Volume is listed once, and
    /// every other stage keeps its own row.
    func testTheDSPLabelDependsOnlyOnFonicsDSPAndTheMeasuredGraph() async {
        let rates = PropertyHitRates(
            ["active", "bypassed", "unverified", "volumeBelowUnity", "routeCodec"],
            minimumShare: 0.15
        )
        await forAll(cases: 150, { generator in Self.dspLabelInput(using: &generator) }, { input in
            let node = try Self.dspNode(for: input)
            let engineMeasured = input.engine == .bypassing || input.engine == .processing
            let expected = if input.equalizerEnabled || input.engine == .processing {
                "Active"
            } else if input.engine == .bypassing {
                "Bypassed"
            } else {
                "Unverified"
            }
            let row = node.evidence.first { $0.id == "processing" }
            try require(row?.value == expected, "the label is \(String(describing: row?.value)), expected \(expected)")
            let expectedLevel: SignalPathEvidenceLevel = engineMeasured ? .measured : .unavailable
            try require(row?.level == expectedLevel, "the label's evidence level is \(String(describing: row?.level))")
            try require(node.summary.hasPrefix("\(expected) · "), "the node summary does not start with \(expected): \(node.summary)")

            var plain = input
            plain.systemVolume = 1
            plain.applicationVolume = 1
            plain.routeCodec = false
            plain.systemMixer = false
            let plainRow = try Self.dspNode(for: plain).evidence.first { $0.id == "processing" }
            try require(plainRow == row, "volume or the route changed the label from \(String(describing: plainRow)) to \(String(describing: row))")

            let volumeRows = node.evidence.filter { $0.id == "volume" }.count
            try require(volumeRows == 1, "volume is listed \(volumeRows) times")
            let otherStages = (input.routeCodec ? 1 : 0) + (input.systemMixer ? 1 : 0)
            try require(node.evidence.count == 2 + otherStages, "\(node.evidence.count) rows for \(otherStages) route and mixer stages")

            rates.beginCase()
            rates.hit("active", when: expected == "Active")
            rates.hit("bypassed", when: expected == "Bypassed")
            rates.hit("unverified", when: expected == "Unverified")
            rates.hit("volumeBelowUnity", when: input.systemVolume < 1)
            rates.hit("routeCodec", when: input.routeCodec)
        })
        rates.assertReached()
    }

    // MARK: - P-SIG-04 gain graded at the rendered gain

    private struct GainGradingInput {
        var requestedDB: Float
        var truePeak: Float?
        var context: GainStagePolicy.Context
    }

    /// Half the contexts can boost (Raise Quiet Tracks on, an engine with a limiter, at most two
    /// channels), so both a refused boost and a rendered one are common.
    private static func gainGradingInput(using generator: inout QueueSeededRandomNumberGenerator) -> GainGradingInput {
        let canBoost = Bool.random(using: &generator)
        return GainGradingInput(
            requestedDB: Float.random(in: -6 ... 20, using: &generator),
            truePeak: Bool.random(using: &generator) ? Float.random(in: -12 ... 3, using: &generator) : nil,
            context: GainStagePolicy.Context(
                positiveGainEnabled: canBoost || Bool.random(using: &generator),
                engineSupportsBoost: canBoost || Bool.random(using: &generator),
                channelCount: canBoost ? [nil, 1, 2].pick(using: &generator) : [nil, 1, 2, 6].pick(using: &generator),
                headroomEnabled: Bool.random(using: &generator),
                equalizerEnabled: Bool.random(using: &generator),
                playbackRate: [1, 1, 0.75, 1.25].pick(using: &generator)
            )
        )
    }

    /// P-SIG-04: eligibility is graded on the gain the chain renders, not on the request. A
    /// positive request that cannot be boosted (Raise Quiet Tracks off, an engine without a
    /// limiter, or more than two channels) renders at unity, so it produces no gain or limiter
    /// stage, and a stage is reported exactly when the plan changes samples.
    func testPositiveGainThatCannotBeBoostedGradesAtUnity() async {
        let rates = PropertyHitRates(["boostRefused", "boostRendered", "limiterEngaged"], minimumShare: 0.1)
        await forAll({ generator in Self.gainGradingInput(using: &generator) }, { input in
            rates.beginCase()
            let plan = GainStagePolicy.plan(requestedDB: input.requestedDB, truePeakDBTP: input.truePeak, context: input.context)
            let context = BitPerfectEligibilityContext(
                engineIdentifier: AudioEngineType.avAudioEngine.rawValue,
                applicationVolume: 1,
                playbackRate: input.context.playbackRate,
                replayGainEnabled: true,
                equalizerEnabled: input.context.equalizerEnabled,
                appliedGainDB: plan.appliedDB,
                limiterEngaged: plan.limiterEngaged,
                headroomDB: plan.headroomDB,
                gainLimit: plan.limit
            )
            let stages = BitPerfectValidationEngine.applicationProcessingStages(for: context)
            let cannotBoost = !input.context.positiveGainEnabled
                || !input.context.engineSupportsBoost
                || (input.context.channelCount ?? 0) > GainStagePolicy.maximumBoostChannelCount

            rates.hit("limiterEngaged", when: plan.limiterEngaged)
            rates.hit("boostRendered", when: plan.appliedDB > 0)
            if input.requestedDB > 0, cannotBoost {
                rates.hit("boostRefused")
                try require(plan.appliedDB == 0, "a positive request that cannot be boosted applied \(plan.appliedDB) dB")
                try require(!plan.limiterEngaged, "the limiter engaged for a request that cannot be boosted")
                try require(!stages.contains { $0.type == .replayGain }, "a gain stage was graded for a unity render")
                try require(!stages.contains { $0.type == .peakLimiter }, "a limiter stage was graded for a unity render")
            }
            try require(
                stages.contains { $0.type == .replayGain } == (abs(plan.appliedDB) >= .ulpOfOne),
                "the gain stage disagrees with the applied gain \(plan.appliedDB) dB"
            )
            try require(
                stages.contains { $0.type == .peakLimiter } == plan.limiterEngaged,
                "the limiter stage disagrees with the plan"
            )
        })
        rates.assertReached()
    }
}

@MainActor
private final class SignalPathDeviceManager: BitPerfectDeviceManaging {
    private let capabilities: DeviceCapabilities
    private let bitDepthEstimate: Int

    init(capabilities: DeviceCapabilities, bitDepthEstimate: Int) {
        self.capabilities = capabilities
        self.bitDepthEstimate = bitDepthEstimate
    }

    func currentCapabilities(using _: AVAudioSession) async -> DeviceCapabilities { capabilities }

    func availableDevices(using _: AVAudioSession) async -> [DeviceWithCapabilities] { [] }

    func dacCompatibility(for _: String) async -> DACCompatibilityInfo? { nil }

    func currentDeviceInfo(using _: AVAudioSession) async -> DeviceValidationInfo? { nil }

    func estimateOutputBitDepth(for _: AVAudioSession, capabilities _: DeviceCapabilities) -> Int { bitDepthEstimate }
}

@MainActor
private final class SignalPathProcessingAnalyzer: BitPerfectProcessingAnalyzing {
    func detectProcessing(in _: AVAudioSession) async -> BitPerfectProcessingDetection {
        BitPerfectProcessingDetection(hasProcessing: false, stages: [], outputRoutes: [.usbAudio])
    }
}

@MainActor
private final class SignalPathRecommendationEngine: BitPerfectRecommendationGenerating {
    func validationConfidence(
        deviceInfo _: DeviceValidationInfo?,
        sessionAnalysis _: AudioSessionAnalysis,
        hasKnownDAC _: Bool
    ) -> Double {
        1
    }
}
