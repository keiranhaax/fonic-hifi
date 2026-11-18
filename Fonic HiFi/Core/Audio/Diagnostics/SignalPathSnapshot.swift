import Foundation

/// Strength of the evidence behind one signal-path value.
public enum SignalPathEvidenceLevel: Sendable, Equatable {
    case measured
    case reported
    case estimated
    case unavailable
}

/// Compact eligibility state used by the signal-path inspector and badge.
public enum SignalPathEligibility: Sendable, Equatable {
    /// Post-load engine evidence and the validator agree that no conversion or
    /// processing is detected. This is eligibility, not physical-output proof.
    case eligible

    /// Post-load engine evidence is available and identifies at least one
    /// blocker.
    case ineligible

    /// No current track, validation, or verifiable post-load engine path, or
    /// an output route that cannot be verified.
    case unavailable
}

/// One format observation in the playback signal path.
public struct SignalPathFormatSnapshot: Sendable, Equatable {
    public let codec: String?
    public let sampleRate: Double?
    public let sampleRateEvidence: SignalPathEvidenceLevel
    public let bitDepth: Int?
    public let bitDepthEvidence: SignalPathEvidenceLevel
    public let channels: Int?
    public let channelEvidence: SignalPathEvidenceLevel

    public init(
        codec: String?,
        sampleRate: Double?,
        sampleRateEvidence: SignalPathEvidenceLevel,
        bitDepth: Int?,
        bitDepthEvidence: SignalPathEvidenceLevel,
        channels: Int?,
        channelEvidence: SignalPathEvidenceLevel
    ) {
        self.codec = codec
        self.sampleRate = sampleRate
        self.sampleRateEvidence = sampleRateEvidence
        self.bitDepth = bitDepth
        self.bitDepthEvidence = bitDepthEvidence
        self.channels = channels
        self.channelEvidence = channelEvidence
    }
}

/// Processing and volume state that can alter samples before output.
public struct SignalPathProcessingSnapshot: Sendable, Equatable {
    public let applicationDSPActive: Bool
    public let engineProcessingActive: Bool?
    public let systemVolume: Float
    public let applicationVolume: Float
    public let stages: [AudioProcessingStage]

    /// The worst grade in the chain; an empty chain is lossless.
    public var worstQuality: StageQuality {
        stages.map(\.quality).max() ?? .lossless
    }

    /// A true bypass requires both application state and measured engine graph
    /// state to report no processing, and no stage graded below lossless.
    public var isBypassed: Bool {
        !applicationDSPActive &&
            engineProcessingActive == false &&
            !stages.contains(where: \.affectsBitPerfect) &&
            worstQuality == .lossless
    }

    public init(
        applicationDSPActive: Bool,
        engineProcessingActive: Bool?,
        systemVolume: Float,
        applicationVolume: Float,
        stages: [AudioProcessingStage]
    ) {
        self.applicationDSPActive = applicationDSPActive
        self.engineProcessingActive = engineProcessingActive
        self.systemVolume = systemVolume
        self.applicationVolume = applicationVolume
        self.stages = stages
    }
}

/// Read-only aggregation of the source, engine, DSP, output, route, and
/// eligibility evidence for the current track.
///
/// The snapshot is composed by the audio facade and published through its
/// existing diagnostics state. Views must not query engine adapters directly.
public struct SignalPathSnapshot: Sendable, Equatable {
    public let source: SignalPathFormatSnapshot
    public let loadedFormat: SignalPathFormatSnapshot?
    public let engineIdentifier: String
    public let engineDisplayName: String
    public let processing: SignalPathProcessingSnapshot
    public let outputFormat: SignalPathFormatSnapshot
    /// Grade of the system output stage. On iOS CoreAudio mixes the app's
    /// output with the system's, and no loopback measurement has proved
    /// sample identity on any route, so this is `high`, never `lossless`.
    public let outputQuality: StageQuality
    /// Session state verified at track start, when the controller negotiated
    /// one. Shown in the diagnostics detail, never in the badge.
    public let outputNegotiation: OutputNegotiationResult?
    /// Samples above full scale counted at the engine output for this track,
    /// from engine evidence. `nil` when the engine is not counting. Overs are
    /// an observation, not a stage: they change no grade or eligibility.
    public let outputOvers: OutputOverSummary?
    public let device: AudioDevice?
    /// The library track the snapshot was measured for, when the producer
    /// knows it. A consumer that vouches for the current track must match it.
    public let trackID: UUID?
    /// One class per output of the graded route.
    public let outputRoutes: [OutputRouteClass]
    public let eligibility: SignalPathEligibility
    /// The verdict is unavailable because of the route alone: the measured
    /// post-load path and everything Fonic sees are clean. False whenever
    /// the verdict is unavailable for lack of engine evidence.
    public let routeCapsEligibility: Bool
    public let mismatchReason: BitPerfectMismatchReason?
    public let validationIssues: [ValidationIssue]
    public let updatedAt: Date

