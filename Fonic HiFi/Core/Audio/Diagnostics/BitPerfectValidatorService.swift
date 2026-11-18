//
//  BitPerfectValidatorService.swift
//  Fonic HiFi
//
//  Created by Claude on 5/27/25.
//

import AVFoundation
import Foundation

/// Software state that can change bit-perfect eligibility independently of the
/// source file or hardware route.
public struct BitPerfectEligibilityContext: Sendable, Equatable {
    public let engineIdentifier: String
    public let applicationVolume: Float
    public let playbackRate: Double
    /// Replay Gain is switched on in Settings. A setting, not evidence that
    /// gain is being applied; `replayGainActive` grades eligibility.
    public let replayGainEnabled: Bool
    public let equalizerEnabled: Bool
    /// A crossfade duration is configured. A setting; `crossfadeActive`
    /// grades eligibility.
    public let crossfadeEnabled: Bool

    /// Normalization gain the active chain applies to the current (or
    /// about-to-start) track, in dB, before headroom. An untagged track or a
    /// 0 dB tag leaves the gain node at unity, which is passthrough.
    public let appliedGainDB: Float

    /// The chain's peak limiter is in the signal, amplifying a quiet track.
    public let limiterEngaged: Bool

    /// Headroom the chain applies while it processes, in dB: 0 or negative.
    public let headroomDB: Float

    /// What bounds the applied gain, for the stage wording.
    public let gainLimit: GainStagePlan.Limit

    /// A crossfade transition is rendering right now. A configured crossfade
    /// between transitions leaves the chain untouched.
    public let crossfadeActive: Bool

    /// Session state verified by `OutputNegotiator` for the track that owns
    /// transport. Supplies the session rate and channels when the engine has
    /// not measured its output yet.
    public let negotiation: OutputNegotiationResult?

    /// Measured engine graph evidence, populated once an engine exists. Its
    /// load state and formats distinguish pre-load from post-load validation.
    public let engineEvidence: AudioEngineFormatEvidence?

    public init(
        engineIdentifier: String,
        applicationVolume: Float,
        playbackRate: Double,
        replayGainEnabled: Bool,
        equalizerEnabled: Bool,
        crossfadeEnabled: Bool = false,
        appliedGainDB: Float = 0,
        limiterEngaged: Bool = false,
        headroomDB: Float = 0,
        gainLimit: GainStagePlan.Limit = .none,
        crossfadeActive: Bool = false,
        negotiation: OutputNegotiationResult? = nil,
        engineEvidence: AudioEngineFormatEvidence? = nil
    ) {
        self.engineIdentifier = engineIdentifier
        self.applicationVolume = applicationVolume
        self.playbackRate = playbackRate
        self.replayGainEnabled = replayGainEnabled
        self.equalizerEnabled = equalizerEnabled
        self.crossfadeEnabled = crossfadeEnabled
        self.appliedGainDB = appliedGainDB.isFinite ? appliedGainDB : 0
        self.limiterEngaged = limiterEngaged
        self.headroomDB = headroomDB.isFinite ? min(0, headroomDB) : 0
        self.gainLimit = gainLimit
        self.crossfadeActive = crossfadeActive
        self.negotiation = negotiation
        self.engineEvidence = engineEvidence
    }

    public static let unknown = BitPerfectEligibilityContext(
        engineIdentifier: "unknown",
        applicationVolume: 1,
        playbackRate: 1,
        replayGainEnabled: false,
        equalizerEnabled: false,
        crossfadeEnabled: false
    )

    /// The gain stage changes samples only when the applied gain is not 0 dB.
    public var replayGainActive: Bool {
        abs(appliedGainDB) >= .ulpOfOne
    }

    /// The headroom stage changes samples.
    public var headroomActive: Bool {
        abs(headroomDB) >= .ulpOfOne
    }

    /// Application-side processing that is changing samples right now.
    /// Settings that are on but idle (Replay Gain at 0 dB, a configured
    /// crossfade with no transition rendering, a bypassed limiter) do not
    /// count. The limiter and headroom never engage without another cause;
    /// they are included so the verdict does not rely on that.
    public var hasDSP: Bool {
        playbackRate != 1 || replayGainActive || equalizerEnabled || crossfadeActive
            || limiterEngaged || headroomActive
    }
}

/// The validation calls the audio stack makes: the eligibility check, the
/// current route's devices, and a DAC record lookup.
@MainActor
public protocol BitPerfectValidatorService: AnyObject, Sendable {
    /// Grade the current playback path for the source format.
    func validateBitPerfectPlayback(
        sourceFormat: AudioFileInfo,
        outputDevice: AudioDevice?,
        context: BitPerfectEligibilityContext
    ) async -> BitPerfectValidationResult

    /// The current route's output devices with their estimated capabilities.
    func getAvailableDevicesWithCapabilities() async -> [DeviceWithCapabilities]

    /// A DAC record supplied for the device identifier, if any.
    func getDACCompatibility(for deviceIdentifier: String) async -> DACCompatibilityInfo?
}

// MARK: - Supporting Types

/// Detailed device capabilities for bit-perfect validation
public struct DeviceCapabilities: Sendable, Equatable {
    /// Supported sample rates in Hz
    public let supportedSampleRates: [Int]

    /// Maximum supported bit depth
    public let maxBitDepth: Int

    /// Maximum number of channels
    public let maxChannels: Int

    /// Whether device supports hardware volume control
    public let supportsHardwareVolume: Bool

    /// Whether device bypasses system mixer
    public let bypassesSystemMixer: Bool

    /// Device buffer size capabilities
    public let bufferSizeRange: ClosedRange<Int>

    /// Whether device supports exclusive mode
    public let supportsExclusiveMode: Bool

