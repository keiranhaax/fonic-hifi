import Accelerate
import Foundation

/// Result of measuring one track.
struct LoudnessMeasurement: Sendable, Equatable {
    /// Momentary loudness of each 400 ms block, one block every 100 ms on the
    /// sample clock, in LUFS. Block `i` covers `[i * hop, i * hop + block]`;
    /// when the track does not end on the 100 ms grid, the last block ends
    /// early at the final sample. Silence is `-Float.infinity`.
    let momentaryLUFS: [Float]
    /// Integrated loudness after absolute and relative gating of the
    /// complete blocks, or `-Float.infinity` when nothing passed the
    /// absolute gate.
    let integratedLUFS: Float
    let duration: TimeInterval
}

/// ITU-R BS.1770-4 / EBU R128 meter: K-weighting per channel, 400 ms blocks
/// at 75% overlap for momentary loudness, absolute (-70 LUFS) and relative
/// (-10 LU) gating for the integrated value. Channel powers are summed with
/// the standard weights, so a stereo pair is measured as such rather than as
/// a mono downmix. Runs at whatever sample rate the caller feeds it.
final class LoudnessMeter {
    static let blockDuration: TimeInterval = 0.4
    static let hopDuration: TimeInterval = 0.1
    static let absoluteGateLUFS: Float = -70
    static let relativeGateLU: Float = -10
    private static let blockHops = 4
    private static let loudnessOffset = -0.691

    /// Channel-weighted energy of one hop and the frames it spans.
    private struct Hop {
        let energy: Double
        let frames: Int
    }

    let sampleRate: Double
    let channelCount: Int
    private let channelWeights: [Double]
    private var filters: [vDSP.Biquad<Float>]
    private var hopEnergy: [Double]
    /// Frame where the hop being filled starts and ends. Hop `i` ends at
    /// `round((i + 1) * sampleRate * hopDuration)`, so hops stay on the
    /// 100 ms grid at any rate rather than drifting by the rounding of a
    /// fixed hop length (1,103 frames is 100.045 ms at 11,025 Hz).
    private var hopStartFrame = 0
    private var hopEndFrame: Int
    private var hops: [Hop] = []
    private var framesSeen = 0

    init?(sampleRate: Double, channelCount: Int) {
        guard sampleRate > 0, channelCount > 0 else { return nil }
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        channelWeights = Self.channelWeights(for: channelCount)
        hopEndFrame = max(1, Self.gridFrame(hops: 1, sampleRate: sampleRate))
        hopEnergy = Array(repeating: 0, count: channelCount)
        let coefficients = Self.kWeightingCoefficients(sampleRate: sampleRate)
        var filters: [vDSP.Biquad<Float>] = []
        for _ in 0 ..< channelCount {
            guard let filter = vDSP.Biquad(
                coefficients: coefficients,
                channelCount: 1,
                sectionCount: 2,
                ofType: Float.self
            ) else { return nil }
            filters.append(filter)
        }
        self.filters = filters
    }

    /// Feed planar samples, one array per channel of equal length.
    func process(channels: [[Float]]) {
        guard channels.count == channelCount, let frameCount = channels.first?.count, frameCount > 0 else {
            return
        }
        let weighted = channels.indices.map { channel in
            filters[channel].apply(input: channels[channel])
        }

        var offset = 0
        while offset < frameCount {
            let take = min(hopEndFrame - framesSeen, frameCount - offset)
            for channel in 0 ..< channelCount {
                let energy = weighted[channel][offset ..< offset + take].withUnsafeBufferPointer { vDSP.sumOfSquares($0) }
                hopEnergy[channel] += Double(energy)
            }
            framesSeen += take
            offset += take
            if framesSeen == hopEndFrame {
                emitHop()
            }
        }
    }

