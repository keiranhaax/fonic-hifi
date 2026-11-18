//
//  DACCompatibilityInfo.swift
//  Fonic HiFi
//
//  Created by Claude on 5/27/25.
//

import Foundation

/// A compatibility record for an external DAC. No records ship with the app;
/// a record supplied to the device manager refines a USB route's estimate.
public struct DACCompatibilityInfo: Sendable, Codable, Equatable {
    // MARK: - Device Identification

    /// Unique device identifier (vendor ID + product ID or similar)
    public let deviceIdentifier: String

    /// Manufacturer name
    public let manufacturer: String

    /// Device model name
    public let modelName: String

    /// Device firmware version (if available)
    public let firmwareVersion: String?

    /// Device connection interface
    public let connectionInterface: DACConnectionInterface

    // MARK: - Audio Capabilities

    /// Maximum supported sample rate in Hz
    public let maxSampleRate: Int

    /// Minimum supported sample rate in Hz
    public let minSampleRate: Int

    /// All supported sample rates
    public let supportedSampleRates: [Int]

    /// Maximum supported bit depth
    public let maxBitDepth: Int

    /// Supported bit depths
    public let supportedBitDepths: [Int]

    /// Maximum number of channels
    public let maxChannels: Int

    /// Supported channel configurations
    public let supportedChannelConfigurations: [ChannelConfiguration]

    // MARK: - Bit-Perfect Capabilities

    /// Whether device supports true bit-perfect playback
    public let supportsBitPerfect: Bool

    /// Whether device supports exclusive mode access
    public let supportsExclusiveMode: Bool

    /// Whether device bypasses system mixer
    public let bypassesSystemMixer: Bool

    /// Whether device supports hardware volume control
    public let supportsHardwareVolume: Bool

    /// Whether device supports native DSD playback
    public let supportsDSD: Bool

    /// Whether device supports MQA decoding
    public let supportsMQA: Bool

    // MARK: - Performance Characteristics

    /// Typical buffer size range supported
    public let bufferSizeRange: ClosedRange<Int>

    /// Measured audio latency in milliseconds
    public let measuredLatency: Double?

    /// Signal-to-noise ratio in dB
    public let signalToNoiseRatio: Double?

    /// Total harmonic distortion percentage
    public let totalHarmonicDistortion: Double?

    /// Dynamic range in dB
    public let dynamicRange: Double?

    // MARK: - Compatibility Notes

    /// Known compatibility issues with iOS/macOS
    public let knownIssues: [DACCompatibilityIssue]

    /// Recommended settings for optimal performance
    public let recommendedSettings: DACRecommendedSettings

    /// Special requirements or limitations
    public let specialRequirements: [String]

    /// User notes or experiences
    public let userNotes: [String]

    // MARK: - Metadata

    /// When this compatibility info was last updated
    public let lastUpdated: Date

    /// Data source (manual entry, crowd-sourced, manufacturer, etc.)
    public let dataSource: DACDataSource

    /// Confidence level in the data (0.0 to 1.0)
    public let confidenceLevel: Double

    /// Number of user reports that contributed to this data
    public let userReportCount: Int

    // MARK: - Initialization