    public init(
        supportedSampleRates: [Int],
        maxBitDepth: Int,
        maxChannels: Int,
        supportsHardwareVolume: Bool = true,
        bypassesSystemMixer: Bool = false,
        bufferSizeRange: ClosedRange<Int> = 128 ... 8192,
        supportsExclusiveMode: Bool = false,
    ) {
        self.supportedSampleRates = supportedSampleRates
        self.maxBitDepth = maxBitDepth
        self.maxChannels = maxChannels
        self.supportsHardwareVolume = supportsHardwareVolume
        self.bypassesSystemMixer = bypassesSystemMixer
        self.bufferSizeRange = bufferSizeRange
        self.supportsExclusiveMode = supportsExclusiveMode
    }
}

/// Device paired with its capabilities
public struct DeviceWithCapabilities: Sendable {
    public let device: AudioDevice
    public let capabilities: DeviceCapabilities

    public init(device: AudioDevice, capabilities: DeviceCapabilities) {
        self.device = device
        self.capabilities = capabilities
    }
}

/// How a stage treats the samples that pass through it. The chain's grade is
/// its worst stage, so one lossy stage grades the whole path lossy.
public enum StageQuality: String, Sendable, CaseIterable, Comparable {
    /// Bit-transparent: a bypassed node, a 0 dB gain stage, passthrough.
    case lossless
    /// Mathematically lossy but high quality: gain, EQ, sample-rate
    /// conversion, or the shared system mixer.
    case high
    /// A perceptual codec sits in the path, such as a Bluetooth A2DP codec.
    case lossy

    private var severity: Int {
        switch self {
        case .lossless: 0
        case .high: 1
        case .lossy: 2
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.severity < rhs.severity
    }
}

public struct AudioProcessingStage: Sendable, Equatable {
    /// Type of processing
    public let type: ProcessingType

    /// Description of the processing
    public let description: String

    /// Whether this stage affects bit-perfect playback
    public let affectsBitPerfect: Bool

    /// Performance impact (0.0 to 1.0)
    public let performanceImpact: Double

    /// Grade of this stage. Defaults from `affectsBitPerfect`: a stage that
    /// changes samples is `high` unless graded otherwise, one that does not
    /// is `lossless`.
    public let quality: StageQuality

    /// Typed values the view formats and localizes; `type` alone names a
    /// stage without values. The English `description` serves logs and the
    /// detailed report.
    public let detail: AudioProcessingStageDetail?

    public init(
        type: ProcessingType,
        description: String,
        affectsBitPerfect: Bool,
        performanceImpact: Double,
        quality: StageQuality? = nil,
        detail: AudioProcessingStageDetail? = nil
    ) {
        self.type = type
        self.description = description
        self.affectsBitPerfect = affectsBitPerfect
        self.performanceImpact = performanceImpact
        self.quality = quality ?? (affectsBitPerfect ? .high : .lossless)
        self.detail = detail
    }
}

/// The values behind a processing stage, for presentation.
public enum AudioProcessingStageDetail: Sendable, Equatable {
    case replayGain(db: Float, cappedAtTruePeak: Bool)
    case peakLimiter(peakKnown: Bool)
    case headroom(db: Float)
    case playbackRate(Double)
    case sampleRateConversion(fromHz: Double, toHz: Double)
    case channelMixing(from: Int, to: Int)
    case volume(Float)
}

/// Types of audio processing
public enum ProcessingType: String, Sendable {
    case sampleRateConversion = "sample_rate_conversion"
    case bitDepthConversion = "bit_depth_conversion"
    case channelMixing = "channel_mixing"
    case volumeControl = "volume_control"
    case equalization
    case dynamicsProcessing = "dynamics_processing"
    case spatialAudio = "spatial_audio"
    case systemMixer = "system_mixer"
    case movieMode = "movie_mode"
    case voiceProcessing = "voice_processing"
    case spokenAudioMode = "spoken_audio_mode"
    case bluetoothCodec = "bluetooth_codec"
    case replayGain = "replay_gain"
    case peakLimiter = "peak_limiter"
    case headroom
    case crossfade
}

/// The one severity scale for validation issues, mismatch reasons, failure
/// reasons and DAC issues, ordered from the least to the most severe.
public enum LimitationSeverity: String, Sendable, Codable, CaseIterable, Comparable {
    case info
    case warning
    case error
    case critical

    private var rank: Int {
        switch self {
        case .info: 0
        case .warning: 1
        case .error: 2
        case .critical: 3
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// Analysis of current audio session configuration
public struct AudioSessionAnalysis: Sendable {
    /// Whether session is optimally configured
    public let isOptimal: Bool

    /// Current session settings
    public let currentSettings: [String: String]

    /// Identified issues
    public let issues: [SessionIssue]

    /// Recommended improvements
    public let recommendations: [SessionRecommendation]

    public init(
        isOptimal: Bool,
        currentSettings: [String: String],
        issues: [SessionIssue],
        recommendations: [SessionRecommendation],
    ) {
        self.isOptimal = isOptimal
        self.currentSettings = currentSettings
        self.issues = issues
        self.recommendations = recommendations
    }
}

/// Audio session issue
public struct SessionIssue: Sendable {
    public let description: String
    public let impact: String
    public let severity: LimitationSeverity

    public init(description: String, impact: String, severity: LimitationSeverity) {
        self.description = description
        self.impact = impact
        self.severity = severity
    }
}

/// Audio session recommendation
public struct SessionRecommendation: Sendable {
    public let setting: String
    public let recommendation: String
    public let benefit: String

    public init(setting: String, recommendation: String, benefit: String) {
        self.setting = setting
        self.recommendation = recommendation
        self.benefit = benefit
    }
}
