import Foundation

/// Actor responsible for persisting user-configurable playback parameters.
/// Values are stored in `UserDefaults` so they survive application relaunches.
public actor AudioPlaybackSettingsStore {
    private enum Keys {
        static let crossfadeDuration = "audio.crossfadeDuration"
        static let replayGainMode = "audio.replayGainMode"
        static let playbackRate = "audio.playbackRate"
        static let enableGapless = "enableGaplessPlayback"
        static let equalizerConfiguration = "audio.equalizerConfiguration"
        static let transitionMode = "audio.transitionMode"
        static let outputSampleRatePolicy = "audio.outputSampleRatePolicy"
        static let fixedOutputSampleRate = "audio.fixedOutputSampleRate"
        static let positiveGainEnabled = "audio.positiveGainEnabled"
        static let headroomEnabled = "audio.headroomEnabled"
        static let performanceMode = "audio.performanceMode"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public init(suiteName: String) {
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("Unable to create audio playback settings suite")
        }
        self.defaults = defaults
    }

    public func configuration(merging baseConfiguration: AudioEngineConfiguration) -> AudioEngineConfiguration {
        var config = baseConfiguration

        if let storedCrossfade = defaults.object(forKey: Keys.crossfadeDuration) as? Double {
            config = config.with(crossfadeDuration: storedCrossfade)
        }

        if let storedReplayGain = defaults.string(forKey: Keys.replayGainMode),
           let mode = ReplayGainMode(rawValue: storedReplayGain) {
            config = config.with(replayGainMode: mode)
        }

        if let storedRate = defaults.object(forKey: Keys.playbackRate) as? Double {
            config = config.with(playbackRate: storedRate)
        }

        // Stores written before the transition mode existed keep crossfading
        // by the stored duration, which is the default mode.
        config = config.with(transitionMode: transitionMode())

        // Stores written before the sample-rate policy existed keep matching
        // each track's rate.
        config = config
            .with(outputSampleRatePolicy: outputSampleRatePolicy())
            .with(fixedOutputSampleRate: fixedOutputSampleRate())

        // Stores written before these settings existed keep both off.
        config = config
            .with(positiveGainEnabled: isPositiveGainEnabled())
            .with(headroomEnabled: isHeadroomEnabled())

        // Apply gapless setting (defaults to true if not explicitly set)
        config = config.with(enableGapless: isGaplessEnabled())

        // Stores written before the performance mode was persisted keep the
        // base configuration's mode.
        if let storedMode = defaults.string(forKey: Keys.performanceMode),
           let mode = PerformanceMode(rawValue: storedMode) {
            config = config.with(performanceMode: mode)
        }

        // Engine selection must see the persisted EQ capability requirement,
        // otherwise an AudioKit preference can win before the facade applies
        // the stored band configuration.
        config = config.with(equalizerEnabled: equalizerConfiguration().isEnabled)

        return config
    }

    public func setCrossfadeDuration(_ duration: TimeInterval) {
        defaults.set(duration, forKey: Keys.crossfadeDuration)
    }

    public func setPerformanceMode(_ mode: PerformanceMode) {
        defaults.set(mode.rawValue, forKey: Keys.performanceMode)
    }

    public func setReplayGainMode(_ mode: ReplayGainMode) {
        defaults.set(mode.rawValue, forKey: Keys.replayGainMode)
    }

    public func setPlaybackRate(_ rate: Double) {
        defaults.set(rate, forKey: Keys.playbackRate)
    }

    public func crossfadeDuration() -> TimeInterval {
        defaults.object(forKey: Keys.crossfadeDuration) as? Double ?? AudioEngineConfiguration.default.crossfadeDuration
    }

    public func replayGainMode() -> ReplayGainMode {
        if let stored = defaults.string(forKey: Keys.replayGainMode),
           let mode = ReplayGainMode(rawValue: stored) {
            return mode
        }
        return AudioEngineConfiguration.default.replayGainMode
    }

    public func playbackRate() -> Double {
        defaults.object(forKey: Keys.playbackRate) as? Double ?? AudioEngineConfiguration.default.playbackRate
    }

    public func setTransitionMode(_ mode: TransitionMode) {
        defaults.set(mode.rawValue, forKey: Keys.transitionMode)
    }

    public func transitionMode() -> TransitionMode {
        if let stored = defaults.string(forKey: Keys.transitionMode),
           let mode = TransitionMode(rawValue: stored) {
            return mode
        }
        return AudioEngineConfiguration.default.transitionMode
    }

    public func setOutputSampleRatePolicy(_ policy: OutputSampleRatePolicy) {
        defaults.set(policy.rawValue, forKey: Keys.outputSampleRatePolicy)
    }

    public func outputSampleRatePolicy() -> OutputSampleRatePolicy {
        if let stored = defaults.string(forKey: Keys.outputSampleRatePolicy),
           let policy = OutputSampleRatePolicy(rawValue: stored) {
            return policy
        }
        return AudioEngineConfiguration.default.outputSampleRatePolicy
    }

    public func setFixedOutputSampleRate(_ rate: Double) {
        defaults.set(rate, forKey: Keys.fixedOutputSampleRate)
    }

    /// The stored fixed rate when it is one Settings offers, otherwise the
    /// default.
    public func fixedOutputSampleRate() -> Double {
        if let stored = defaults.object(forKey: Keys.fixedOutputSampleRate) as? Double,
           OutputSampleRatePolicy.fixedRateChoices.contains(stored) {
            return stored
        }
        return AudioEngineConfiguration.default.fixedOutputSampleRate
    }

    public func setPositiveGainEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Keys.positiveGainEnabled)
    }

    public func isPositiveGainEnabled() -> Bool {
        defaults.object(forKey: Keys.positiveGainEnabled) as? Bool
            ?? AudioEngineConfiguration.default.positiveGainEnabled
    }

    public func setHeadroomEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Keys.headroomEnabled)
    }

    public func isHeadroomEnabled() -> Bool {
        defaults.object(forKey: Keys.headroomEnabled) as? Bool
            ?? AudioEngineConfiguration.default.headroomEnabled
    }

    public func setGaplessEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Keys.enableGapless)
    }

    public func isGaplessEnabled() -> Bool {
        // Check if key exists, default to true if not set
        if defaults.object(forKey: Keys.enableGapless) == nil {
            return true
        }
        return defaults.bool(forKey: Keys.enableGapless)
    }

    // MARK: - Equalizer Configuration

    public func setEqualizerConfiguration(_ configuration: EqualizerConfiguration) {
        if let data = try? JSONEncoder().encode(configuration) {
            defaults.set(data, forKey: Keys.equalizerConfiguration)
        }
    }

    public func equalizerConfiguration() -> EqualizerConfiguration {
        guard let data = defaults.data(forKey: Keys.equalizerConfiguration),
              let config = try? JSONDecoder().decode(EqualizerConfiguration.self, from: data) else {
            return .default
        }
        return config
    }
}