    public init(
        deviceIdentifier: String,
        manufacturer: String,
        modelName: String,
        firmwareVersion: String? = nil,
        connectionInterface: DACConnectionInterface,
        maxSampleRate: Int,
        minSampleRate: Int = 44100,
        supportedSampleRates: [Int] = [44100, 48000, 96000, 192_000],
        maxBitDepth: Int,
        supportedBitDepths: [Int] = [16, 24, 32],
        maxChannels: Int = 2,
        supportedChannelConfigurations: [ChannelConfiguration] = [.stereo],
        supportsBitPerfect: Bool = true,
        supportsExclusiveMode: Bool = false,
        bypassesSystemMixer: Bool = false,
        supportsHardwareVolume: Bool = true,
        supportsDSD: Bool = false,
        supportsMQA: Bool = false,
        bufferSizeRange: ClosedRange<Int> = 128 ... 8192,
        measuredLatency: Double? = nil,
        signalToNoiseRatio: Double? = nil,
        totalHarmonicDistortion: Double? = nil,
        dynamicRange: Double? = nil,
        knownIssues: [DACCompatibilityIssue] = [],
        recommendedSettings: DACRecommendedSettings = DACRecommendedSettings(),
        specialRequirements: [String] = [],
        userNotes: [String] = [],
        lastUpdated: Date = Date(),
        dataSource: DACDataSource = .userReport,
        confidenceLevel: Double = 0.8,
        userReportCount: Int = 1,
    ) {
        self.deviceIdentifier = deviceIdentifier
        self.manufacturer = manufacturer
        self.modelName = modelName
        self.firmwareVersion = firmwareVersion
        self.connectionInterface = connectionInterface
        self.maxSampleRate = maxSampleRate
        self.minSampleRate = minSampleRate
        self.supportedSampleRates = supportedSampleRates
        self.maxBitDepth = maxBitDepth
        self.supportedBitDepths = supportedBitDepths
        self.maxChannels = maxChannels
        self.supportedChannelConfigurations = supportedChannelConfigurations
        self.supportsBitPerfect = supportsBitPerfect
        self.supportsExclusiveMode = supportsExclusiveMode
        self.bypassesSystemMixer = bypassesSystemMixer
        self.supportsHardwareVolume = supportsHardwareVolume
        self.supportsDSD = supportsDSD
        self.supportsMQA = supportsMQA
        self.bufferSizeRange = bufferSizeRange
        self.measuredLatency = measuredLatency
        self.signalToNoiseRatio = signalToNoiseRatio
        self.totalHarmonicDistortion = totalHarmonicDistortion
        self.dynamicRange = dynamicRange
        self.knownIssues = knownIssues
        self.recommendedSettings = recommendedSettings
        self.specialRequirements = specialRequirements
        self.userNotes = userNotes
        self.lastUpdated = lastUpdated
        self.dataSource = dataSource
        self.confidenceLevel = confidenceLevel
        self.userReportCount = userReportCount
    }
}

// MARK: - Supporting Types

/// DAC connection interfaces
public enum DACConnectionInterface: String, Sendable, Codable {
    case usb
    case thunderbolt
    case lightning
    case headphoneJack = "headphone_jack"
    case optical
    case coaxial
    case ethernet
    case wireless
    case `internal`
    case unknown
}

/// Channel configuration options
public enum ChannelConfiguration: String, Sendable, Codable {
    case mono
    case stereo
    case surround5_1 = "surround_5_1"
    case surround7_1 = "surround_7_1"
    case quadraphonic
    case multichannel
}

/// Known compatibility issues with specific DACs
public struct DACCompatibilityIssue: Sendable, Codable, Equatable {
    /// Description of the issue
    public let description: String

    /// Affected iOS/macOS versions
    public let affectedVersions: [String]

    /// Severity of the issue
    public let severity: IssueSeverity

    /// Known workarounds
    public let workarounds: [String]

    /// Whether the issue is resolved in latest firmware/software
    public let isResolved: Bool

    public init(
        description: String,
        affectedVersions: [String] = [],
        severity: IssueSeverity,
        workarounds: [String] = [],
        isResolved: Bool = false,
    ) {
        self.description = description
        self.affectedVersions = affectedVersions
        self.severity = severity
        self.workarounds = workarounds
        self.isResolved = isResolved
    }
}

/// Severity levels for compatibility issues
public enum IssueSeverity: String, Sendable, Codable {
    case minor
    case moderate
    case major
    case critical
}

/// Recommended settings for optimal DAC performance
public struct DACRecommendedSettings: Sendable, Codable, Equatable {
    /// Recommended sample rate
    public let sampleRate: Int

    /// Recommended bit depth
    public let bitDepth: Int

    /// Recommended buffer size
    public let bufferSize: Int

    /// Whether to use exclusive mode (if available)
    public let useExclusiveMode: Bool

    /// Whether to enable hardware volume control
    public let useHardwareVolume: Bool

    /// Additional driver-specific settings
    public let driverSettings: [String: String]

    /// Performance optimization tips
    public let optimizationTips: [String]

    public init(
        sampleRate: Int = 96000,
        bitDepth: Int = 24,
        bufferSize: Int = 512,
        useExclusiveMode: Bool = false,
        useHardwareVolume: Bool = true,
        driverSettings: [String: String] = [:],
        optimizationTips: [String] = [],
    ) {
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.bufferSize = bufferSize
        self.useExclusiveMode = useExclusiveMode
        self.useHardwareVolume = useHardwareVolume
        self.driverSettings = driverSettings
        self.optimizationTips = optimizationTips
    }
}

/// Data source for DAC compatibility information
public enum DACDataSource: String, Sendable, Codable {
    case manufacturer
    case userReport = "user_report"
    case crowdSourced = "crowd_sourced"
    case testing
    case specification
    case review
    case unknown
}
