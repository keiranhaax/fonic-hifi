import Accelerate
import Foundation

/// ITU-R BS.1770-4 Annex 2 true-peak meter. Each channel is oversampled by
/// a polyphase FIR interpolator until the effective rate reaches 176.4 kHz
/// (4x at 44.1 and 48 kHz, 2x at 88.2 and 96 kHz, none from 176.4 kHz up),
/// and the meter keeps the largest absolute interpolated sample across all
/// channels. Feed it the decoded file at its own rate: a resampled copy has
/// already lost the content that produces inter-sample peaks.
///
/// The interpolator is a Kaiser-windowed sinc (48 taps per phase, beta 7,
/// unity DC gain per phase) rather than the Annex's example table, so one
/// design serves every factor and phase 0 is the input itself: the reading
/// never falls below the sample peak. Up to 0.4535 of the source rate
/// (20 kHz at 44.1 kHz) each phase stays within 0.005 dB of an ideal
/// interpolator. What remains is the Annex's own limit: a sinusoid at `f`
/// can peak between two oversampled points and read up to
/// `-20 log10(cos(pi f / R))` dB low, `R` being the oversampled rate, which is
/// 0.56 dB at 20 kHz for R = 176.4 kHz and 0.17 dB at a quarter of a 4x
/// source rate.
///
/// The file is measured as if silence preceded and followed it, which is how
/// it sounds on its own, so a hard cut at either end can read a little above
/// the body of the track. Filter state carries across `process` calls, and
/// the hot path works in buffers allocated once in `init`.
final class TruePeakMeter {
    static let minimumOversampledRate: Double = 176_400
    /// Bounds the kernel table for very low or malformed source rates.
    static let maximumOversamplingFactor = 16
    static let tapsPerPhase = 48
    static let kaiserBeta = 7.0

    let sampleRate: Double
    let channelCount: Int
    let oversamplingFactor: Int
    private let chunkCapacity: Int
    private let historyLength = TruePeakMeter.tapsPerPhase - 1
    private let lineLength: Int
    /// `oversamplingFactor - 1` phases of `tapsPerPhase` taps, each stored
    /// reversed because `vDSP_conv` correlates.
    private let kernels: UnsafeMutablePointer<Float>
    /// Per channel: the last `historyLength` input frames, then the frames
    /// being measured.
    private let lines: UnsafeMutablePointer<Float>
    private let phaseOutput: UnsafeMutablePointer<Float>
    private var peak: Float = 0
    private var isFinished = false

    init?(sampleRate: Double, channelCount: Int, maximumFrameCount: Int = 16_384) {
        guard sampleRate.isFinite, sampleRate > 0, channelCount > 0, maximumFrameCount > 0 else { return nil }
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        oversamplingFactor = Self.oversamplingFactor(forSampleRate: sampleRate)
        chunkCapacity = maximumFrameCount
        lineLength = historyLength + maximumFrameCount

        let coefficients = Self.interpolationKernels(factor: oversamplingFactor)
        let kernelStorage = UnsafeMutablePointer<Float>.allocate(capacity: max(1, coefficients.count))
        kernelStorage.initialize(repeating: 0, count: max(1, coefficients.count))
        for (index, coefficient) in coefficients.enumerated() {
            kernelStorage[index] = coefficient
        }
        kernels = kernelStorage
        lines = .allocate(capacity: channelCount * lineLength)
        lines.initialize(repeating: 0, count: channelCount * lineLength)
        phaseOutput = .allocate(capacity: maximumFrameCount)
        phaseOutput.initialize(repeating: 0, count: maximumFrameCount)
    }

    deinit {
        kernels.deallocate()
        lines.deallocate()
        phaseOutput.deallocate()
    }

    /// Feed the next frames of one channel. Channels may arrive in any
    /// chunking; each keeps its own filter state. Calls after `finish()` are
    /// ignored.
    func process(_ samples: UnsafeBufferPointer<Float>, channel: Int) {
        guard !isFinished, channel >= 0, channel < channelCount, let base = samples.baseAddress else { return }
        var offset = 0
        while offset < samples.count {
            let count = min(chunkCapacity, samples.count - offset)
            var samplePeak: Float = 0
            vDSP_maxmgv(base + offset, 1, &samplePeak, vDSP_Length(count))
            peak = max(peak, samplePeak)
            if oversamplingFactor > 1 {
                (lines + channel * lineLength + historyLength).update(from: base + offset, count: count)
                measureLine(channel: channel, count: count)
            }
            offset += count
        }
    }

