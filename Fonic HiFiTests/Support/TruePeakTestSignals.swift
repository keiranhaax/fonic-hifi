import Foundation

/// Generated signals whose true peak is known in closed form.
enum TruePeakTestSignals {
    /// A sine at a quarter of the sample rate, 45 degrees off its peaks.
    /// Every sample sits at ±√½ (-3.01 dBFS) while the waveform between
    /// samples reaches ±1 (0 dBTP).
    static func quarterRateSine(frame: Int) -> Float {
        (frame % 4 < 2 ? 1 : -1) * Float(0.5).squareRoot()
    }

    /// A unit sine computed in double precision, so long signals keep their
    /// phase.
    static func tone(frame: Int, sampleRate: Double, frequency: Double = 1_000) -> Float {
        Float(sin(2 * .pi * frequency * Double(frame) / sampleRate))
    }

    /// A 10 ms raised-cosine fade at both ends. The meter treats a file as
    /// surrounded by silence, so a hard edge adds overshoot of its own; the
    /// fade keeps the reading on the body of the signal.
    static func edgeFade(frame: Int, frameCount: Int, sampleRate: Double) -> Float {
        let rampFrames = Int(sampleRate * 0.01)
        let distance = min(frame, frameCount - 1 - frame)
        guard distance < rampFrames else { return 1 }
        return Float(0.5 - 0.5 * cos(.pi * Double(distance) / Double(rampFrames)))
    }

    static func decibels(_ amplitude: Float) -> Float {
        20 * log10(amplitude)
    }
}
