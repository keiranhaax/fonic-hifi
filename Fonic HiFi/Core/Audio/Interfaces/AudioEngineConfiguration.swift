//
//  AudioEngineConfiguration.swift
//  Fonic HiFi
//
//  Created by Keiran on 5/27/25.
//

import Foundation

/// Configuration settings for audio engine initialization and operation
public struct AudioEngineConfiguration: Sendable {
    /// Buffer size in frames (affects latency vs CPU usage)
    public let bufferSize: Int

    /// Preferred sample rate in Hz (nil = use source rate)
    public let sampleRate: Double?

    /// Preferred bit depth (nil = use source depth)
    public let bitDepth: Int?

    /// Enable bit-perfect playback when possible
    public let enableBitPerfect: Bool

    /// Enable gapless playback between tracks
    public let enableGapless: Bool

    /// Performance mode affecting quality vs battery life
    public let performanceMode: PerformanceMode

    /// Maximum memory usage for buffering (in MB)
    public let maxBufferMemoryMB: Int

    /// Enable hardware acceleration when available
    public let enableHardwareAcceleration: Bool

    /// Fade duration for play/pause operations (0 = instant)
    public let fadeDuration: TimeInterval

    /// Crossfade duration between tracks (0 = gapless fallback)
    public let crossfadeDuration: TimeInterval

    /// Replay gain mode for loudness normalization
    public let replayGainMode: ReplayGainMode

    /// Playback rate multiplier (1.0 = normal speed)
    public let playbackRate: Double

    /// Whether the active engine must provide an equalizer processing path.
    /// The retained band configuration remains owned by AudioEngineManager.
    public let equalizerEnabled: Bool

    /// How one track hands over to the next on automatic advance.
    public let transitionMode: TransitionMode

    /// Which rate the output session is asked to run at.
    public let outputSampleRatePolicy: OutputSampleRatePolicy

    /// Rate held under the fixed policy. Kept while the policy matches the
    /// source, so the chosen rate returns with the fixed policy.
    public let fixedOutputSampleRate: Double

    /// Raise Quiet Tracks: positive Replay Gain and loudness-derived gain may
    /// boost, within `GainStagePolicy`'s caps.
    public let positiveGainEnabled: Bool

    /// Play processed audio `GainStagePolicy.headroomDB` lower.
    public let headroomEnabled: Bool

    /// Default initializer with sensible defaults
    public init(
        bufferSize: Int = 512,
        sampleRate: Double? = nil,
        bitDepth: Int? = nil,
        enableBitPerfect: Bool = true,
        enableGapless: Bool = true,
        performanceMode: PerformanceMode = .balanced,
        maxBufferMemoryMB: Int = 100,
        enableHardwareAcceleration: Bool = true,
        fadeDuration: TimeInterval = 0.1,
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
        self.bufferSize = bufferSize
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.enableBitPerfect = enableBitPerfect
        self.enableGapless = enableGapless
        self.performanceMode = performanceMode
        self.maxBufferMemoryMB = maxBufferMemoryMB
        self.enableHardwareAcceleration = enableHardwareAcceleration
        self.fadeDuration = fadeDuration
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

    /// Default configuration with balanced settings
    public static var `default`: AudioEngineConfiguration {
        AudioEngineConfiguration()
    }

    /// Create configuration optimized for bit-perfect playback
    public static var bitPerfect: AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: 2048,
            enableBitPerfect: true,
            performanceMode: .quality,
            fadeDuration: 0,
        )
    }

    /// Create configuration optimized for battery life
    public static var batterySaver: AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: 4096,
            enableBitPerfect: false,
            performanceMode: .efficiency,
            maxBufferMemoryMB: 50,
            enableHardwareAcceleration: false,
        )
    }

    /// Create a copy with modified performance mode
    public func with(performanceMode: PerformanceMode) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
    }

    /// Create a copy with modified crossfade duration
    public func with(crossfadeDuration: TimeInterval) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
    }

    /// Create a copy with modified replay gain mode
    public func with(replayGainMode: ReplayGainMode) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
    }

    /// Create a copy with modified playback rate
    public func with(playbackRate: Double) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
    }

    /// Create a copy with modified gapless playback setting
    public func with(enableGapless: Bool) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
    }

    /// Create a copy with modified equalizer capability requirement.
    public func with(equalizerEnabled: Bool) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
    }
}

public extension AudioEngineConfiguration {
    /// Create a copy with a modified transition mode.
    func with(transitionMode: TransitionMode) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
    }

    /// Create a copy with a modified output sample-rate policy.
    func with(outputSampleRatePolicy: OutputSampleRatePolicy) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
    }

    /// Create a copy with a modified fixed output sample rate.
    func with(fixedOutputSampleRate: Double) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
    }

    /// Create a copy with Raise Quiet Tracks switched on or off.
    func with(positiveGainEnabled: Bool) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
    }

    /// Create a copy with headroom switched on or off.
    func with(headroomEnabled: Bool) -> AudioEngineConfiguration {
        AudioEngineConfiguration(
            bufferSize: bufferSize,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            enableBitPerfect: enableBitPerfect,
            enableGapless: enableGapless,
            performanceMode: performanceMode,
            maxBufferMemoryMB: maxBufferMemoryMB,
            enableHardwareAcceleration: enableHardwareAcceleration,
            fadeDuration: fadeDuration,
            crossfadeDuration: crossfadeDuration,
            replayGainMode: replayGainMode,
            playbackRate: playbackRate,
            equalizerEnabled: equalizerEnabled,
            transitionMode: transitionMode,
            outputSampleRatePolicy: outputSampleRatePolicy,
            fixedOutputSampleRate: fixedOutputSampleRate,
            positiveGainEnabled: positiveGainEnabled,
            headroomEnabled: headroomEnabled,
        )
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
