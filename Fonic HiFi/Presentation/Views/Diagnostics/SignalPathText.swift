import Foundation

/// Localized wording for signal-path values. Diagnostics models carry typed
/// values and English text for logs; everything shown or spoken is formatted
/// here, at the display boundary.
enum SignalPathText {
    // MARK: - Stages

    static func stage(_ stage: AudioProcessingStage, locale: Locale = .current) -> String {
        if let detail = stage.detail {
            return self.detail(detail, locale: locale)
        }
        return switch stage.type {
        case .sampleRateConversion: String(localized: "Sample rate conversion")
        case .bitDepthConversion: String(localized: "Bit depth conversion")
        case .channelMixing: String(localized: "Channel mixing")
        case .volumeControl: String(localized: "Digital volume scaling")
        case .equalization: String(localized: "Equalizer")
        case .dynamicsProcessing: String(localized: "Engine graph processing active")
        case .spatialAudio: String(localized: "Spatial Audio processing is enabled")
        case .systemMixer: String(localized: "System audio mixer is active - other apps are playing audio")
        case .movieMode: String(localized: "Movie playback mode - may apply dynamic range processing")
        case .voiceProcessing: String(localized: "Voice/Video chat mode - echo cancellation and noise reduction active")
        case .spokenAudioMode: String(localized: "Spoken audio mode - may apply speech enhancement")
        case .bluetoothCodec: String(localized: "Bluetooth audio codec compression (AAC/SBC)")
        case .replayGain: String(localized: "Replay Gain")
        case .peakLimiter: String(localized: "Peak limiter in path")
        case .headroom: String(localized: "Headroom")
        case .crossfade: String(localized: "Crossfade in progress")
        }
    }

    private static func detail(_ detail: AudioProcessingStageDetail, locale: Locale) -> String {
        switch detail {
        case let .replayGain(db, cappedAtTruePeak):
            let gain = signedDecibels(db, locale: locale)
            return cappedAtTruePeak
                ? String(localized: "Replay Gain \(gain) dB (capped at true peak)")
                : String(localized: "Replay Gain \(gain) dB")
        case let .peakLimiter(peakKnown):
            return peakKnown
                ? String(localized: "Peak limiter in path (measured peak stays below full scale)")
                : String(localized: "Peak limiter engaged (peak level unknown)")
        case let .headroom(db):
            let headroom = Double(db).formatted(.number.precision(.fractionLength(1)).locale(locale))
            return String(localized: "Headroom \(headroom) dB")
        case let .playbackRate(rate):
            return String(localized: "Playback rate \(playbackRate(rate, locale: locale))")
        case let .sampleRateConversion(fromHz, toHz):
            let from = LocalizedFormatters.sampleRateKilohertz(fromHz, locale: locale)
            let to = LocalizedFormatters.sampleRateKilohertz(toHz, locale: locale)
            return String(localized: "Sample rate conversion from \(from) to \(to)")
        case let .channelMixing(from, to):
            return String(localized: "Channel mixing from \(channels(from)) to \(channels(to))")
        case let .volume(level):
            return String(localized: "Digital volume scaling at \(percent(level))")
        }
    }

    // MARK: - Issues

    static func issue(_ issue: ValidationIssue, locale: Locale = .current) -> String {
        guard let cause = issue.cause else { return issue.description }
        switch cause {
        case .sessionProcessing:
            return String(localized: "Audio processing detected in signal path")
        case .otherAudioPlaying:
            return String(localized: "Another app is playing audio")
        case .applicationProcessing:
            return String(localized: "Application audio processing is active")
        case .engineProcessing:
            return String(localized: "Engine-side audio processing is active")
        case let .sampleRateMismatch(sourceHz, outputHz):
            let source = LocalizedFormatters.sampleRateKilohertz(sourceHz, locale: locale)
            let output = LocalizedFormatters.sampleRateKilohertz(outputHz, locale: locale)
            return String(localized: "Sample rate mismatch: source \(source) vs output \(output)")
        case let .bitDepthLimit(sourceBits, outputBits):
            return String(localized: "Bit depth limitation: source \(sourceBits)-bit vs output \(outputBits)-bit")
        case let .channelMismatch(source, output):
            return String(localized: "Channel mismatch: source \(channels(source)) vs output \(channels(output))")
        case let .systemVolume(level):
            return String(localized: "System volume is at \(percent(level)), not 100%")
        case let .applicationVolume(level):
            return String(localized: "App volume is at \(percent(level)), not 100%")
        case .deviceFormatUnsupported:
            return String(localized: "The output device may not support the source format natively")
        case .outputRouteUnverifiable:
            return String(localized: "This output route can't be verified")
        }
    }

