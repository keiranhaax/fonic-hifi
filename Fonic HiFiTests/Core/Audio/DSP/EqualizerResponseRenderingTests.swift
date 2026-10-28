@testable import Fonic_HiFi
import AVFoundation
import XCTest

/// Renders an impulse through a real `AVAudioUnitEQ`, set up with the engine's
/// band shapes, in offline manual rendering mode, and compares its spectrum
/// with the preamp model. The impulse response gives the gain a sine at every
/// measured frequency would see, without rendering one tone per frequency.
final class EqualizerResponseRenderingTests: XCTestCase {
    private struct RenderingFailed: Error {
        let status: AVAudioEngineManualRenderingStatus
    }

    /// The 1/24-octave measurement grid can miss the model's refined peak by this much.
    private let measurementGridAllowance = 0.05
    /// The one-octave bands measured here decay below Float resolution within
    /// a few tens of milliseconds.
    private let impulseResponseDuration = 0.25
    private let leadInDuration = 0.5

    /// Allowed difference, in dB, between the model and the rendered response.
    /// iOS's AVAudioUnitEQ agrees with the double-precision cookbook within
    /// 0.001 dB from 1 kHz up, but drifts at low frequencies, more at higher
    /// rates (consistent with single-precision coefficients): measured up to
    /// 0.05 dB at 44.1/48 kHz and 0.22 dB at 88.2/96 kHz, largest at DC.
    private func tolerance(atFrequency frequency: Double, sampleRate: Double) -> Double {
        guard frequency < 300 else { return 0.01 }
        return sampleRate <= 48_000 ? 0.1 : 0.3
    }

    func testModelMatchesRenderedAVAudioUnitEQResponse() throws {
        let configurations: [(name: String, configuration: EqualizerConfiguration)] = try [
            ("Adjacent 500 Hz/1 kHz +6", makeEqualizerConfiguration(gains: [4: 6, 5: 6])),
            ("Low shelf +12 with 64 Hz +6", makeEqualizerConfiguration(gains: [0: 12, 1: 6])),
            ("8 kHz +12 into high shelf +12", makeEqualizerConfiguration(gains: [8: 12, 9: 12])),
            ("Vocal", XCTUnwrap(EqualizerConfiguration.presets["Vocal"])),
            ("Rock", XCTUnwrap(EqualizerConfiguration.presets["Rock"])),
        ]

        for sampleRate in [44_100.0, 96_000.0] {
            for (name, configuration) in configurations {
                let impulseResponse = try renderImpulseResponse(through: configuration, sampleRate: sampleRate)
                var worst = (excess: -Double.infinity, error: 0.0, frequency: 0.0)
                var measuredPeak = (gain: -Double.infinity, frequency: 0.0)
                for frequency in measurementFrequencies(for: configuration, sampleRate: sampleRate) {
                    let measured = gain(of: impulseResponse, atFrequency: frequency, sampleRate: sampleRate)
                    let error = abs(measured - configuration.combinedGain(atFrequency: frequency, sampleRate: sampleRate))
                    let excess = error - tolerance(atFrequency: frequency, sampleRate: sampleRate)
                    if excess > worst.excess {
                        worst = (excess, error, frequency)
                    }
                    if measured > measuredPeak.gain {
                        measuredPeak = (measured, frequency)
                    }
                }
                let modelPeak = configuration.combinedPeakGain(sampleRate: sampleRate)
                let peakTolerance = tolerance(atFrequency: measuredPeak.frequency, sampleRate: sampleRate)
                let context = "\(name) at \(sampleRate) Hz"

                XCTAssertLessThanOrEqual(
                    worst.excess,
                    0,
                    "\(context): \(worst.error) dB off at \(worst.frequency) Hz"
                )
                // The preamp must cover the real EQ without overshooting it.
                XCTAssertLessThanOrEqual(measuredPeak.gain, modelPeak + peakTolerance, context)
                XCTAssertGreaterThanOrEqual(
                    measuredPeak.gain,
                    modelPeak - measurementGridAllowance - tolerance(atFrequency: 0, sampleRate: sampleRate),
                    context
                )
            }
        }
    }

    private func renderImpulseResponse(
        through configuration: EqualizerConfiguration,
        sampleRate: Double
    ) throws -> [Double] {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let equalizer = AVAudioUnitEQ(numberOfBands: EqualizerConfiguration.engineBandCount)
        for (index, band) in configuration.bands.enumerated() where index < EqualizerConfiguration.engineBandCount {
            equalizer.bands[index].filterType = EqualizerConfiguration.bandShape(at: index).filterType
            equalizer.bands[index].frequency = band.frequency
            equalizer.bands[index].bandwidth = band.bandwidth
            equalizer.bands[index].gain = band.gain
            equalizer.bands[index].bypass = false
        }

        let maximumFrameCount: AVAudioFrameCount = 4_096
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maximumFrameCount)
        engine.attach(player)
        engine.attach(equalizer)
        engine.connect(player, to: equalizer, format: format)
        engine.connect(equalizer, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)

        // Silence first, so the band parameters have settled before the impulse.
        let leadIn = Int(sampleRate * leadInDuration)
        let totalFrames = leadIn + Int(sampleRate * impulseResponseDuration)
        let impulse = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)))
        impulse.frameLength = impulse.frameCapacity
        let impulseSamples = try XCTUnwrap(impulse.floatChannelData)[0]
        impulseSamples.update(repeating: 0, count: totalFrames)
        impulseSamples[leadIn] = 1
        player.scheduleBuffer(impulse)

        try engine.start()
        defer { engine.stop() }
        player.play()

        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: maximumFrameCount))
        var rendered: [Double] = []
        rendered.reserveCapacity(totalFrames)
        while rendered.count < totalFrames {
            let frames = AVAudioFrameCount(min(Int(maximumFrameCount), totalFrames - rendered.count))
            let status = try engine.renderOffline(frames, to: output)
            guard status == .success, output.frameLength > 0 else { throw RenderingFailed(status: status) }
            let channel = try XCTUnwrap(output.floatChannelData)[0]
            rendered.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)).map(Double.init))
        }
        return Array(rendered.dropFirst(leadIn))
    }

    /// DC, Nyquist, each band center, and a 1/24-octave grid from 1 Hz.
    private func measurementFrequencies(for configuration: EqualizerConfiguration, sampleRate: Double) -> [Double] {
        let nyquist = sampleRate / 2
        var frequencies = [0, nyquist] + configuration.bands.map { Double($0.frequency) }
        var frequency = 1.0
        while frequency < nyquist {
            frequencies.append(frequency)
            frequency *= pow(2, 1.0 / 24)
        }
        return frequencies
    }

    /// Gain in dB of the impulse response's discrete-time Fourier transform at one frequency.
    private func gain(of impulseResponse: [Double], atFrequency frequency: Double, sampleRate: Double) -> Double {
        let omega = 2 * Double.pi * frequency / sampleRate
        let stepCosine = cos(omega)
        let stepSine = sin(omega)
        var cosine = 1.0
        var sine = 0.0
        var real = 0.0
        var imaginary = 0.0
        impulseResponse.withUnsafeBufferPointer { samples in
            for sample in samples {
                real += sample * cosine
                imaginary -= sample * sine
                (cosine, sine) = (cosine * stepCosine - sine * stepSine, sine * stepCosine + cosine * stepSine)
            }
        }
        return 10 * log10(real * real + imaginary * imaginary)
    }
}
