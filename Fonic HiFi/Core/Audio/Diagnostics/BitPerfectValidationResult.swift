//
//  BitPerfectValidationResult.swift
//  Fonic HiFi
//
//  Created by Claude on 5/27/25.
//

import Foundation

/// Claim strength supported by the evidence attached to an assessment.
public enum BitPerfectClaimLevel: String, Sendable, Equatable {
    case ineligible
    case eligible
    case measured
}

/// Evidence required before eligibility may be upgraded to a measured
/// bit-perfect claim on the intended physical output.
public enum BitPerfectMeasurementEvidence: String, Sendable, CaseIterable, Hashable {
    case sourceFormat
    case actualEngineOutputFormat
    case activePhysicalRoute
    case unitySystemAndApplicationVolume
    case noSampleRateBitDepthOrChannelConversion
    case allDSPStagesBypassed
    case physicalOutputBitComparison
}

/// Comprehensive result of bit-perfect eligibility analysis.
public struct BitPerfectValidationResult: Sendable, Equatable {
    // MARK: - Core Validation Results

    /// Whether the observed software configuration is eligible. This is not
    /// proof of the bits emitted by the physical output.
    public let isValid: Bool

    /// Measurement evidence captured for the intended physical output.
    public let measurementEvidence: Set<BitPerfectMeasurementEvidence>

    /// Overall validation confidence (0.0 to 1.0)
    public let confidence: Double

    /// Timestamp when validation was performed
    public let timestamp: Date

    // MARK: - Sample Rate Validation

    /// Expected source sample rate in Hz
    public let expectedSampleRate: Int

    /// Actual output sample rate in Hz
    public let actualSampleRate: Int

    /// Whether sample rates match exactly
    public let sampleRateMatches: Bool

    // MARK: - Bit Depth Validation

    /// Expected source bit depth
    public let expectedBitDepth: Int

    /// Reported or estimated output bit depth
    public let actualBitDepth: Int

    /// Whether the output word length can preserve the source without truncation
    public let bitDepthMatches: Bool

    /// Whether `actualBitDepth` was inferred rather than reported by the output path
    public let actualBitDepthIsEstimated: Bool

    // MARK: - Channel Configuration

    /// Expected source channel count
    public let expectedChannels: Int

    /// Actual output channel count
    public let actualChannels: Int

    /// Whether channel counts match exactly
    public let channelCountMatches: Bool

    // MARK: - Validation Issues

    /// Primary reason for validation failure (if any)
    public let mismatchReason: BitPerfectMismatchReason?

    /// All detected validation issues
    public let validationIssues: [ValidationIssue]

    /// Warnings that don't prevent bit-perfect but may affect quality
    public let warnings: [ValidationWarning]

    // MARK: - Device Information

    /// Information about the output device used for validation
    public let deviceInfo: DeviceValidationInfo?

    /// Whether the device supports the required format natively
    public let deviceSupportsFormat: Bool

    /// Whether device format support was inferred from route type or cached metadata
    public let deviceCapabilitiesAreEstimated: Bool

    /// One class per output of the route that was graded. Empty when no
    /// route was graded.
    public let outputRoutes: [OutputRouteClass]

    // MARK: - Processing Chain Analysis

    /// Whether any audio processing is detected in the chain
    public let hasAudioProcessing: Bool

    /// Detected processing stages that affect bit-perfect playback
    public let processingStages: [AudioProcessingStage]

    /// System volume level (affects bit-perfect if not 100%)
    public let systemVolume: Float

    /// Application volume level
    public let applicationVolume: Float

    // MARK: - Recommendations

    /// Recommended settings to achieve or improve bit-perfect playback
    public let recommendedSettings: BitPerfectSettings

    /// Alternative configurations if bit-perfect is not possible
    public let alternatives: [AlternativeConfiguration]

    /// Performance impact assessment
    public let performanceImpact: PerformanceImpact

    // MARK: - Initialization