    /// The actions that would clear an issue, one sentence each, or none
    /// when no action is known.
    static func resolutions(for issue: ValidationIssue, locale: Locale = .current) -> [String] {
        guard let cause = issue.cause else {
            return issue.suggestedResolution.isEmpty ? [] : [issue.suggestedResolution]
        }
        switch cause {
        case let .sessionProcessing(stages):
            return orderedUnique(stages.compactMap(sessionAction))
        case .otherAudioPlaying:
            return [String(localized: "Pause other audio apps before judging the output.")]
        case let .applicationProcessing(actions):
            return actions.map { applicationAction($0, locale: locale) }
        case .engineProcessing:
            return [String(localized: "Turn off playback-rate, EQ, and gain stages.")]
        case .sampleRateMismatch:
            return [String(localized: "Set the output to follow the source sample rate, or use an output that supports it.")]
        case let .bitDepthLimit(sourceBits, _):
            return [String(localized: "Use a DAC that supports \(sourceBits)-bit audio.")]
        case .channelMismatch:
            return [String(localized: "Use an output with the same channel count as the source.")]
        case .systemVolume:
            return [String(localized: "Set the system volume to 100%.")]
        case .applicationVolume:
            return [String(localized: "Set the app volume to 100%.")]
        case .deviceFormatUnsupported:
            return [String(localized: "Use a DAC that supports the source format natively.")]
        case .outputRouteUnverifiable:
            return [String(localized: "Use wired headphones, a USB DAC, or a line output to assess eligibility.")]
        }
    }

    private static func sessionAction(_ type: ProcessingType) -> String? {
        switch type {
        case .systemMixer:
            String(localized: "Pause other audio apps.")
        case .spatialAudio:
            String(localized: "Turn off Spatial Audio for this output in Control Center.")
        case .voiceProcessing:
            String(localized: "End the call or chat that is using audio.")
        case .bluetoothCodec:
            String(localized: "Use a wired or USB output; Bluetooth always uses a lossy codec.")
        default:
            nil
        }
    }

    static func applicationAction(_ action: ApplicationProcessingAction, locale: Locale = .current) -> String {
        switch action {
        case .disableEqualizer:
            String(localized: "Turn off the equalizer.")
        case .turnOffReplayGain:
            String(localized: "Set Replay Gain to Off.")
        case .turnOffRaiseQuietTracks:
            String(localized: "Turn off Raise Quiet Tracks.")
        case .resetPlaybackRate:
            String(localized: "Set the playback rate to \(playbackRate(1, locale: locale)).")
        case .letCrossfadeFinish:
            String(localized: "Let the crossfade finish.")
        }
    }

    // MARK: - Verdict

