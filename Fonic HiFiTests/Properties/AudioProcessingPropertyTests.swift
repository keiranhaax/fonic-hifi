import Foundation
@testable import Fonic_HiFi
import XCTest

/// Property tests for the audio-processing clusters: the equalizer preamp and presets (P-EQ-*),
/// engine selection (P-ENG-01), the gain stage plan (P-GAIN-01) and the loudness meter (P-LDN-*).
@MainActor
final class AudioProcessingPropertyTests: XCTestCase {
    // MARK: - P-EQ-01 preamp

    private struct EqualizerInput {
        var gains: [Float]
        var bandwidths: [Float]
        var sampleRate: Double
        var probeSeeds: [Double]
    }

    private static let bandFrequencies: [Float] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    private static let preampSampleRates: [Double] = AVAudioEngineConfig.commonSampleRates + [22_050, 32_000]

    /// A third of the curves only cut, and three in five run at a rate whose Nyquist sits close
    /// to the top bands, so the cases the preamp exists for are common rather than rare.
    private static func equalizerInput(using generator: inout QueueSeededRandomNumberGenerator) -> EqualizerInput {
        let cutOnly = Int.random(in: 0 ..< 3, using: &generator) == 0
        let lowRate = Int.random(in: 0 ..< 5, using: &generator) < 3
        return EqualizerInput(
            gains: bandFrequencies.map { _ in
                if Int.random(in: 0 ..< 3, using: &generator) == 0 { return 0 }
                let gain = (Float.random(in: -12 ... 12, using: &generator) * 2).rounded() / 2
                return cutOnly ? -abs(gain) : gain
            },
            bandwidths: bandFrequencies.map { _ in Float.random(in: 0.05 ... 5, using: &generator) },
            sampleRate: lowRate ? [22_050, 32_000, 44_100].pick(using: &generator) : preampSampleRates.pick(using: &generator),
            probeSeeds: (0 ..< 32).map { _ in Double.random(in: 0 ... 1, using: &generator) }
        )
    }

    /// Whether the curve raises a band at or above half the Nyquist frequency, where the
    /// response peak moves with the sample rate.
    private static func boostsNearNyquist(_ input: EqualizerInput) -> Bool {
        zip(bandFrequencies, input.gains).contains { frequency, gain in
            gain > 0 && Double(frequency) * 2 >= input.sampleRate / 2
        }
    }

    private static func configuration(for input: EqualizerInput, isEnabled: Bool = true) -> EqualizerConfiguration {
        EqualizerConfiguration(
            bands: zip(bandFrequencies, zip(input.gains, input.bandwidths)).map { frequency, shape in
                EQBand(frequency: frequency, gain: shape.0, bandwidth: shape.1)
            },
            isEnabled: isEnabled
        )
    }

    /// P-EQ-01: the automatic preamp negates the peak of the combined band response. For any
    /// band gains, bandwidths and sample rate, the response of the cascade plus the preamp stays
    /// at or below 0 dB at every frequency from DC to Nyquist, so boosting a band cannot clip.
    func testPreampKeepsTheCombinedResponseAtOrBelowZeroEverywhere() async {
        let rates = PropertyHitRates(["needsPreamp", "boostNearNyquist"])
        await forAll({ generator in Self.equalizerInput(using: &generator) }, { input in
            let configuration = Self.configuration(for: input)
            let preamp = Double(configuration.preampGain(sampleRate: input.sampleRate))
            let nyquist = input.sampleRate / 2
            rates.beginCase()
            rates.hit("needsPreamp", when: preamp < 0)
            rates.hit("boostNearNyquist", when: Self.boostsNearNyquist(input))
            let probes = [0, nyquist]
                + input.probeSeeds.map { pow(nyquist, $0) }
                + configuration.bands.map { Double($0.frequency) }.filter { $0 < nyquist }
            for frequency in probes {
                let gain = configuration.combinedGain(atFrequency: frequency, sampleRate: input.sampleRate) + preamp
                try require(
                    gain <= 1e-4,
                    "combined response peaks \(gain) dB above 0 at \(frequency) Hz (preamp \(preamp) dB, \(input.sampleRate) Hz)"
                )
            }
        })
        rates.assertReached()
    }