    public init(
        isValid: Bool,
        measurementEvidence: Set<BitPerfectMeasurementEvidence> = [],
        confidence: Double = 1.0,
        timestamp: Date = Date(),
        expectedSampleRate: Int,
        actualSampleRate: Int,
        expectedBitDepth: Int,
        actualBitDepth: Int,
        actualBitDepthIsEstimated: Bool = false,
        expectedChannels: Int = 2,
        actualChannels: Int = 2,
        mismatchReason: BitPerfectMismatchReason? = nil,
        validationIssues: [ValidationIssue] = [],
        warnings: [ValidationWarning] = [],
        deviceInfo: DeviceValidationInfo? = nil,
        deviceSupportsFormat: Bool = true,
        deviceCapabilitiesAreEstimated: Bool = false,
        outputRoutes: [OutputRouteClass] = [],
        hasAudioProcessing: Bool = false,
        processingStages: [AudioProcessingStage] = [],
        systemVolume: Float = 1.0,
        applicationVolume: Float = 1.0,
        recommendedSettings: BitPerfectSettings = BitPerfectSettings(),
        alternatives: [AlternativeConfiguration] = [],
        performanceImpact: PerformanceImpact = .low,
    ) {
        let sampleRateMatches = expectedSampleRate == actualSampleRate
        let bitDepthMatches = expectedBitDepth <= actualBitDepth
        let channelCountMatches = expectedChannels == actualChannels
        let inferredMismatchReason: BitPerfectMismatchReason? = if !sampleRateMatches {
            .sampleRateMismatch
        } else if !bitDepthMatches {
            .bitDepthMismatch
        } else if !channelCountMatches {
            .channelCountMismatch
        } else if !deviceSupportsFormat {
            .deviceNotCapable
        } else if systemVolume != 1 {
            .systemVolumeNotUnity
        } else if applicationVolume != 1 {
            .applicationVolumeNotUnity
        } else if hasAudioProcessing {
            .audioProcessingActive
        } else {
            nil
        }
        let resolvedMismatchReason = inferredMismatchReason ?? mismatchReason

        self.isValid = isValid && resolvedMismatchReason == nil
        self.measurementEvidence = measurementEvidence
        self.confidence = confidence
        self.timestamp = timestamp
        self.expectedSampleRate = expectedSampleRate
        self.actualSampleRate = actualSampleRate
        self.sampleRateMatches = sampleRateMatches
        self.expectedBitDepth = expectedBitDepth
        self.actualBitDepth = actualBitDepth
        self.bitDepthMatches = bitDepthMatches
        self.actualBitDepthIsEstimated = actualBitDepthIsEstimated
        self.expectedChannels = expectedChannels
        self.actualChannels = actualChannels
        self.channelCountMatches = channelCountMatches
        self.mismatchReason = resolvedMismatchReason
        self.validationIssues = validationIssues
        self.warnings = warnings
        self.deviceInfo = deviceInfo
        self.deviceSupportsFormat = deviceSupportsFormat
        self.deviceCapabilitiesAreEstimated = deviceCapabilitiesAreEstimated
        self.outputRoutes = outputRoutes
        self.hasAudioProcessing = hasAudioProcessing
        self.processingStages = processingStages
        self.systemVolume = systemVolume
        self.applicationVolume = applicationVolume
        self.recommendedSettings = recommendedSettings
        self.alternatives = alternatives
        self.performanceImpact = performanceImpact
    }

    // MARK: - Computed Properties

    /// Overall format compatibility score (0.0 to 1.0)
    public var compatibilityScore: Double {
        var score = 1.0

        if !sampleRateMatches { score -= 0.4 }
        if !bitDepthMatches { score -= 0.3 }
        if !channelCountMatches { score -= 0.2 }
        if hasAudioProcessing { score -= 0.1 }

        return max(0.0, score)
    }

    /// Whether all critical parameters match
    public var criticalParametersMatch: Bool {
        sampleRateMatches && bitDepthMatches && channelCountMatches
    }

    /// Whether volume settings allow bit-perfect playback
    public var volumeIsOptimal: Bool {
        systemVolume == 1.0 && applicationVolume == 1.0
    }

    /// Quick summary of validation status
    public var statusSummary: String {
        if claimLevel == .measured {
            "Bit-perfect output measured"
        } else if isValid {
            "Bit-perfect eligible (not measured)"
        } else if let reason = mismatchReason {
            reason.userFriendlyDescription
        } else {
            "Not bit-perfect eligible"
        }
    }

    /// Current claim strength. Eligibility is upgraded only when every required
    /// evidence item, including a physical-output bit comparison, is present.
    public var claimLevel: BitPerfectClaimLevel {
        guard isValid else { return .ineligible }
        let required = Set(BitPerfectMeasurementEvidence.allCases)
        return required.isSubset(of: measurementEvidence) ? .measured : .eligible
    }

    public var missingMeasurementEvidence: Set<BitPerfectMeasurementEvidence> {
        Set(BitPerfectMeasurementEvidence.allCases).subtracting(measurementEvidence)
    }