    static func mismatchReason(_ reason: BitPerfectMismatchReason) -> String {
        switch reason {
        case .sampleRateMismatch: String(localized: "Sample rate conversion is required")
        case .bitDepthMismatch: String(localized: "Bit depth conversion is required")
        case .channelCountMismatch: String(localized: "Channel configuration doesn't match")
        case .deviceNotCapable: String(localized: "Output device may not support the format")
        case .systemVolumeNotUnity: String(localized: "System volume is not at 100%")
        case .applicationVolumeNotUnity: String(localized: "App volume is not at 100%")
        case .audioProcessingActive: String(localized: "Audio processing is affecting the signal")
        case .formatConversionRequired: String(localized: "Audio format conversion is required")
        case .systemMixerActive: String(localized: "System audio mixer is processing the signal")
        case .exclusiveModeUnavailable: String(localized: "Exclusive audio mode is not available")
        case .bluetoothCompression: String(localized: "Bluetooth audio compression is active")
        case .airplayCompression: String(localized: "AirPlay compression is active")
        case .dspProcessingEnabled: String(localized: "Digital signal processing is enabled")
        case .equalizerActive: String(localized: "Audio equalizer is active")
        case .spatialAudioActive: String(localized: "Spatial audio processing is active")
        case .outputRouteUnverifiable: String(localized: "The output route can't be verified")
        case .unknownIssue: String(localized: "Conversion or processing detected")
        }
    }

    // MARK: - Session negotiation

    /// The negotiator reports why a session went unverified as English text.
    /// Its known reasons are worded here; any other reason is not shown raw.
    static func negotiationUnverified(reason: String) -> String {
        switch reason {
        case "Audio session is not active":
            String(localized: "Session unverified: the audio session is not active")
        case "Audio session reported no sample rate":
            String(localized: "Session unverified: the audio session reported no sample rate")
        case "Negotiation cancelled":
            String(localized: "Session unverified: negotiation was cancelled")
        default:
            String(localized: "Session unverified")
        }
    }

    // MARK: - Route and device

    static func route(_ route: OutputRouteClass) -> String {
        switch route {
        case .builtIn: String(localized: "Built-in speaker")
        case .wiredHeadphones: String(localized: "Wired headphones")
        case .lineOut: String(localized: "Line out")
        case .usbAudio: String(localized: "USB audio")
        case .thunderbolt: String(localized: "Thunderbolt")
        case .bluetooth: String(localized: "Bluetooth")
        case .airPlay: String(localized: "AirPlay")
        case .carAudio: String(localized: "CarPlay")
        case .hdmi: String(localized: "HDMI")
        case .other: String(localized: "Other output")
        }
    }

    static func connection(_ connection: AudioConnectionType) -> String {
        switch connection {
        case .builtin: String(localized: "Built-in")
        case .headphoneJack: String(localized: "Wired headphones")
        case .usb: String(localized: "USB")
        case .bluetooth: String(localized: "Bluetooth")
        case .airPlay: String(localized: "AirPlay")
        case .thunderbolt: String(localized: "Thunderbolt")
        case .lightning: String(localized: "Lightning")
        case .unknown: String(localized: "Unknown connection")
        }
    }

    /// The best rate and depth, in the readout's style: "192 kHz / 24-bit".
    static func deviceCapability(_ device: AudioDevice, locale: Locale = .current) -> String {
        let rate = LocalizedFormatters.sampleRateKilohertz(device.bestSampleRate, locale: locale)
        return "\(rate) / \(bitDepth(Int(device.bestBitDepth)))"
    }

    /// Each depth once, ascending.
    static func bitDepths(_ depths: [UInt16]) -> String {
        Set(depths).sorted().map { bitDepth(Int($0)) }.formatted(.list(type: .and, width: .narrow))
    }

    static func bitDepth(_ bits: Int) -> String {
        String(localized: "\(bits)-bit")
    }

    // MARK: - Values

    static func channels(_ count: Int) -> String {
        switch count {
        case 1: String(localized: "Mono")
        case 2: String(localized: "Stereo")
        default: String(localized: "\(count) channels")
        }
    }

    static func percent(_ level: Float) -> String {
        Double(level).formatted(.percent.precision(.fractionLength(0)))
    }

    private static func signedDecibels(_ db: Float, locale: Locale) -> String {
        Double(db).formatted(.number.precision(.fractionLength(1)).sign(strategy: .always()).locale(locale))
    }

    private static func playbackRate(_ rate: Double, locale: Locale) -> String {
        let number = rate.formatted(.number.precision(.fractionLength(2)).locale(locale))
        return String(localized: "\(number)x")
    }

    private static func orderedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