    /// P-EQ-01: the preamp is a pure reduction. It is finite and never positive, zero for a curve
    /// that only cuts, no deeper than the sum of the boosts, independent of the enabled switch,
    /// and the conservative value covers every common rate.
    func testPreampIsABoundedReductionThatDependsOnlyOnTheBands() async {
        let rates = PropertyHitRates(["cutOnly", "needsPreamp"])
        await forAll({ generator in Self.equalizerInput(using: &generator) }, { input in
            let configuration = Self.configuration(for: input)
            let preamp = configuration.preampGain(sampleRate: input.sampleRate)
            rates.beginCase()
            rates.hit("needsPreamp", when: preamp < 0)
            try require(preamp.isFinite && preamp <= 0, "preamp \(preamp) is not a finite reduction")
            let boosts = configuration.bands.reduce(0) { $0 + max(0, $1.gain) }
            try require(preamp >= -boosts - 1e-3, "preamp \(preamp) is deeper than the sum of boosts \(boosts)")
            if configuration.bands.allSatisfy({ $0.gain <= 0 }) {
                rates.hit("cutOnly")
                try require(preamp == 0, "a cut-only curve got preamp \(preamp)")
            }
            try require(
                Self.configuration(for: input, isEnabled: false).preampGain(sampleRate: input.sampleRate) == preamp,
                "the preamp depends on the enabled switch"
            )
            for rate in AVAudioEngineConfig.commonSampleRates {
                try require(
                    configuration.preampGain <= configuration.preampGain(sampleRate: rate),
                    "the conservative preamp does not cover \(rate) Hz"
                )
            }
        })
        rates.assertReached()
    }

    // MARK: - P-EQ-02 presets

    /// P-EQ-02: applying a preset replaces the bands and keeps the enabled switch exactly as it
    /// was, and resetting to Flat zeroes every band without touching the switch.
    func testApplyingAPresetKeepsTheEnabledSwitch() async {
        let rates = PropertyHitRates(["enabled", "disabled"])
        await forAll({ generator in
            (
                Self.equalizerInput(using: &generator),
                Bool.random(using: &generator),
                EqualizerConfiguration.presets.keys.sorted().pick(using: &generator)
            )
        }, { input, isEnabled, presetName in
            let current = Self.configuration(for: input, isEnabled: isEnabled)
            rates.beginCase()
            rates.hit("enabled", when: isEnabled)
            rates.hit("disabled", when: !isEnabled)
            let applied = try XCTUnwrap(EqualizerPresetSelection.configuration(applyingPreset: presetName, to: current))
            try require(applied.isEnabled == isEnabled, "applying \(presetName) changed the enabled switch")
            try require(applied.bands == EqualizerConfiguration.presets[presetName]?.bands, "\(presetName) did not replace the bands")
            try require(applied.presetName == presetName, "the preset name was not recorded")

            let reset = EqualizerPresetSelection.flat(keeping: current)
            try require(reset.isEnabled == isEnabled, "reset changed the enabled switch")
            try require(reset.bands.allSatisfy { $0.gain == 0 }, "reset left a band raised or cut")
        })
        rates.assertReached()
    }

    // MARK: - P-ENG-01 engine selection

    private struct EngineSelectionInput {
        var storedPreference: String?
        var isAvailable: [AudioEngineType: Bool]
        var format: AudioFormat
        var equalizerEnabled: Bool
    }

    /// Three in four cases are steered into one of the rule's branches (a preference both engines
    /// can honor, a preference the EQ rules out while the default plays, a default that cannot
    /// play so AudioKit must step in); the rest are fully random.
    private static func engineSelectionInput(using generator: inout QueueSeededRandomNumberGenerator) -> EngineSelectionInput {
        var input = EngineSelectionInput(
            storedPreference: [nil, "", "AVAudioEngine", "AudioKitEngine", "AudioKit", "garbage"].pick(using: &generator),
            isAvailable: [
                .avAudioEngine: Int.random(in: 0 ..< 5, using: &generator) != 0,
                .audioKitEngine: Int.random(in: 0 ..< 5, using: &generator) != 0,
            ],
            format: AudioFormat.allCases.pick(using: &generator),
            equalizerEnabled: Bool.random(using: &generator)
        )
        let playableByBoth: [AudioFormat] = [.flac, .wav, .mp3]
        switch Int.random(in: 0 ..< 4, using: &generator) {
        case 0:
            input.storedPreference = ["AVAudioEngine", "AudioKitEngine", "AudioKit"].pick(using: &generator)
            input.isAvailable = [.avAudioEngine: true, .audioKitEngine: true]
            input.format = playableByBoth.pick(using: &generator)
            input.equalizerEnabled = false
        case 1:
            input.storedPreference = ["AudioKitEngine", "AudioKit"].pick(using: &generator)
            input.isAvailable = [.avAudioEngine: true, .audioKitEngine: true]
            input.format = playableByBoth.pick(using: &generator)
            input.equalizerEnabled = true
        case 2:
            input.isAvailable = [.avAudioEngine: false, .audioKitEngine: true]
            input.format = playableByBoth.pick(using: &generator)
            input.equalizerEnabled = false
        default:
            break
        }
        return input
    }