    /// Detailed validation report for debugging
    public var detailedReport: String {
        var report = "Bit-Perfect Eligibility Report\n"
        report += "==============================\n"
        report += "Timestamp: \(timestamp)\n"
        let resultLabel = switch claimLevel {
        case .ineligible: "INELIGIBLE"
        case .eligible: "ELIGIBLE (NOT MEASURED)"
        case .measured: "MEASURED"
        }
        report += "Result: \(resultLabel)\n"
        report += "Confidence: \(String(format: "%.1f%%", confidence * 100))\n\n"

        report += "Format Comparison:\n"
        report += "- Sample Rate: \(expectedSampleRate)Hz → \(actualSampleRate)Hz (\(sampleRateMatches ? "MATCH" : "MISMATCH"))\n"
        let bitDepthQualifier = actualBitDepthIsEstimated ? " (estimated)" : ""
        report += "- Bit Depth\(bitDepthQualifier): \(expectedBitDepth)-bit → \(actualBitDepth)-bit (\(bitDepthMatches ? "SUPPORTED" : "INSUFFICIENT"))\n"
        report += "- Channels: \(expectedChannels) → \(actualChannels) (\(channelCountMatches ? "MATCH" : "MISMATCH"))\n\n"

        if let deviceInfo {
            report += "Output Device:\n"
            report += "- Name: \(deviceInfo.name)\n"
            report += "- Type: \(deviceInfo.type.displayName)\n"
            let capabilitiesQualifier = deviceCapabilitiesAreEstimated ? " (estimated)" : ""
            report += "- Supports Format\(capabilitiesQualifier): \(deviceSupportsFormat ? "YES" : "NO")\n\n"
        }

        report += "Audio Processing:\n"
        report += "- System Volume: \(String(format: "%.0f%%", systemVolume * 100))\n"
        report += "- App Volume: \(String(format: "%.0f%%", applicationVolume * 100))\n"
        report += "- Processing Stages: \(processingStages.count)\n"

        if !processingStages.isEmpty {
            for stage in processingStages {
                report += "  • \(stage.description)\n"
            }
        }

        if !validationIssues.isEmpty {
            report += "\nIssues Detected:\n"
            for issue in validationIssues {
                report += "- [\(issue.severity.rawValue.uppercased())] \(issue.description)\n"
            }
        }

        if !warnings.isEmpty {
            report += "\nWarnings:\n"
            for warning in warnings {
                report += "- \(warning.description)\n"
            }
        }

        if claimLevel != .measured {
            report += "\nEvidence still required for a measured claim:\n"
            for evidence in missingMeasurementEvidence.sorted(by: { $0.rawValue < $1.rawValue }) {
                report += "- \(evidence.rawValue)\n"
            }
        }

        return report
    }
}

// MARK: - Supporting Types

/// Specific reasons why bit-perfect playback cannot be achieved
public enum BitPerfectMismatchReason: String, Sendable, CaseIterable {
    case sampleRateMismatch = "sample_rate_mismatch"
    case bitDepthMismatch = "bit_depth_mismatch"
    case channelCountMismatch = "channel_count_mismatch"
    case deviceNotCapable = "device_not_capable"
    case systemVolumeNotUnity = "system_volume_not_unity"
    case applicationVolumeNotUnity = "application_volume_not_unity"
    case audioProcessingActive = "audio_processing_active"
    case formatConversionRequired = "format_conversion_required"
    case systemMixerActive = "system_mixer_active"
    case exclusiveModeUnavailable = "exclusive_mode_unavailable"
    case bluetoothCompression = "bluetooth_compression"
    case airplayCompression = "airplay_compression"
    case dspProcessingEnabled = "dsp_processing_enabled"
    case equalizerActive = "equalizer_active"
    case spatialAudioActive = "spatial_audio_active"
    /// Nothing Fonic can see changes the samples, but the output route can
    /// process them in ways Fonic cannot observe. Ranked last, so it is the
    /// reason only when nothing else blocks eligibility.
    case outputRouteUnverifiable = "output_route_unverifiable"
    case unknownIssue = "unknown_issue"

    /// User-friendly description of the mismatch reason
    public var userFriendlyDescription: String {
        switch self {
        case .sampleRateMismatch:
            "Sample rate conversion is required"
        case .bitDepthMismatch:
            "Bit depth conversion is required"
        case .channelCountMismatch:
            "Channel configuration doesn't match"
        case .deviceNotCapable:
            "Output device doesn't support the format"
        case .systemVolumeNotUnity:
            "System volume is not at 100%"
        case .applicationVolumeNotUnity:
            "Application volume is not at 100%"
        case .audioProcessingActive:
            "Audio processing is affecting the signal"
        case .formatConversionRequired:
            "Audio format conversion is required"
        case .systemMixerActive:
            "System audio mixer is processing the signal"
        case .exclusiveModeUnavailable:
            "Exclusive audio mode is not available"
        case .bluetoothCompression:
            "Bluetooth audio compression is active"
        case .airplayCompression:
            "AirPlay compression is active"
        case .dspProcessingEnabled:
            "Digital signal processing is enabled"
        case .equalizerActive:
            "Audio equalizer is active"
        case .spatialAudioActive:
            "Spatial audio processing is active"
        case .outputRouteUnverifiable:
            "The output route can't be verified"
        case .unknownIssue:
            "Unknown issue preventing bit-perfect playback"
        }
    }

