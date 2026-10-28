import Foundation

/// Read access to stored loudness analyses for playback: the gain fallback
/// for untagged tracks and the transition planner read through this.
public protocol LoudnessProfileProviding: Sendable {
    func loudnessProfile(forTrack id: UUID) async -> TrackLoudnessProfile?
}