    public init(
        sourceFormat: AudioFileInfo,
        context: BitPerfectEligibilityContext,
        validationResult: BitPerfectValidationResult,
        device: AudioDevice?,
        trackID: UUID? = nil,
        updatedAt: Date = Date()
    ) {
        let engineEvidence = context.engineEvidence
        let loadedEvidence = engineEvidence.flatMap { $0.isTrackLoaded ? $0 : nil }
        let codec = sourceFormat.codec ?? sourceFormat.format.displayName

        source = SignalPathFormatSnapshot(
            codec: codec,
            sampleRate: sourceFormat.sampleRate,
            sampleRateEvidence: .reported,
            bitDepth: Int(sourceFormat.bitDepth),
            bitDepthEvidence: .reported,
            channels: Int(sourceFormat.channels),
            channelEvidence: .reported
        )

        if let loadedEvidence {
            loadedFormat = SignalPathFormatSnapshot(
                codec: codec,
                sampleRate: loadedEvidence.loadedSampleRate,
                sampleRateEvidence: loadedEvidence.loadedSampleRate == nil ? .unavailable : .measured,
                bitDepth: nil,
                bitDepthEvidence: .unavailable,
                channels: loadedEvidence.loadedChannelCount,
                channelEvidence: loadedEvidence.loadedChannelCount == nil ? .unavailable : .measured
            )
        } else {
            loadedFormat = nil
        }

        engineIdentifier = context.engineIdentifier
        engineDisplayName = AudioEngineType(rawValue: context.engineIdentifier)?.displayName
            ?? context.engineIdentifier

        processing = SignalPathProcessingSnapshot(
            applicationDSPActive: context.hasDSP,
            engineProcessingActive: loadedEvidence?.hasEngineProcessing,
            systemVolume: validationResult.systemVolume,
            applicationVolume: validationResult.applicationVolume,
            stages: validationResult.processingStages
        )

        let hasMeasuredRate = loadedEvidence?.engineOutputSampleRate != nil
        let hasMeasuredChannels = loadedEvidence?.engineOutputChannelCount != nil
        // A verified negotiation reports the session's rate and channels; it
        // is not a measurement of the engine graph, so it ranks below one.
        let negotiationReportsFormat = context.negotiation?.isVerified == true
        outputNegotiation = context.negotiation
        outputOvers = loadedEvidence?.outputOvers
        outputQuality = .high
        outputFormat = SignalPathFormatSnapshot(
            codec: "PCM",
            sampleRate: loadedEvidence?.engineOutputSampleRate ?? Double(validationResult.actualSampleRate),
            sampleRateEvidence: hasMeasuredRate ? .measured : (negotiationReportsFormat ? .reported : .estimated),
            bitDepth: validationResult.actualBitDepth,
            bitDepthEvidence: validationResult.actualBitDepthIsEstimated ? .estimated : .measured,
            channels: loadedEvidence?.engineOutputChannelCount ?? validationResult.actualChannels,
            channelEvidence: hasMeasuredChannels ? .measured : (negotiationReportsFormat ? .reported : .estimated)
        )

        self.device = device
        self.trackID = trackID
        outputRoutes = validationResult.outputRoutes
        mismatchReason = validationResult.mismatchReason
        validationIssues = validationResult.validationIssues
        self.updatedAt = updatedAt

        let hasVerifiablePostLoadPath = loadedEvidence != nil &&
            hasMeasuredRate &&
            hasMeasuredChannels &&
            validationResult.measurementEvidence.contains(.actualEngineOutputFormat)

        if !hasVerifiablePostLoadPath {
            eligibility = .unavailable
            routeCapsEligibility = false
        } else if validationResult.isValid, processing.isBypassed {
            eligibility = .eligible
            routeCapsEligibility = false
        } else if validationResult.mismatchReason == .outputRouteUnverifiable,
                  validationResult.softwarePathIsClean,
                  processing.isBypassed {
            // Nothing Fonic can see changes the samples, but the route can.
            // The route ranks first, so the rest of the path is checked here.
            eligibility = .unavailable
            routeCapsEligibility = true
        } else {
            eligibility = .ineligible
            routeCapsEligibility = false
        }
    }
}