    /// Technical description for debugging
    public var technicalDescription: String {
        switch self {
        case .sampleRateMismatch:
            "Source and output sample rates differ, requiring resampling"
        case .bitDepthMismatch:
            "Source and output bit depths differ, requiring bit depth conversion"
        case .channelCountMismatch:
            "Source and output channel counts differ, requiring channel matrix processing"
        case .deviceNotCapable:
            "The audio output device hardware does not support the source format natively"
        case .systemVolumeNotUnity:
            "System volume level is not 100%, causing digital volume scaling"
        case .applicationVolumeNotUnity:
            "Application volume level is not 100%, causing digital volume scaling"
        case .audioProcessingActive:
            "One or more audio processing stages are active in the signal path"
        case .formatConversionRequired:
            "The audio format requires conversion to match output capabilities"
        case .systemMixerActive:
            "The system audio mixer is processing multiple audio streams"
        case .exclusiveModeUnavailable:
            "Exclusive mode access to the audio device is not available"
        case .bluetoothCompression:
            "Bluetooth audio codecs are compressing the audio signal"
        case .airplayCompression:
            "AirPlay protocol is compressing the audio signal"
        case .dspProcessingEnabled:
            "Hardware or software DSP processing is enabled"
        case .equalizerActive:
            "Audio equalizer is applying frequency response modifications"
        case .spatialAudioActive:
            "Spatial audio processing is virtualizing the soundstage"
        case .outputRouteUnverifiable:
            "The output route, its receiver, or iOS can process the signal in ways the app cannot observe"
        case .unknownIssue:
            "An unidentified issue is preventing bit-perfect audio playback"
        }
    }

    /// Severity level of this mismatch reason
    public var severity: LimitationSeverity {
        switch self {
        case .sampleRateMismatch, .bitDepthMismatch, .formatConversionRequired:
            .error
        case .deviceNotCapable, .exclusiveModeUnavailable:
            .critical
        case .channelCountMismatch, .systemMixerActive:
            .warning
        case .systemVolumeNotUnity, .applicationVolumeNotUnity, .audioProcessingActive:
            .warning
        case .bluetoothCompression, .airplayCompression:
            .info
        case .outputRouteUnverifiable:
            .warning
        case .dspProcessingEnabled, .equalizerActive, .spatialAudioActive:
            .warning
        case .unknownIssue:
            .error
        }
    }
}

/// Specific validation issue detected during bit-perfect analysis
public struct ValidationIssue: Sendable, Equatable {
    /// Type of validation issue
    public let type: ValidationIssueType

    /// Human-readable description
    public let description: String

    /// Technical details for debugging
    public let technicalDetails: String

    /// Severity level
    public let severity: LimitationSeverity

    /// Suggested resolution
    public let suggestedResolution: String

    /// Whether this issue can be automatically resolved
    public let canAutoResolve: Bool

    /// The typed cause, with the values the view formats and localizes. The
    /// English `description` and `suggestedResolution` serve logs and the
    /// detailed report. `nil` for an issue built from free text.
    public let cause: ValidationIssueCause?

    public init(
        type: ValidationIssueType,
        description: String,
        technicalDetails: String = "",
        severity: LimitationSeverity,
        suggestedResolution: String,
        canAutoResolve: Bool = false,
        cause: ValidationIssueCause? = nil,
    ) {
        self.type = type
        self.description = description
        self.technicalDetails = technicalDetails
        self.severity = severity
        self.suggestedResolution = suggestedResolution
        self.canAutoResolve = canAutoResolve
        self.cause = cause
    }
}

/// What raised a validation issue, with typed values for presentation.
public enum ValidationIssueCause: Sendable, Equatable {
    /// Session-level processing, with the stage types the session reported.
    case sessionProcessing(stages: [ProcessingType])
    case otherAudioPlaying
    /// Application processing, with the actions that would clear it.
    case applicationProcessing(actions: [ApplicationProcessingAction])
    case engineProcessing
    case sampleRateMismatch(sourceHz: Double, outputHz: Double)
    case bitDepthLimit(sourceBits: Int, outputBits: Int)
    case channelMismatch(source: Int, output: Int)
    case systemVolume(Float)
    case applicationVolume(Float)
    case deviceFormatUnsupported
    case outputRouteUnverifiable
}

