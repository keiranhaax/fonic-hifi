import Foundation

public extension TransitionPlanner {
    /// Chain weights for one step of a crossfade or overlap ramp. `progress`
    /// runs from 0 (only the outgoing chain) to 1 (only the incoming chain).
    ///
    /// - Equal-power (`amplitudeSafe == false`): the source follows a cosine
    ///   and the target a sine, so their powers sum to one. This is the curve
    ///   the AVAudioEngine crossfade and overlap ramp render, reproduced bit
    ///   for bit. The amplitudes sum to √2 at the midpoint, so correlated
    ///   peaks can rise up to 3 dB above the louder chain.
    /// - Amplitude-safe (`amplitudeSafe == true`): the same cosine and sine,
    ///   each divided by their sum. The amplitudes sum to one at every step,
    ///   so the mix never exceeds the louder chain, and the endpoints are
    ///   exactly (1, 0) and (0, 1). On uncorrelated material the power dips
    ///   to `1/(1 + sin 2θ)`, 3 dB at the midpoint.
    ///
    /// Progress is clamped to 0...1. NaN counts as complete, which is what the
    /// engines' existing `max(0, min(1, progress))` clamp already yields.
    static func transitionWeights(progress: Double, amplitudeSafe: Bool) -> (source: Float, target: Float) {
        let clamped = progress.isNaN ? 1 : max(0, min(1, progress))
        let angle = clamped * .pi / 2
        guard amplitudeSafe else {
            return (Float(cos(angle)), Float(sin(angle)))
        }
        // cos(π/2) is not exactly zero in floating point, so the endpoints are
        // pinned rather than computed.
        guard clamped > 0 else { return (1, 0) }
        guard clamped < 1 else { return (0, 1) }
        let cosine = cos(angle)
        let sine = sin(angle)
        let sum = cosine + sine
        return (Float(cosine / sum), Float(sine / sum))
    }
}
