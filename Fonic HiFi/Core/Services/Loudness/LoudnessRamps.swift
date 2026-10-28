import Foundation

/// Start and end ramps in absolute LUFS: for each threshold, when the 10 Hz
/// momentary curve first reaches it (start ramp) and how long before the end
/// it last reached it (end ramp). The thresholds are the reference player's
/// table, 15 levels relative to a -15 LUFS reference.
enum LoudnessRamps {
    static let referenceLUFS: Float = -15
    static let thresholdOffsetsLU: [Float] = [-90, -60, -40, -30, -24, -21, -18, -15, -12, -9, -6, -3, 0, 3, 6]
    static var thresholdsLUFS: [Float] { thresholdOffsetsLU.map { referenceLUFS + $0 } }
    /// Replaces `-inf` and NaN so silence sits on the lowest threshold.
    static let silenceLUFS: Float = -105

    /// Each threshold's first appearance, stamped at the start of the block
    /// that reached it. A hard-edged start therefore reaches every level at 0.
    static func startRamp(
        momentary: [Float],
        hopDuration: Float = Float(LoudnessMeter.hopDuration)
    ) -> [LoudnessRampPoint] {
        let curve = sanitized(momentary)
        var points: [LoudnessRampPoint] = []
        for threshold in thresholdsLUFS {
            guard let index = curve.firstIndex(where: { $0 >= threshold }) else { break }
            append(LoudnessRampPoint(seconds: Float(index) * hopDuration, loudnessLUFS: threshold), to: &points)
        }
        return points
    }

    /// Each threshold's last appearance as seconds before the end, stamped at
    /// the end of the block that reached it. A track loud to its last sample
    /// therefore reaches every level at 0.
    static func endRamp(
        momentary: [Float],
        duration: Float,
        hopDuration: Float = Float(LoudnessMeter.hopDuration),
        blockDuration: Float = Float(LoudnessMeter.blockDuration)
    ) -> [LoudnessRampPoint] {
        let curve = sanitized(momentary)
        var points: [LoudnessRampPoint] = []
        for threshold in thresholdsLUFS {
            guard let index = curve.lastIndex(where: { $0 >= threshold }) else { break }
            let blockEnd = Float(index) * hopDuration + blockDuration
            let remaining = max(0, duration - blockEnd)
            append(LoudnessRampPoint(seconds: remaining, loudnessLUFS: threshold), to: &points)
        }
        return points
    }

    /// Seconds at which a ramp reaches `level`, interpolated linearly between
    /// its points. Below the first point the first time is returned; above the
    /// last point the last time, since the track never gets louder than that.
    static func time(onRamp ramp: [LoudnessRampPoint], reaching level: Float) -> Float? {
        guard let first = ramp.first, let last = ramp.last else { return nil }
        if level <= first.loudnessLUFS { return first.seconds }
        if level >= last.loudnessLUFS { return last.seconds }
        for index in 1 ..< ramp.count where level <= ramp[index].loudnessLUFS {
            let lower = ramp[index - 1]
            let upper = ramp[index]
            let span = upper.loudnessLUFS - lower.loudnessLUFS
            guard span > 0 else { return upper.seconds }
            let fraction = (level - lower.loudnessLUFS) / span
            return lower.seconds + (upper.seconds - lower.seconds) * fraction
        }
        return last.seconds
    }

    // MARK: - Helpers

    private static func sanitized(_ momentary: [Float]) -> [Float] {
        momentary.map { $0.isFinite ? max($0, silenceLUFS) : silenceLUFS }
    }

    /// Thresholds reached at the same time collapse to the highest level, so
    /// both ramps stay monotone in level and time.
    private static func append(_ point: LoudnessRampPoint, to points: inout [LoudnessRampPoint]) {
        if let last = points.last, last.seconds == point.seconds {
            points[points.count - 1] = point
        } else {
            points.append(point)
        }
    }
}
