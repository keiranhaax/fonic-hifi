//
//  EqualizerConfiguration.swift
//  Fonic HiFi
//
//  10-band parametric equalizer configuration model
//

import Foundation

/// Represents a single band in a parametric equalizer
public struct EQBand: Codable, Equatable, Sendable {
    /// Center frequency in Hz
    public let frequency: Float

    /// Gain in dB (-12 to +12)
    public var gain: Float

    /// Bandwidth in octaves (typically 1.0)
    public var bandwidth: Float

    public init(frequency: Float, gain: Float = 0, bandwidth: Float = 1.0) {
        self.frequency = max(20, min(20000, frequency))  // Audible range
        self.gain = max(-12, min(12, gain))
        self.bandwidth = max(0.05, min(5.0, bandwidth))  // Apple's valid range [Verified-Apple]
    }
}

/// Configuration for a 10-band parametric equalizer
public struct EqualizerConfiguration: Codable, Equatable, Sendable {
    /// The EQ bands (10 bands at standard frequencies)
    public var bands: [EQBand]

    /// Whether the equalizer is enabled
    public var isEnabled: Bool

    /// Name of the current preset (if any)
    public var presetName: String?

    public init(bands: [EQBand], isEnabled: Bool, presetName: String? = nil) {
        self.bands = bands
        self.isEnabled = isEnabled
        self.presetName = presetName
    }

    /// Automatic preamp reduction to prevent clipping when boosting, safe at
    /// every rate in `AVAudioEngineConfig.commonSampleRates`. The engine applies
    /// `preampGain(sampleRate:)` for the rate it is rendering.
    public var preampGain: Float {
        AVAudioEngineConfig.commonSampleRates.reduce(0) { min($0, preampGain(sampleRate: $1)) }
    }

    /// Preamp in dB that keeps the combined EQ curve at or below 0 dB at
    /// `sampleRate`: the negated peak of the cascaded bands, or 0 when nothing
    /// rises above unity.
    ///
    /// Each band is the biquad `AVAudioUnitEQ` runs for its slot: the RBJ Audio
    /// EQ Cookbook peaking filter (bandwidth in octaves, warped for the bilinear
    /// transform) for `.parametric` bands and the cookbook shelf with slope 1 for
    /// the `.lowShelf`/`.highShelf` edge bands, which ignore `bandwidth`. Shelves
    /// plateau outside 20 Hz–20 kHz, so the peak is searched from DC to Nyquist
    /// on a 1/48-octave grid plus each band center, refined around every local
    /// maximum near the top.
    ///
    /// Residual error against `AVAudioUnitEQ` rendered at 44.1–192 kHz: macOS
    /// matches within 0.001 dB. iOS (iOS 27 simulator) matches within 0.001 dB
    /// from 1 kHz up but drifts below about 300 Hz, more at higher rates,
    /// consistent with single-precision coefficients; its rendered peak exceeded
    /// the model by up to 0.02 dB at 44.1/48 kHz, 0.04 dB at 88.2/96 kHz, and
    /// 0.38 dB at 176.4/192 kHz, for low-shelf boosts. Near Nyquist Apple departs
    /// from the cookbook, so a band at or above 0.49 × fs, or a peaking band
    /// whose warped bandwidth is too wide, adds its boost to the peak as an upper
    /// bound instead; only sources below 44.1 kHz or custom band settings reach
    /// that. Inter-sample peaks are not modelled.
    public func preampGain(sampleRate: Double) -> Float {
        guard sampleRate.isFinite, sampleRate > 0 else { return preampGain }
        let peak = combinedPeakGain(sampleRate: sampleRate)
        return peak > 0 ? Float(-peak) : 0
    }

    /// Default flat configuration with all bands at 0 dB
    public static let `default` = EqualizerConfiguration(
        bands: [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000].map {
            EQBand(frequency: $0)
        },
        isEnabled: false,
        presetName: "Flat"
    )

    /// Standard EQ presets
    public static let presets: [String: EqualizerConfiguration] = [
        "Flat": .default,
        "Bass Boost": EqualizerConfiguration(
            bands: [
                EQBand(frequency: 32, gain: 6),
                EQBand(frequency: 64, gain: 5),
                EQBand(frequency: 125, gain: 4),
                EQBand(frequency: 250, gain: 2),
                EQBand(frequency: 500, gain: 0),
                EQBand(frequency: 1000, gain: 0),
                EQBand(frequency: 2000, gain: 0),
                EQBand(frequency: 4000, gain: 0),
                EQBand(frequency: 8000, gain: 0),
                EQBand(frequency: 16000, gain: 0),
            ],
            isEnabled: true,
            presetName: "Bass Boost"
        ),
        "Treble Boost": EqualizerConfiguration(
            bands: [
                EQBand(frequency: 32, gain: 0),
                EQBand(frequency: 64, gain: 0),
                EQBand(frequency: 125, gain: 0),
                EQBand(frequency: 250, gain: 0),
                EQBand(frequency: 500, gain: 0),
                EQBand(frequency: 1000, gain: 0),
                EQBand(frequency: 2000, gain: 2),
                EQBand(frequency: 4000, gain: 4),
                EQBand(frequency: 8000, gain: 5),
                EQBand(frequency: 16000, gain: 6),
            ],
            isEnabled: true,
            presetName: "Treble Boost"
        ),
        "Vocal": EqualizerConfiguration(
            bands: [
                EQBand(frequency: 32, gain: -2),
                EQBand(frequency: 64, gain: -1),
                EQBand(frequency: 125, gain: 0),
                EQBand(frequency: 250, gain: 2),
                EQBand(frequency: 500, gain: 4),
                EQBand(frequency: 1000, gain: 4),
                EQBand(frequency: 2000, gain: 3),
                EQBand(frequency: 4000, gain: 2),
                EQBand(frequency: 8000, gain: 0),
                EQBand(frequency: 16000, gain: -1),
            ],
            isEnabled: true,
            presetName: "Vocal"
        ),
        "Rock": EqualizerConfiguration(
            bands: [
                EQBand(frequency: 32, gain: 4),
                EQBand(frequency: 64, gain: 3),
                EQBand(frequency: 125, gain: 2),
                EQBand(frequency: 250, gain: 0),
                EQBand(frequency: 500, gain: -2),
                EQBand(frequency: 1000, gain: -1),
                EQBand(frequency: 2000, gain: 1),
                EQBand(frequency: 4000, gain: 3),
                EQBand(frequency: 8000, gain: 4),
                EQBand(frequency: 16000, gain: 4),
            ],
            isEnabled: true,
            presetName: "Rock"
        ),
    ]
}

/// The observable outcome of applying the desired equalizer configuration.
///
/// A configuration can be retained while no engine exists, then applied when
/// the playback engine is created. Engines without EQ support report that
/// limitation explicitly when an enabled configuration is requested.
public enum EqualizerApplicationResult: Equatable, Sendable {
    case waitingForEngine
    case applied(engine: AudioEngineType?)
    case unsupported(engine: AudioEngineType?)
    case failed(engine: AudioEngineType?)

    public var unavailableMessage: String? {
        switch self {
        case .unsupported(let engine):
            let engineName = engine?.displayName ?? "The current audio engine"
            return "\(engineName) does not support equalizer processing. Your setting is saved and will be reapplied when a compatible engine is used."
        case .failed(let engine):
            let engineName = engine?.displayName ?? "The current audio engine"
            return "\(engineName) could not apply the equalizer setting. Your setting is saved and can be retried."
        case .waitingForEngine, .applied:
            return nil
        }
    }
}
