import Accelerate
import AVFoundation
import Synchronization

/// Samples above full scale counted at the native engine's output for the
/// current track. An over is a Float32 main-mixer output sample with a
/// magnitude above 1.0. The count covers what Fonic's graph renders; peaks
/// between samples, the system mixer, the route, and the DAC are not seen.
public struct OutputOverSummary: Sendable, Equatable {
    /// Samples above full scale since the track started, over all channels.
    public let sampleCount: Int

    /// Highest finite sample level seen while counting, in dBFS. `nil` until
    /// a non-silent sample has been counted.
    public let peakDBFS: Float?

    /// Whether the output tap is counting now. `false` when the engine
    /// stopped processing after it counted overs earlier in this track: those
    /// overs happened and are still reported, but later audio is not counted.
    public let isCounting: Bool

    public init(sampleCount: Int, peakDBFS: Float?, isCounting: Bool) {
        self.sampleCount = sampleCount
        self.peakDBFS = peakDBFS
        self.isCounting = isCounting
    }
}

/// Counts samples above full scale in the buffers delivered to the output tap.
/// Lock-free so the tap block never blocks, logs, or allocates: the
/// per-channel peak comes from one `vDSP_maxmgv`, and the samples are walked
/// only when that peak exceeds full scale or is not a number.
final class OutputOverCounter: Sendable {
    private let overCount = Atomic<Int>(0)

    /// Bit pattern of the highest finite magnitude. Non-negative IEEE floats
    /// order as unsigned integers, so a compare-exchange max on the bits is a
    /// max on the magnitudes.
    private let peakBits = Atomic<UInt32>(0)

    /// Count one tap buffer. Only Float32 channels are read; the tap requests
    /// the main mixer's output format, which is Float32.
    func record(_ buffer: AVReadOnlyAudioPCMBuffer) {
        let frameCount = buffer.frameLength
        guard frameCount > 0 else { return }
        let stride = max(1, buffer.stride)
        for channel in 0 ..< Int(buffer.format.channelCount) {
            guard case let .float(samples) = buffer.channelData(channel) else { continue }
            samples.withUnsafeBufferPointer { pointer in
                record(pointer, frameCount: frameCount, stride: stride)
            }
        }
    }

    private func record(_ samples: UnsafeBufferPointer<Float>, frameCount: Int, stride: Int) {
        guard let base = samples.baseAddress, !samples.isEmpty else { return }
        let count = min(frameCount, (samples.count - 1) / stride + 1)
        var maximum: Float = 0
        vDSP_maxmgv(base, vDSP_Stride(stride), &maximum, vDSP_Length(count))

        var overs = 0
        var peak = maximum
        // A NaN anywhere can hide a real over from the vectorized maximum,
        // so anything but a finite in-range peak takes the per-sample walk.
        if !(maximum <= 1) {
            peak = 0
            var index = 0
            for _ in 0 ..< count {
                let magnitude = abs(base[index])
                if magnitude > 1 {
                    overs += 1
                }
                if magnitude.isFinite, magnitude > peak {
                    peak = magnitude
                }
                index += stride
            }
        }

        raisePeak(to: peak)
        if overs > 0 {
            // Released after the peak, so a reader that sees the new count
            // also sees the peak that produced it.
            overCount.wrappingAdd(overs, ordering: .releasing)
        }
    }

    private func raisePeak(to magnitude: Float) {
        guard magnitude > 0 else { return }
        let bits = magnitude.bitPattern
        var current = peakBits.load(ordering: .relaxed)
        while bits > current {
            let (exchanged, original) = peakBits.compareExchange(
                expected: current,
                desired: bits,
                ordering: .relaxed
            )
            if exchanged { return }
            current = original
        }
    }

    /// Start a new track's count. A tap buffer in flight across the reset
    /// can still land on either side of it.
    func reset() {
        overCount.store(0, ordering: .relaxed)
        peakBits.store(0, ordering: .relaxed)
    }

    var sampleCount: Int {
        overCount.load(ordering: .acquiring)
    }

    var peakMagnitude: Float {
        Float(bitPattern: peakBits.load(ordering: .relaxed))
    }

    /// The track's overs for engine evidence: `nil` when the tap is not
    /// counting and has no overs to report for this track.
    func summary(isCounting: Bool) -> OutputOverSummary? {
        let count = sampleCount
        guard isCounting || count > 0 else { return nil }
        let peak = peakMagnitude
        return OutputOverSummary(
            sampleCount: count,
            peakDBFS: peak > 0 ? 20 * log10(peak) : nil,
            isCounting: isCounting
        )
    }
}