    /// P-ENG-01: an explicit preference that can play the file and meet the EQ need wins;
    /// otherwise the default engine is used whenever it can; AudioKit is only a fallback when it
    /// cannot. A usable engine is never passed over for an unusable one, performance mode does not
    /// pick the engine, and selecting never writes a preference.
    func testEngineSelectionHonorsAUsablePreferenceThenTheDefault() async {
        let rates = PropertyHitRates(["preferenceWon", "defaultOverUnusablePreference", "fallbackUsed"])
        await forAll({ generator in Self.engineSelectionInput(using: &generator) }, { input in
            rates.beginCase()
            let suiteName = "property-engine-\(UUID().uuidString)"
            let preferences = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { preferences.removePersistentDomain(forName: suiteName) }
            if let stored = input.storedPreference {
                preferences.set(stored, forKey: AudioEnginePreference.storageKey)
            }
            let factory = AudioEngineFactory(preferences: preferences)
            for (engine, isAvailable) in input.isAvailable {
                factory.registerEngine(engine, isAvailable: isAvailable)
            }
            let usable = { (engine: AudioEngineType) in
                input.isAvailable[engine] == true && engine.canHandle(input.format) && (!input.equalizerEnabled || engine.supportsEQ)
            }
            let selected = PerformanceMode.allCases.map {
                factory.selectEngineType(
                    for: input.format,
                    configuration: AudioEngineConfiguration(performanceMode: $0, equalizerEnabled: input.equalizerEnabled)
                )
            }
            try require(Set(selected).count == 1, "performance mode changed the engine: \(selected)")
            let engine = selected[0]

            if case let .requested(preferred) = AudioEnginePreference(storedValue: input.storedPreference), usable(preferred) {
                rates.hit("preferenceWon")
                try require(engine == preferred, "a usable preference \(preferred) lost to \(engine)")
            } else if usable(AudioEnginePreference.defaultEngine) {
                if case .requested = AudioEnginePreference(storedValue: input.storedPreference) { rates.hit("defaultOverUnusablePreference") }
                try require(engine == AudioEnginePreference.defaultEngine, "the usable default lost to \(engine)")
            } else if AudioEngineType.allCases.contains(where: usable) {
                rates.hit("fallbackUsed")
                try require(usable(engine), "selected unusable \(engine) while another engine could play")
            }
            if [nil, "", "garbage"].contains(input.storedPreference) {
                try require(
                    preferences.string(forKey: AudioEnginePreference.storageKey) == input.storedPreference,
                    "selection wrote a preference"
                )
            }
        })
        rates.assertReached()
    }

    // MARK: - P-GAIN-01 gain stage

    private struct GainInput {
        var requestedDB: Float
        var truePeak: Float?
        var context: GainStagePolicy.Context
        var otherEqualizerEnabled: Bool
        var otherPlaybackRate: Double
    }

    /// Two in five requests attenuate, two in five ask for a boost, and one in five is zero or not a number.
    private static func requestedGain(using generator: inout QueueSeededRandomNumberGenerator) -> Float {
        switch Int.random(in: 0 ..< 5, using: &generator) {
        case 0, 1: Float.random(in: -20 ..< 0, using: &generator)
        case 2, 3: Float.random(in: 0.01 ... 20, using: &generator)
        default: [Float.nan, Float.infinity, -Float.infinity, 0].pick(using: &generator)
        }
    }

