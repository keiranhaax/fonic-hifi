import AudioToolbox
import AVFoundation

/// Apple's peak limiter as a stage of the native engine's player chains. Each
/// chain owns one, between time-pitch and its gain node, and keeps it bypassed
/// (a sample-identical passthrough with no delay) unless the chain's track is
/// boosted. Engaged, its Pre-Gain carries the boost and its lookahead holds
/// the result at or below full scale. The runtime parameter ranges differ from
/// the header comments, so every value is clamped to its parameter's range.
enum PeakLimiter {
    /// 5 ms lookahead. The attack time is also the unit's latency, so it is
    /// written only while the chain is silent.
    static let attackTime: AUValue = 0.005

    /// The unit misbehaves with more than two channels (measured with six),
    /// so wider files are never boosted.
    static let maximumBoostChannelCount: AVAudioChannelCount = 2

    static func makeNode() -> AVAudioUnitEffect {
        let node = makeUnconfiguredNode()
        node.bypass = true
        setParameters(of: node, preGainDB: 0)
        return node
    }

    /// The unit with Apple's defaults, engaged.
    static func makeUnconfiguredNode() -> AVAudioUnitEffect {
        AVAudioUnitEffect(
            audioComponentDescription: AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: kAudioUnitSubType_PeakLimiter,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0
            )
        )
    }

    /// The boost a chain may render, in dB: a positive, finite request for a
    /// file of at most two channels; anything else renders none.
    static func admittedBoost(_ boostDB: Float, channelCount: AVAudioChannelCount?) -> Float {
        guard boostDB.isFinite, boostDB > 0,
              let channelCount, channelCount <= maximumBoostChannelCount
        else {
            return 0
        }
        return boostDB
    }

    /// Write the attack time, the release at its runtime maximum, and the
    /// Pre-Gain. Changing the attack moves the chain's latency, so call this
    /// only on a silent chain.
    static func setParameters(of node: AVAudioUnitEffect, preGainDB: Float) {
        node.withAUAudioUnit { unit in
            guard let tree = unit.parameterTree else { return }
            setClamped(tree.parameter(withAddress: AUParameterAddress(kLimiterParam_AttackTime)), to: attackTime)
            if let release = tree.parameter(withAddress: AUParameterAddress(kLimiterParam_DecayTime)) {
                release.value = release.maxValue
            }
            setClamped(tree.parameter(withAddress: AUParameterAddress(kLimiterParam_PreGain)), to: preGainDB)
        }
    }

    /// Change only the Pre-Gain, a plain level step that leaves the latency
    /// alone.
    static func setPreGain(of node: AVAudioUnitEffect, dB preGainDB: Float) {
        node.withAUAudioUnit { unit in
            setClamped(unit.parameterTree?.parameter(withAddress: AUParameterAddress(kLimiterParam_PreGain)), to: preGainDB)
        }
    }

    static func parameter(_ address: AudioUnitParameterID, of node: AVAudioUnitEffect) -> AUParameter? {
        node.withAUAudioUnit { unit in
            unit.parameterTree?.parameter(withAddress: AUParameterAddress(address))
        }
    }

    private static func setClamped(_ parameter: AUParameter?, to value: AUValue) {
        guard let parameter else { return }
        parameter.value = min(max(value, parameter.minValue), parameter.maxValue)
    }
}
