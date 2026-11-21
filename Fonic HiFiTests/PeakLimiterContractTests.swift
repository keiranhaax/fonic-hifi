import AudioToolbox
import AVFoundation
import XCTest

/// Pins the facts the native engine's per-chain peak limiter relies on, by
/// rendering Apple's `kAudioUnitSubType_PeakLimiter` offline in the iOS
/// runtime: bypass is a sample-identical passthrough with no delay, latency is
/// the attack time, an engaged limiter below its ceiling only delays and
/// scales, and its output never exceeds full scale. If Apple changes the unit,
/// these fail before anyone hears it. Simulator results do not prove device
/// behavior.
@MainActor
final class PeakLimiterContractTests: XCTestCase {
    /// The adapter's lookahead (and therefore its latency), in seconds.
    private static let attackTime: AUValue = 0.005
    private static let sampleRate: Double = 44_100

    func testPeakLimiterInstantiatesAndItsParameterAddressesResolve() throws {
        let limiter = Self.makeLimiter()

        XCTAssertEqual(limiter.audioComponentDescription.componentType, kAudioUnitType_Effect)
        XCTAssertEqual(limiter.audioComponentDescription.componentSubType, kAudioUnitSubType_PeakLimiter)
        for address in [kLimiterParam_AttackTime, kLimiterParam_DecayTime, kLimiterParam_PreGain] {
            XCTAssertNotNil(Self.parameter(address, of: limiter), "Parameter \(address) must resolve")
        }
    }

    func testRuntimeRangesContainTheChosenAttackReleaseAndBoost() throws {
        let limiter = Self.makeLimiter()
        let attack = try XCTUnwrap(Self.parameter(kLimiterParam_AttackTime, of: limiter))
        let release = try XCTUnwrap(Self.parameter(kLimiterParam_DecayTime, of: limiter))
        let preGain = try XCTUnwrap(Self.parameter(kLimiterParam_PreGain, of: limiter))
        let report = """
        attack=\(attack.minValue)...\(attack.maxValue) default=\(attack.value) unit=\(attack.unitName ?? "-")
        release=\(release.minValue)...\(release.maxValue) default=\(release.value) name=\(release.displayName)
        pre_gain=\(preGain.minValue)...\(preGain.maxValue) default=\(preGain.value)
        """
        attach(report, name: "Peak limiter parameter tree")

        XCTAssertLessThanOrEqual(attack.minValue, Self.attackTime, report)
        XCTAssertGreaterThanOrEqual(attack.maxValue, Self.attackTime, report)
        XCTAssertGreaterThan(release.maxValue, release.minValue, report)
        XCTAssertLessThanOrEqual(preGain.minValue, 0, report)
        XCTAssertGreaterThanOrEqual(preGain.maxValue, 12, "The +12 dB policy maximum must be reachable\n\(report)")

        attack.value = Self.attackTime
        release.value = release.maxValue
        XCTAssertEqual(attack.value, Self.attackTime, accuracy: 1e-6)
        XCTAssertEqual(release.value, release.maxValue, accuracy: 1e-6)
    }

    func testLatencyEqualsTheAttackTimeAndIsUnchangedWhileBypassed() throws {
        var report = ""
        for sampleRate in [44_100.0, 96_000.0] {
            let limiter = Self.makeLimiter(preGainDB: 0)
            let graph = try OfflineLimiterGraph(format: Self.format(sampleRate: sampleRate), limiter: limiter)

            limiter.bypass = false
            let engaged = limiter.latency
            limiter.bypass = true
            let bypassed = limiter.latency
            let tailTime = limiter.withAUAudioUnit { $0.tailTime }
            withExtendedLifetime(graph) {}
            report += "rate=\(sampleRate) engaged=\(engaged) bypassed=\(bypassed) tail=\(tailTime)\n"

            XCTAssertEqual(engaged, TimeInterval(Self.attackTime), accuracy: 1 / sampleRate, report)
            XCTAssertEqual(bypassed, engaged, accuracy: 1e-9, "A bypassed node still reports its latency\n\(report)")
        }
        attach(report, name: "Peak limiter latency")
    }