    /// P-GAIN-01: with Raise Quiet Tracks and headroom both off, the gain stage renders exactly
    /// the requested attenuation: no boost, no headroom, the trim at most unity, and the same
    /// plan whatever the EQ, playback rate, engine, channel layout or measured peak say.
    func testGainStageWithBoostAndHeadroomOffRendersTheRequestedAttenuation() async {
        let rates = PropertyHitRates(["attenuating", "positiveRequest", "nonFiniteRequest"], relaxed: ["nonFiniteRequest": 0.05])
        await forAll({ generator in
            GainInput(
                requestedDB: Self.requestedGain(using: &generator),
                truePeak: Bool.random(using: &generator) ? Float.random(in: -12 ... 3, using: &generator) : nil,
                context: GainStagePolicy.Context(
                    positiveGainEnabled: false,
                    engineSupportsBoost: Bool.random(using: &generator),
                    channelCount: [nil, 1, 2, 6].pick(using: &generator),
                    headroomEnabled: false,
                    equalizerEnabled: Bool.random(using: &generator),
                    playbackRate: [1, 0.75, 1.25].pick(using: &generator)
                ),
                otherEqualizerEnabled: Bool.random(using: &generator),
                otherPlaybackRate: [1, 0.5, 2].pick(using: &generator)
            )
        }, { input in
            let plan = GainStagePolicy.plan(requestedDB: input.requestedDB, truePeakDBTP: input.truePeak, context: input.context)
            let expected = input.requestedDB.isFinite ? min(0, input.requestedDB) : 0
            rates.beginCase()
            rates.hit("attenuating", when: expected < 0)
            rates.hit("positiveRequest", when: input.requestedDB.isFinite && input.requestedDB > 0)
            rates.hit("nonFiniteRequest", when: !input.requestedDB.isFinite)
            if !input.requestedDB.isFinite {
                try require(plan == .unity, "non-finite request produced a gain or a limit: \(plan)")
            }
            try require(plan.appliedDB == expected && plan.trimDB == expected, "rendered \(plan.trimDB) dB for a request of \(input.requestedDB) dB")
            try require(plan.boostDB == 0 && plan.headroomDB == 0 && !plan.limiterEngaged, "boost or headroom with both options off")
            let other = GainStagePolicy.Context(
                positiveGainEnabled: false,
                engineSupportsBoost: input.context.engineSupportsBoost,
                channelCount: input.context.channelCount,
                headroomEnabled: false,
                equalizerEnabled: input.otherEqualizerEnabled,
                playbackRate: input.otherPlaybackRate
            )
            try require(
                GainStagePolicy.plan(requestedDB: input.requestedDB, truePeakDBTP: input.truePeak, context: other) == plan,
                "the plan changed with the EQ or the playback rate"
            )
        })
        rates.assertReached()
    }

    // MARK: - P-LDN-01 hop grid

    private struct GridInput {
        var sampleRate: Double
        var burstHop: Int
        var burstExtraFrames: Int
    }

    private static func gridFrame(hops: Int, sampleRate: Double) -> Int {
        Int((Double(hops) * sampleRate * LoudnessMeter.hopDuration).rounded())
    }

    /// P-LDN-01: loudness blocks sit on the exact 100 ms sample-clock grid at any rate, with no
    /// drift from rounding a fixed hop length (1,103 frames is 100.045 ms at 11,025 Hz). Silence
    /// up to hop `k` and a burst from the first frame of hop `k` leaves exactly blocks 0 ... k-4
    /// silent, so block `k-3` is the first to carry the burst however late it starts.
    func testLoudnessBlocksStayOnTheHundredMillisecondGrid() async {
        let rates = PropertyHitRates(["fractionalHopLate"], minimumShare: 0.25)
        await forAll(cases: 40, { generator in
            // 11,025 and 12,345 Hz have a hop of 1,102.5 and 1,234.5 frames, the rates where a
            // rounded fixed hop length drifts; they take half the cases, late bursts three in five.
            let sampleRate = Bool.random(using: &generator)
                ? ([11_025, 12_345] as [Double]).pick(using: &generator)
                : ([8_000, 22_050, 44_100, 48_000, 96_000] as [Double]).pick(using: &generator)
            let late = Int.random(in: 0 ..< 5, using: &generator) < 3
            return GridInput(
                sampleRate: sampleRate,
                burstHop: late ? Int.random(in: 2_300 ... 2_700, using: &generator) : Int.random(in: 4 ... 300, using: &generator),
                burstExtraFrames: Int.random(in: 0 ..< 1_000, using: &generator)
            )
        }, { input in
            let meter = try XCTUnwrap(LoudnessMeter(sampleRate: input.sampleRate, channelCount: 1))
            let silentFrames = Self.gridFrame(hops: input.burstHop, sampleRate: input.sampleRate)
            let burstFrames = Int(input.sampleRate * 0.6) + input.burstExtraFrames
            rates.beginCase()
            rates.hit("fractionalHopLate", when: (input.sampleRate * LoudnessMeter.hopDuration).truncatingRemainder(dividingBy: 1) != 0 && input.burstHop > 2_200)
            let burst = (0 ..< burstFrames).map { 0.5 * Float(cos(2 * Double.pi * 1_000 * Double($0) / input.sampleRate)) }
            meter.process(channels: [[Float](repeating: 0, count: silentFrames) + burst])
            let momentary = meter.finish().momentaryLUFS

            let firstLoud = momentary.firstIndex { $0.isFinite }
            try require(
                firstLoud == input.burstHop - 3,
                "the burst at hop \(input.burstHop) first shows in block \(String(describing: firstLoud)), expected \(input.burstHop - 3)"
            )
            try require(
                momentary.prefix(input.burstHop - 3).allSatisfy { $0 == -.infinity },
                "a block before the burst was not silent"
            )
        })
        rates.assertReached()
    }