    /// Runs the interpolator past the last frame of every channel and
    /// returns the true peak in dBTP: `nil` for digital silence, which has
    /// no peak, and for samples that are not finite.
    func finish() -> Float? {
        if !isFinished, oversamplingFactor > 1 {
            // Half a filter of trailing silence evaluates every position
            // between the last frame and the silence after it.
            let flushCount = Self.tapsPerPhase / 2
            for channel in 0 ..< channelCount {
                (lines + channel * lineLength + historyLength).update(repeating: 0, count: flushCount)
                measureLine(channel: channel, count: flushCount)
            }
        }
        isFinished = true
        guard peak.isFinite, peak > 0 else { return nil }
        return 20 * log10(peak)
    }

    /// The smallest whole factor that lifts `sampleRate` to 176.4 kHz.
    static func oversamplingFactor(forSampleRate sampleRate: Double) -> Int {
        let factor = (minimumOversampledRate / sampleRate).rounded(.up)
        guard factor.isFinite else { return maximumOversamplingFactor }
        return min(maximumOversamplingFactor, max(1, Int(factor)))
    }

    /// Phase `p` estimates the signal `p / factor` of a frame after the input
    /// `tapsPerPhase / 2` frames back from the newest. Phase 0 is that input
    /// itself and is not stored. Taps are reversed for `vDSP_conv`.
    static func interpolationKernels(factor: Int) -> [Float] {
        guard factor > 1 else { return [] }
        let half = Double(tapsPerPhase / 2)
        var kernels: [Float] = []
        kernels.reserveCapacity((factor - 1) * tapsPerPhase)
        for phase in 1 ..< factor {
            let fraction = Double(phase) / Double(factor)
            let taps = (0 ..< tapsPerPhase).map { tap in
                let offset = Double(tap) - half + fraction
                return sinc(offset) * kaiserWindow(offset / half)
            }
            let gain = taps.reduce(0, +)
            kernels.append(contentsOf: taps.reversed().map { Float($0 / gain) })
        }
        return kernels
    }

    // MARK: - Helpers

    /// Measures every phase for the `count` new frames on a channel's line,
    /// then keeps its last `historyLength` frames for the next call.
    private func measureLine(channel: Int, count: Int) {
        let line = lines + channel * lineLength
        let length = vDSP_Length(count)
        for phase in 0 ..< oversamplingFactor - 1 {
            vDSP_conv(
                line, 1,
                kernels + phase * Self.tapsPerPhase, 1,
                phaseOutput, 1,
                length, vDSP_Length(Self.tapsPerPhase)
            )
            var phasePeak: Float = 0
            vDSP_maxmgv(phaseOutput, 1, &phasePeak, length)
            peak = max(peak, phasePeak)
        }
        // The ranges overlap when `count` is shorter than the history;
        // `update(from:count:)` copies front to back, which is safe here.
        line.update(from: line + count, count: historyLength)
    }

    private static func sinc(_ x: Double) -> Double {
        guard x != 0 else { return 1 }
        return sin(.pi * x) / (.pi * x)
    }

    private static func kaiserWindow(_ position: Double) -> Double {
        let squared = position * position
        guard squared < 1 else { return 0 }
        return besselI0(kaiserBeta * (1 - squared).squareRoot()) / besselI0(kaiserBeta)
    }

    /// Zeroth-order modified Bessel function of the first kind, by its power
    /// series, which converges quickly for the beta used here.
    private static func besselI0(_ x: Double) -> Double {
        let quarterSquare = x * x / 4
        var term = 1.0
        var sum = 1.0
        for k in 1 ... 40 {
            term *= quarterSquare / Double(k * k)
            sum += term
            if term < sum * 1e-17 { break }
        }
        return sum
    }
}
