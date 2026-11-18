//
//  AudioEngineConfiguration.swift
//  Fonic HiFi
//
//  Created by Keiran on 5/27/25.
//

import Foundation

/// Configuration settings for audio engine initialization and operation
public struct AudioEngineConfiguration: Sendable {
    /// Enable gapless playback between tracks
    public private(set) var enableGapless: Bool

    /// Performance mode affecting quality vs battery life
    public private(set) var performanceMode: PerformanceMode

    /// Crossfade duration between tracks (0 = gapless fallback)
    public private(set) var crossfadeDuration: TimeInterval

    /// Replay gain mode for loudness normalization
    public private(set) var replayGainMode: ReplayGainMode

    /// Playback rate multiplier (1.0 = normal speed)
    public private(set) var playbackRate: Double

    /// Whether the active engine must provide an equalizer processing path.
    /// The retained band configuration remains owned by AudioEngineManager.
    public private(set) var equalizerEnabled: Bool

    /// How one track hands over to the next on automatic advance.
    public private(set) var transitionMode: TransitionMode

    /// Which rate the output session is asked to run at.
    public private(set) var outputSampleRatePolicy: OutputSampleRatePolicy

    /// Rate held under the fixed policy. Kept while the policy matches the
    /// source, so the chosen rate returns with the fixed policy.
    public private(set) var fixedOutputSampleRate: Double

    /// Raise Quiet Tracks: positive Replay Gain and loudness-derived gain may
    /// boost, within `GainStagePolicy`'s caps.
    public private(set) var positiveGainEnabled: Bool

    /// Play processed audio `GainStagePolicy.headroomDB` lower.
    public private(set) var headroomEnabled: Bool

    /// Default initializer with sensible defaults
    public init(
        enableGapless: Bool = true,
        performanceMode: PerformanceMode = .balanced,
        crossfadeDuration: TimeInterval = 0,
        replayGainMode: ReplayGainMode = .off,
        playbackRate: Double = 1.0,
        equalizerEnabled: Bool = false,
        transitionMode: TransitionMode = .crossfade,
        outputSampleRatePolicy: OutputSampleRatePolicy = .matchSource,
        fixedOutputSampleRate: Double = OutputSampleRatePolicy.defaultFixedRate,
        positiveGainEnabled: Bool = false,
        headroomEnabled: Bool = false,
    ) {
        self.enableGapless = enableGapless
        self.performanceMode = performanceMode
        self.crossfadeDuration = crossfadeDuration
        self.replayGainMode = replayGainMode
        self.playbackRate = playbackRate
        self.equalizerEnabled = equalizerEnabled
        self.transitionMode = transitionMode
        self.outputSampleRatePolicy = outputSampleRatePolicy
        self.fixedOutputSampleRate = fixedOutputSampleRate
        self.positiveGainEnabled = positiveGainEnabled
        self.headroomEnabled = headroomEnabled
    }

    /// Crossfade duration that applies under the transition mode: the slider
    /// value in crossfade and smart modes, none when transitions are off.
    public var effectiveCrossfadeDuration: TimeInterval {
        transitionMode == .off ? 0 : crossfadeDuration
    }

    /// The rate the session is held at across tracks, or `nil` when each
    /// track requests its own rate.
    public var heldOutputSampleRate: Double? {
        outputSampleRatePolicy == .fixed ? fixedOutputSampleRate : nil
    }

    /// The one copy path every `with(...)` goes through: a copy of this
    /// configuration with one change, so a setting added later is carried
    /// by every copy instead of being reset by one that forgot it.
    private func updating(_ change: (inout AudioEngineConfiguration) -> Void) -> AudioEngineConfiguration {
        var copy = self
        change(&copy)
        return copy
    }

    /// Default configuration with balanced settings
    public static var `default`: AudioEngineConfiguration {
        AudioEngineConfiguration()
    }

    /// Configuration in the quality performance mode.
    public static var bitPerfect: AudioEngineConfiguration {
        AudioEngineConfiguration(performanceMode: .quality)
    }

    /// Create a copy with modified performance mode
    public func with(performanceMode: PerformanceMode) -> AudioEngineConfiguration {
        updating { $0.performanceMode = performanceMode }
    }