    private struct SignalInput {
        var sampleRate: Double
        var channelCount: Int
        var frameCount: Int
        var chunkSeed: UInt64
        var noiseSeed: UInt64
    }

    /// P-LDN-01: every frame is accounted for. The measured duration is the frame count over the
    /// rate, the momentary curve has one block per hop from the fourth hop on with the trailing
    /// partial hop counted, and the split of the input into chunks changes nothing.
    func testLoudnessCurveCountsTheTrailingPartialHopAndIgnoresChunking() async {
        let rates = PropertyHitRates(["partialTail", "endsOnGrid", "underFourHops"])
        await forAll(cases: 60, { generator in
            let sampleRate = ([8_000, 11_025, 22_050, 44_100, 48_000] as [Double]).pick(using: &generator)
            // A third of the signals end exactly on a hop boundary and a fifth are shorter than a
            // 400 ms block, the two edges where an off-by-one hop count shows.
            let frameCount: Int = switch Int.random(in: 0 ..< 5, using: &generator) {
            case 0, 1: Self.gridFrame(hops: Int.random(in: 0 ... 20, using: &generator), sampleRate: sampleRate)
            case 2: Int.random(in: 0 ... Self.gridFrame(hops: 4, sampleRate: sampleRate), using: &generator)
            default: Int.random(in: 0 ... Int(sampleRate * 2), using: &generator)
            }
            return SignalInput(
                sampleRate: sampleRate,
                channelCount: Int.random(in: 1 ... 2, using: &generator),
                frameCount: frameCount,
                chunkSeed: generator.next(),
                noiseSeed: generator.next()
            )
        }, { input in
            var noise = QueueSeededRandomNumberGenerator(seed: input.noiseSeed)
            let channels = (0 ..< input.channelCount).map { _ in
                (0 ..< input.frameCount).map { _ in Float.random(in: -0.2 ... 0.2, using: &noise) }
            }
            let whole = try XCTUnwrap(LoudnessMeter(sampleRate: input.sampleRate, channelCount: input.channelCount))
            whole.process(channels: channels)
            let wholeResult = whole.finish()

            let chunked = try XCTUnwrap(LoudnessMeter(sampleRate: input.sampleRate, channelCount: input.channelCount))
            var chunker = QueueSeededRandomNumberGenerator(seed: input.chunkSeed)
            var offset = 0
            while offset < input.frameCount {
                let length = min(Int.random(in: 1 ... 9_000, using: &chunker), input.frameCount - offset)
                chunked.process(channels: channels.map { Array($0[offset ..< offset + length]) })
                offset += length
            }
            let chunkedResult = chunked.finish()

            var completeHops = 0
            while Self.gridFrame(hops: completeHops + 1, sampleRate: input.sampleRate) <= input.frameCount { completeHops += 1 }
            let hasTail = input.frameCount > Self.gridFrame(hops: completeHops, sampleRate: input.sampleRate)
            let hopCount = completeHops + (hasTail ? 1 : 0)
            rates.beginCase()
            rates.hit("partialTail", when: hasTail)
            rates.hit("endsOnGrid", when: !hasTail)
            rates.hit("underFourHops", when: hopCount < 4)
            try require(
                wholeResult.momentaryLUFS.count == (hopCount >= 4 ? hopCount - 3 : 0),
                "\(wholeResult.momentaryLUFS.count) blocks for \(hopCount) hops"
            )
            try require(
                abs(wholeResult.duration - Double(input.frameCount) / input.sampleRate) < 1e-9,
                "duration \(wholeResult.duration) for \(input.frameCount) frames"
            )
            try require(chunkedResult.momentaryLUFS.count == wholeResult.momentaryLUFS.count, "chunking changed the block count")
            for (left, right) in zip(wholeResult.momentaryLUFS, chunkedResult.momentaryLUFS) {
                try require(left == right || abs(left - right) < 1e-3, "chunking changed a block: \(left) against \(right)")
            }
            try require(
                wholeResult.integratedLUFS == chunkedResult.integratedLUFS || abs(wholeResult.integratedLUFS - chunkedResult.integratedLUFS) < 1e-3,
                "chunking changed the integrated loudness"
            )
        })
        rates.assertReached()
    }
}
