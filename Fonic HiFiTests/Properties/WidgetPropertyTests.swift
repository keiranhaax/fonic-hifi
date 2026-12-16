@testable import Fonic_HiFi
import XCTest

/// Widget properties over generated snapshots, entry dates and track durations.
final class WidgetPropertyTests: XCTestCase {
    private struct ProjectionInput: CustomStringConvertible {
        let state: WidgetPlaybackState
        let trackDuration: TimeInterval
        let age: TimeInterval

        var description: String {
            "playing \(state.isPlaying) time \(state.currentTime) duration \(state.duration) rate \(state.playbackRate) " +
                "track \(trackDuration) age \(age)"
        }
    }

    private static let snapshotDate = Date(timeIntervalSince1970: 2_000_000)

    private static func time(_ rng: inout QueueSeededRandomNumberGenerator) -> TimeInterval {
        switch Int.random(in: 0 ... 9, using: &rng) {
        case 0: .nan
        case 1: .infinity
        case 2: -Double.random(in: 0 ... 500, using: &rng)
        case 3: 0
        default: Double.random(in: 0 ... 900, using: &rng)
        }
    }

    private static func projectionInput(_ rng: inout QueueSeededRandomNumberGenerator) -> ProjectionInput {
        let rates: [Float] = [0, 0.5, 1, 1.25, 2, -1, .nan, .infinity, Float.random(in: 0.25 ... 3, using: &rng)]
        let state = WidgetPlaybackState(
            isPlaying: Bool.random(using: &rng),
            currentTime: time(&rng),
            duration: time(&rng),
            shuffleEnabled: false,
            repeatMode: "none",
            hasNext: false,
            hasPrevious: false,
            timestamp: snapshotDate,
            playbackRate: rates.pick(using: &rng)
        )
        let ages: [TimeInterval] = [-30, 0, 299.9, 300, 300.1, Double.random(in: -60 ... 1_200, using: &rng)]
        return ProjectionInput(state: state, trackDuration: time(&rng), age: ages.pick(using: &rng))
    }

    private static func close(_ lhs: Double, _ rhs: Double) -> Bool {
        abs(lhs - rhs) <= 1e-6 * max(1, abs(lhs), abs(rhs))
    }

    /// P-WID-01: position = clamp(position + rate x age, 0, duration) while a fresh
    /// snapshot plays; a snapshot older than five minutes never plays, and a fresh one
    /// stops playing once the settle delay after its projected end passes; the bar spans
    /// duration / rate and starts elapsed / rate before the entry date; time labels run
    /// only at normal speed; the projected end follows the same clock.
    func testProjectionClampsAdvancesAtTheRateAndGoesStale() async {
        await forAll(cases: 500, Self.projectionInput) { input in
            let date = Self.snapshotDate.addingTimeInterval(input.age)
            let progress = WidgetPlaybackProgress(state: input.state, trackDuration: input.trackDuration, at: date)
            let state = input.state
            let reported = state.duration.isFinite ? max(state.duration, 0) : 0
            let fallback = input.trackDuration.isFinite ? max(input.trackDuration, 0) : 0
            let duration = reported > 0 ? reported : fallback
            let current = state.currentTime.isFinite ? max(state.currentTime, 0) : 0
            let rate = Double(state.playbackRate)
            let advances = rate.isFinite && rate > 0

            try require(Self.close(progress.duration, duration), "duration \(progress.duration), expected \(duration)")
            try require(progress.elapsed.isFinite && progress.elapsed >= 0, "elapsed \(progress.elapsed)")
            if duration > 0 { try require(progress.elapsed <= duration, "elapsed \(progress.elapsed) past \(duration)") }
            try require((0 ... 1).contains(progress.fraction), "fraction \(progress.fraction)")
            if progress.isPlaying {
                try require(state.isPlaying && input.age <= WidgetPlaybackProgress.staleSnapshotAge, "playing while stale or paused")
            }
            if state.isPlaying, input.age <= WidgetPlaybackProgress.staleSnapshotAge, advances, duration > 0 {
                let expected = min(current + max(input.age, 0) * rate, duration)
                try require(Self.close(progress.elapsed, expected), "elapsed \(progress.elapsed), expected \(expected)")
                let trackEnd = min(Self.snapshotDate, date).addingTimeInterval(max(duration - current, 0) / rate)
                let ended = date >= trackEnd.addingTimeInterval(WidgetPlaybackProgress.trackEndSettleDelay)
                try require(progress.isPlaying == !ended, "playing \(progress.isPlaying) although ended is \(ended)")
            }
            if let projectedEnd = progress.projectedEnd {
                try require(progress.isPlaying && advances, "projected end while not advancing")
                let expected = min(Self.snapshotDate, date).addingTimeInterval(max(duration - current, 0) / rate)
                try require(Self.close(projectedEnd.timeIntervalSince(expected), 0), "projected end off by \(projectedEnd.timeIntervalSince(expected))")
            }
            if let interval = progress.progressInterval {
                try require(progress.isPlaying && advances, "progress interval while not advancing")
                let span = interval.upperBound.timeIntervalSince(interval.lowerBound)
                try require(Self.close(span, duration / rate), "bar span \(span), expected \(duration / rate)")
                let lead = date.timeIntervalSince(interval.lowerBound)
                try require(Self.close(lead, progress.elapsed / rate), "bar start \(lead), expected \(progress.elapsed / rate)")
            }
            if let live = progress.liveInterval {
                try require(progress.progressInterval != nil && abs(rate - 1) < 0.001, "time labels at rate \(rate)")
                try require(Self.close(live.upperBound.timeIntervalSince(live.lowerBound), duration), "label span")
            }
        }
    }
}