    func testBypassedLimiterIsSampleIdenticalWithZeroDelay() throws {
        let fiveOne = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let formats = try [
            Self.format(sampleRate: Self.sampleRate, channels: 2),
            Self.format(sampleRate: Self.sampleRate, channels: 1),
            AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: fiveOne),
        ]
        var report = ""
        for format in formats {
            let input = try Self.tone(format: format, frames: 8_192, amplitude: 0.5)
            let reference = try OfflineLimiterGraph(format: format, limiter: nil).render(input)
            let limiter = Self.makeLimiter(preGainDB: 0)
            limiter.bypass = true
            let output = try OfflineLimiterGraph(format: format, limiter: limiter).render(input)

            let difference = Self.maximumDifference(output, reference, delay: 0)
            report += "channels=\(format.channelCount) rate=\(format.sampleRate) max_difference=\(difference)\n"
            XCTAssertEqual(difference, 0, "Bypass must be a sample-identical passthrough\n\(report)")
        }
        attach(report, name: "Peak limiter bypass transparency")
    }

    func testEngagedLimiterWithoutPreGainOnlyDelaysBelowTheCeiling() throws {
        let format = try Self.format(sampleRate: Self.sampleRate)
        let input = try Self.tone(format: format, frames: 8_192, amplitude: 0.5)
        let reference = try OfflineLimiterGraph(format: format, limiter: nil).render(input)
        let limiter = Self.makeLimiter(preGainDB: 0)
        let graph = try OfflineLimiterGraph(format: format, limiter: limiter)
        let output = try graph.render(input)

        let latencyFrames = limiter.latency * format.sampleRate
        let delay = Self.bestDelay(output, reference, around: latencyFrames)
        let difference = Self.maximumDifference(output, reference, delay: delay)
        let leadingPeak = Self.peak(output, frames: 0 ..< delay)
        let report = """
        latency_seconds=\(limiter.latency) latency_frames=\(latencyFrames) measured_delay=\(delay)
        leading_peak=\(leadingPeak) max_difference_after_delay=\(difference)
        """
        attach(report, name: "Peak limiter transparency below the ceiling")

        XCTAssertLessThanOrEqual(abs(Double(delay) - latencyFrames), 1, report)
        XCTAssertEqual(leadingPeak, 0, "The lookahead emits silence first\n\(report)")
        XCTAssertLessThanOrEqual(difference, 1e-6, report)
    }

    func testPreGainBelowTheCeilingIsAnExactLevelChange() throws {
        let format = try Self.format(sampleRate: Self.sampleRate)
        var report = ""
        for (preGainDB, amplitude) in [(Float(6), Float(0.2)), (Float(12), Float(0.1))] {
            let input = try Self.tone(format: format, frames: 8_192, amplitude: amplitude)
            let gain = Float(pow(10, Double(preGainDB) / 20))
            let reference = try OfflineLimiterGraph(format: format, limiter: nil).render(input).map { channel in
                channel.map { $0 * gain }
            }
            let limiter = Self.makeLimiter(preGainDB: preGainDB)
            let output = try OfflineLimiterGraph(format: format, limiter: limiter).render(input)

            let delay = Self.bestDelay(output, reference, around: limiter.latency * format.sampleRate)
            let difference = Self.maximumDifference(output, reference, delay: delay)
            report += "pre_gain=\(preGainDB) input_peak=\(amplitude) delay=\(delay) max_difference=\(difference)\n"
            XCTAssertLessThanOrEqual(difference, 1e-5, report)
        }
        attach(report, name: "Peak limiter pre-gain below the ceiling")
    }

    func testBoostedBurstNeverExceedsFullScale() throws {
        let format = try Self.format(sampleRate: Self.sampleRate)
        let silenceFrames = 4_410
        let input = try Self.tone(format: format, frames: 22_050, amplitude: 0.5, startFrame: silenceFrames)
        let limiter = Self.makeLimiter(preGainDB: 12)
        let output = try OfflineLimiterGraph(format: format, limiter: limiter).render(input)

        let peak = Self.peak(output, frames: 0 ..< output[0].count)
        let burstOnset = silenceFrames ..< silenceFrames + 1_024
        let onsetPeak = Self.peak(output, frames: burstOnset)
        let report = """
        pre_gain=12 input_peak_dbfs=\(20 * log10(0.5)) peak=\(peak) peak_dbfs=\(20 * log10(peak)) \
        onset_peak_dbfs=\(20 * log10(onsetPeak))
        """
        attach(report, name: "Peak limiter ceiling")

        XCTAssertLessThanOrEqual(peak, 1, "No sample may exceed full scale\n\(report)")
        XCTAssertGreaterThan(peak, 0.5, "The boost must reach the output\n\(report)")
    }

    func testResetBeforeEngagingEmitsZerosRatherThanStaleAudio() throws {
        let format = try Self.format(sampleRate: Self.sampleRate)
        let block = 4_096
        let input = try Self.tone(format: format, frames: block * 3, amplitude: 0.5)
        let limiter = Self.makeLimiter(preGainDB: 0)
        let graph = try OfflineLimiterGraph(format: format, limiter: limiter)
        try graph.schedule(input)

        _ = try graph.render(frames: block)
        limiter.bypass = true
        let bypassed = try graph.render(frames: block)
        limiter.reset()
        limiter.bypass = false
        let reengaged = try graph.render(frames: block)

        let inputSamples = Self.samples(of: input)
        let bypassDifference = Self.maximumDifference(
            bypassed,
            inputSamples.map { Array($0[block ..< 2 * block]) },
            delay: 0
        )
        let resumedInput = inputSamples.map { Array($0[2 * block ..< 3 * block]) }
        let delay = Self.bestDelay(reengaged, resumedInput, around: limiter.latency * format.sampleRate)
        let leadingPeak = Self.peak(reengaged, frames: 0 ..< delay)
        let resumedDifference = Self.maximumDifference(reengaged, resumedInput, delay: delay)
        let report = """
        delay=\(delay) bypass_difference_from_undelayed_input=\(bypassDifference)
        reengaged_leading_peak=\(leadingPeak) resumed_difference=\(resumedDifference)
        """
        attach(report, name: "Peak limiter reset and engagement")

        XCTAssertEqual(bypassDifference, 0, "Bypass passes the undelayed input, dropping the lookahead\n\(report)")
        XCTAssertEqual(leadingPeak, 0, "A reset limiter emits silence, never stale audio\n\(report)")
        XCTAssertLessThanOrEqual(resumedDifference, 1e-6, report)
    }

    func testStereoChannelsAreLinked() throws {
        let format = try Self.format(sampleRate: Self.sampleRate)
        let quietRatio: Float = 0.1
        let input = try Self.tone(format: format, frames: 22_050, amplitude: 0.5) { channel in
            channel == 0 ? 1 : quietRatio
        }
        let limiter = Self.makeLimiter(preGainDB: 12)
        let output = try OfflineLimiterGraph(format: format, limiter: limiter).render(input)

        let steadyState = 11_025 ..< 22_050
        let gain = Float(pow(10, 12.0 / 20))
        let inputSamples = Self.samples(of: input)
        let delay = Int((limiter.latency * format.sampleRate).rounded())
        let rightReductionDB = 20 * log10(
            Self.rms(output[1], frames: steadyState)
                / (gain * Self.rms(inputSamples[1], frames: steadyState.lowerBound - delay ..< steadyState.upperBound - delay))
        )
        let proportionError = steadyState.reduce(Float(0)) { worst, frame in
            max(worst, abs(output[1][frame] - quietRatio * output[0][frame]))
        }
        let report = "right_channel_reduction_db=\(rightReductionDB) proportion_error=\(proportionError)"
        attach(report, name: "Peak limiter channel linking")

        XCTAssertLessThan(rightReductionDB, -3, "The quiet channel follows the limited one\n\(report)")
        XCTAssertLessThanOrEqual(proportionError, 1e-5, "Both channels share one gain\n\(report)")
    }

    // MARK: - Helpers

    private static func makeLimiter(preGainDB: Float? = nil) -> AVAudioUnitEffect {
        let limiter = AVAudioUnitEffect(
            audioComponentDescription: AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: kAudioUnitSubType_PeakLimiter,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0
            )
        )
        if let preGainDB {
            parameter(kLimiterParam_AttackTime, of: limiter)?.value = attackTime
            if let release = parameter(kLimiterParam_DecayTime, of: limiter) {
                release.value = release.maxValue
            }
            parameter(kLimiterParam_PreGain, of: limiter)?.value = preGainDB
        }
        return limiter
    }

    private static func parameter(
        _ address: AudioUnitParameterID,
        of limiter: AVAudioUnitEffect
    ) -> AUParameter? {
        limiter.withAUAudioUnit { unit in
            unit.parameterTree?.parameter(withAddress: AUParameterAddress(address))
        }
    }

    private static func format(sampleRate: Double, channels: AVAudioChannelCount = 2) throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels))
    }

    /// A 997 Hz tone, silent before `startFrame`. `channelScale` sets each
    /// channel's level relative to `amplitude`.
    private static func tone(
        format: AVAudioFormat,
        frames: Int,
        amplitude: Float,
        startFrame: Int = 0,
        channelScale: (Int) -> Float = { _ in 1 }
    ) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channelData = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0 ..< Int(format.channelCount) {
            let scale = amplitude * channelScale(channel)
            for frame in 0 ..< frames {
                let phase = 2 * Double.pi * 997 * Double(frame - startFrame) / format.sampleRate
                channelData[channel][frame] = frame < startFrame ? 0 : scale * Float(sin(phase))
            }
        }
        return buffer
    }

    private static func samples(of buffer: AVAudioPCMBuffer) -> [[Float]] {
        guard let channelData = buffer.floatChannelData else { return [] }
        return (0 ..< Int(buffer.format.channelCount)).map { channel in
            Array(UnsafeBufferPointer(start: channelData[channel], count: Int(buffer.frameLength)))
        }
    }

    /// The largest sample difference over every channel once `output` is
    /// shifted back by `delay` frames.
    private static func maximumDifference(_ output: [[Float]], _ reference: [[Float]], delay: Int) -> Float {
        zip(output, reference).reduce(Float(0)) { worst, pair in
            let (rendered, expected) = pair
            let count = min(rendered.count - delay, expected.count)
            guard count > 0 else { return .infinity }
            return (0 ..< count).reduce(worst) { max($0, abs(rendered[$1 + delay] - expected[$1])) }
        }
    }

    /// The delay, in frames near `latencyFrames`, that best aligns `output`
    /// with `reference`.
    private static func bestDelay(_ output: [[Float]], _ reference: [[Float]], around latencyFrames: Double) -> Int {
        let center = Int(latencyFrames.rounded())
        return (max(0, center - 4) ... center + 4).min { lhs, rhs in
            maximumDifference(output, reference, delay: lhs) < maximumDifference(output, reference, delay: rhs)
        } ?? center
    }

    private static func peak(_ output: [[Float]], frames: Range<Int>) -> Float {
        output.reduce(Float(0)) { worst, channel in
            frames.reduce(worst) { max($0, abs(channel[$1])) }
        }
    }

    private static func rms(_ samples: [Float], frames: Range<Int>) -> Float {
        let energy = frames.reduce(Float(0)) { $0 + samples[$1] * samples[$1] }
        return (energy / Float(frames.count)).squareRoot()
    }

    private func attach(_ report: String, name: String) {
        let attachment = XCTAttachment(string: report)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// player → [limiter] → main mixer, rendered offline at one format.
@MainActor
private final class OfflineLimiterGraph {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let output: AVAudioPCMBuffer

    init(format: AVAudioFormat, limiter: AVAudioUnitEffect?) throws {
        engine.attach(player)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1_024)
        if let limiter {
            engine.attach(limiter)
            try engine.connectNode(player, to: limiter, format: format)
            try engine.connectNode(limiter, to: engine.mainMixerNode, format: format)
        } else {
            try engine.connectNode(player, to: engine.mainMixerNode, format: format)
        }
        output = try XCTUnwrap(
            AVAudioPCMBuffer(
                pcmFormat: engine.manualRenderingFormat,
                frameCapacity: engine.manualRenderingMaximumFrameCount
            )
        )
        try engine.start()
    }

    /// Schedule `buffer`, render exactly its length, and return every channel.
    func render(_ buffer: AVAudioPCMBuffer) throws -> [[Float]] {
        try schedule(buffer)
        return try render(frames: Int(buffer.frameLength))
    }

    func schedule(_ buffer: AVAudioPCMBuffer) throws {
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        try player.playAudio()
    }

    func render(frames: Int) throws -> [[Float]] {
        var channels = Array(repeating: [Float](), count: Int(output.format.channelCount))
        var remaining = frames
        while remaining > 0 {
            let chunk = AVAudioFrameCount(min(remaining, Int(output.frameCapacity)))
            let status = try engine.renderOffline(chunk, to: output)
            guard status == .success, let channelData = output.floatChannelData else {
                throw OfflineRenderError(status: status)
            }
            for channel in channels.indices {
                channels[channel].append(
                    contentsOf: UnsafeBufferPointer(start: channelData[channel], count: Int(output.frameLength))
                )
            }
            remaining -= Int(output.frameLength)
        }
        return channels
    }
}

private struct OfflineRenderError: Error {
    let status: AVAudioEngineManualRenderingStatus
}
