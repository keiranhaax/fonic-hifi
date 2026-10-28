import Foundation

/// Short gain ramp around pause and resume so the transport lands on silence
/// rather than a sample-boundary click. The ramp is linear in decibels, which
/// is how a fade is heard, with a 60 dB floor so a fade to silence ends at
/// exactly zero. It is driven from the main actor in a few steps and never
/// touches the render path.
enum TransportFade {
    static let duration: TimeInterval = 0.15
    static let steps = 6

    static var stepDuration: Duration {
        .milliseconds(Int((duration / Double(steps) * 1_000).rounded()))
    }

    /// -60 dB relative to the louder endpoint.
    private static let floorRatio: Float = 0.001

    static func value(from start: Float, to target: Float, progress: Float) -> Float {
        let progress = max(0, min(1, progress))
        guard progress < 1 else { return target }
        guard progress > 0 else { return start }
        let ceiling = max(start, target)
        guard ceiling > 0 else { return target }
        let floor = ceiling * floorRatio
        let startDB = 20 * log10(max(start, floor))
        let targetDB = 20 * log10(max(target, floor))
        return pow(10, (startDB + (targetDB - startDB) * progress) / 20)
    }
}