    func finish() -> LoudnessMeasurement {
        let duration = Double(framesSeen) / sampleRate
        // The trailing partial hop closes the curve, so its last block reaches
        // the final sample. That block is shorter than 400 ms and stays out of
        // the gated measurement, which uses complete blocks only.
        var hops = self.hops
        let tailFrames = framesSeen - hopStartFrame
        if tailFrames > 0 {
            hops.append(Hop(energy: weightedHopEnergy(), frames: tailFrames))
        }
        guard hops.count >= Self.blockHops else {
            return LoudnessMeasurement(momentaryLUFS: [], integratedLUFS: -.infinity, duration: duration)
        }

        var blockPowers: [Double] = []
        blockPowers.reserveCapacity(hops.count - Self.blockHops + 1)
        for end in Self.blockHops ... hops.count {
            let window = hops[(end - Self.blockHops) ..< end]
            let energy = window.reduce(0) { $0 + $1.energy }
            let frames = window.reduce(0) { $0 + $1.frames }
            blockPowers.append(energy / Double(frames))
        }
        let momentary = blockPowers.map(Self.loudness)

        let completeBlocks = tailFrames > 0 ? blockPowers.dropLast() : blockPowers[...]
        let absolutelyGated = completeBlocks.filter { Self.loudness($0) > Self.absoluteGateLUFS }
        guard !absolutelyGated.isEmpty else {
            return LoudnessMeasurement(momentaryLUFS: momentary, integratedLUFS: -.infinity, duration: duration)
        }
        let relativeThreshold = Self.loudness(Self.mean(absolutelyGated)) + Self.relativeGateLU
        let relativelyGated = absolutelyGated.filter { Self.loudness($0) > relativeThreshold }
        let integrated = relativelyGated.isEmpty ? -Float.infinity : Self.loudness(Self.mean(relativelyGated))
        return LoudnessMeasurement(momentaryLUFS: momentary, integratedLUFS: integrated, duration: duration)
    }

    // MARK: - Helpers

    private func emitHop() {
        hops.append(Hop(energy: weightedHopEnergy(), frames: hopEndFrame - hopStartFrame))
        for channel in 0 ..< channelCount {
            hopEnergy[channel] = 0
        }
        hopStartFrame = hopEndFrame
        hopEndFrame = max(hopStartFrame + 1, Self.gridFrame(hops: hops.count + 1, sampleRate: sampleRate))
    }

    /// Channel-weighted energy accumulated for the hop being filled.
    private func weightedHopEnergy() -> Double {
        (0 ..< channelCount).reduce(0) { $0 + channelWeights[$1] * hopEnergy[$1] }
    }

    /// Frame at which `hops` whole hops end on the 100 ms grid.
    private static func gridFrame(hops: Int, sampleRate: Double) -> Int {
        Int((Double(hops) * sampleRate * hopDuration).rounded())
    }

    static func loudness(_ power: Double) -> Float {
        guard power > 0 else { return -.infinity }
        return Float(loudnessOffset + 10 * log10(power))
    }

    private static func mean(_ values: [Double]) -> Double {
        values.reduce(0, +) / Double(values.count)
    }

    /// BS.1770 channel weights: left, right, and centre at unity, the two
    /// surrounds at +1.5 dB. A low-frequency effects channel, when a layout
    /// carries one, is treated as a full-range channel; the format does not
    /// say which slot it occupies.
    static func channelWeights(for channelCount: Int) -> [Double] {
        (0 ..< channelCount).map { index in
            channelCount >= 5 && (index == 3 || index == 4) ? 1.41 : 1.0
        }
    }

    /// Two biquad sections per BS.1770-4: the high-shelf pre-filter and the
    /// RLB high-pass, each designed for `sampleRate` with the reference
    /// corner frequencies, so the response matches the 48 kHz table within
    /// the warping of the bilinear transform. Layout per section:
    /// b0, b1, b2, a1, a2 with y = Σ b·x − Σ a·y.
    static func kWeightingCoefficients(sampleRate: Double) -> [Double] {
        let shelfFrequency = 1_681.974_450_955_533
        let shelfGainDB = 3.999_843_853_973_347
        let shelfQ = 0.707_175_236_955_419_6
        var k = tan(.pi * shelfFrequency / sampleRate)
        let vh = pow(10.0, shelfGainDB / 20.0)
        let vb = pow(vh, 0.499_666_774_154_541_6)
        let shelfA0 = 1 + k / shelfQ + k * k
        let shelf = [
            (vh + vb * k / shelfQ + k * k) / shelfA0,
            2 * (k * k - vh) / shelfA0,
            (vh - vb * k / shelfQ + k * k) / shelfA0,
            2 * (k * k - 1) / shelfA0,
            (1 - k / shelfQ + k * k) / shelfA0,
        ]

        let highPassFrequency = 38.135_470_876_024_44
        let highPassQ = 0.500_327_037_323_877_3
        k = tan(.pi * highPassFrequency / sampleRate)
        let highPassA0 = 1 + k / highPassQ + k * k
        let highPass = [
            1.0,
            -2.0,
            1.0,
            2 * (k * k - 1) / highPassA0,
            (1 - k / highPassQ + k * k) / highPassA0,
        ]
        return shelf + highPass
    }
}