    /// Create a copy with modified crossfade duration
    public func with(crossfadeDuration: TimeInterval) -> AudioEngineConfiguration {
        updating { $0.crossfadeDuration = crossfadeDuration }
    }

    /// Create a copy with modified replay gain mode
    public func with(replayGainMode: ReplayGainMode) -> AudioEngineConfiguration {
        updating { $0.replayGainMode = replayGainMode }
    }

    /// Create a copy with modified playback rate
    public func with(playbackRate: Double) -> AudioEngineConfiguration {
        updating { $0.playbackRate = playbackRate }
    }

    /// Create a copy with modified gapless playback setting
    public func with(enableGapless: Bool) -> AudioEngineConfiguration {
        updating { $0.enableGapless = enableGapless }
    }

    /// Create a copy with modified equalizer capability requirement.
    public func with(equalizerEnabled: Bool) -> AudioEngineConfiguration {
        updating { $0.equalizerEnabled = equalizerEnabled }
    }
}

public extension AudioEngineConfiguration {
    /// Create a copy with a modified transition mode.
    func with(transitionMode: TransitionMode) -> AudioEngineConfiguration {
        updating { $0.transitionMode = transitionMode }
    }

    /// Create a copy with a modified output sample-rate policy.
    func with(outputSampleRatePolicy: OutputSampleRatePolicy) -> AudioEngineConfiguration {
        updating { $0.outputSampleRatePolicy = outputSampleRatePolicy }
    }

    /// Create a copy with a modified fixed output sample rate.
    func with(fixedOutputSampleRate: Double) -> AudioEngineConfiguration {
        updating { $0.fixedOutputSampleRate = fixedOutputSampleRate }
    }

    /// Create a copy with Raise Quiet Tracks switched on or off.
    func with(positiveGainEnabled: Bool) -> AudioEngineConfiguration {
        updating { $0.positiveGainEnabled = positiveGainEnabled }
    }

    /// Create a copy with headroom switched on or off.
    func with(headroomEnabled: Bool) -> AudioEngineConfiguration {
        updating { $0.headroomEnabled = headroomEnabled }
    }
}

/// Which rate the output session is asked to run at.
public enum OutputSampleRatePolicy: String, CaseIterable, Sendable {
    /// Request each track's own rate, falling back to an integer multiple
    /// within its rate family.
    case matchSource
    /// Hold the session at one chosen rate across tracks, so a route that
    /// follows the request does not re-lock between tracks. The system
    /// resamples tracks at other rates.
    case fixed

    /// Rates Settings offers for the fixed policy.
    public static let fixedRateChoices: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]

    /// The fixed rate until the user picks another: the rate of most
    /// CD-sourced libraries.
    public static let defaultFixedRate: Double = 44_100
}

/// How one track hands over to the next on automatic advance.
public enum TransitionMode: String, CaseIterable, Sendable {
    /// Gapless at the render boundary; no crossfade on any transition.
    case off
    /// Fade over the configured duration.
    case crossfade
    /// Loudness-aware: overlap the outgoing fade-out and the incoming fade-in
    /// from on-device analysis, gapless within an album.
    case smart
}

/// Replay gain configuration options
public enum ReplayGainMode: String, CaseIterable, Sendable {
    /// Replay gain disabled
    case off

    /// Use track-level metadata
    case track

    /// Use album-level metadata when available
    case album
}

/// Performance modes affecting quality vs resource usage
public enum PerformanceMode: String, CaseIterable, Sendable {
    /// Balanced performance and quality (default)
    case balanced

    /// Maximum quality, higher resource usage
    case quality

    /// Maximum battery life, reduced features
    case efficiency

    /// Display name for UI
    public var displayName: String {
        switch self {
        case .balanced:
            "Balanced"
        case .quality:
            "Maximum Quality"
        case .efficiency:
            "Battery Saver"
        }
    }

    /// Description of what this mode does
    public var description: String {
        switch self {
        case .balanced:
            "Optimal balance between quality and battery life"
        case .quality:
            "Bit-perfect priority, full resolution waveforms"
        case .efficiency:
            "Extended battery life, reduced visual effects"
        }
    }
}