/// A user action that clears one application-side processing cause.
public enum ApplicationProcessingAction: Sendable, Equatable, CaseIterable {
    case disableEqualizer
    case turnOffReplayGain
    case turnOffRaiseQuietTracks
    case resetPlaybackRate
    case letCrossfadeFinish
}

/// Types of validation issues
public enum ValidationIssueType: String, Sendable {
    case formatMismatch = "format_mismatch"
    case deviceLimitation = "device_limitation"
    case configurationError = "configuration_error"
    case systemLimitation = "system_limitation"
    case processingDetected = "processing_detected"
    case volumeScaling = "volume_scaling"
    case codecIssue = "codec_issue"
    case bufferMismatch = "buffer_mismatch"
    case clockDrift = "clock_drift"
    case noiseFloor = "noise_floor"
}

/// Validation warnings that don't prevent bit-perfect but may affect quality
public struct ValidationWarning: Sendable, Equatable {
    /// Warning description
    public let description: String

    /// Potential impact on audio quality
    public let qualityImpact: String

    /// Recommended action
    public let recommendation: String

    /// Warning category
    public let category: WarningCategory

    public init(description: String, qualityImpact: String, recommendation: String, category: WarningCategory) {
        self.description = description
        self.qualityImpact = qualityImpact
        self.recommendation = recommendation
        self.category = category
    }
}

/// Categories of validation warnings
public enum WarningCategory: String, Sendable {
    case performance
    case compatibility
    case configuration
    case optimization
}

/// Information about the device used for validation
public struct DeviceValidationInfo: Sendable, Equatable {
    /// Device identifier
    public let id: String

    /// Device display name
    public let name: String

    /// Device type
    public let type: AudioDeviceType

    /// Whether this is the default output device
    public let isDefault: Bool

    /// Device-specific capabilities
    public let capabilities: DeviceCapabilities

    /// Connection type (wired, wireless, etc.)
    public let connectionType: DeviceConnectionType

    public init(
        id: String,
        name: String,
        type: AudioDeviceType,
        isDefault: Bool,
        capabilities: DeviceCapabilities,
        connectionType: DeviceConnectionType,
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.isDefault = isDefault
        self.capabilities = capabilities
        self.connectionType = connectionType
    }
}

/// Device connection types
public enum DeviceConnectionType: String, Sendable {
    case wired
    case bluetooth
    case airplay
    case usb
    case thunderbolt
    case lightning
    case builtin
    case `internal`
    case unknown

    /// Whether this connection type typically supports bit-perfect audio
    public var supportsBitPerfect: Bool {
        switch self {
        case .wired, .usb, .thunderbolt, .lightning, .internal:
            true
        case .builtin, .bluetooth, .airplay:
            false
        case .unknown:
            false
        }
    }
}

/// Recommended settings for optimal bit-perfect playback
public struct BitPerfectSettings: Sendable, Equatable {
    /// Recommended sample rate
    public let sampleRate: Int

    /// Recommended bit depth
    public let bitDepth: Int

    /// Recommended buffer size
    public let bufferSize: Int

    /// Whether to enable exclusive mode (if available)
    public let useExclusiveMode: Bool

    /// Whether to bypass system volume control
    public let bypassSystemVolume: Bool

    /// Recommended audio session category
    public let sessionCategory: String

    /// Additional configuration options
    public let additionalSettings: [String: String]

    public init(
        sampleRate: Int = 44100,
        bitDepth: Int = 16,
        bufferSize: Int = 512,
        useExclusiveMode: Bool = false,
        bypassSystemVolume: Bool = false,
        sessionCategory: String = "playback",
        additionalSettings: [String: String] = [:],
    ) {
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.bufferSize = bufferSize
        self.useExclusiveMode = useExclusiveMode
        self.bypassSystemVolume = bypassSystemVolume
        self.sessionCategory = sessionCategory
        self.additionalSettings = additionalSettings
    }

    public static func == (lhs: BitPerfectSettings, rhs: BitPerfectSettings) -> Bool {
        lhs.sampleRate == rhs.sampleRate &&
            lhs.bitDepth == rhs.bitDepth &&
            lhs.bufferSize == rhs.bufferSize &&
            lhs.useExclusiveMode == rhs.useExclusiveMode &&
            lhs.bypassSystemVolume == rhs.bypassSystemVolume &&
            lhs.sessionCategory == rhs.sessionCategory
    }
}
