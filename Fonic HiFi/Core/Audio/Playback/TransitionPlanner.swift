import Foundation

/// How the next track should follow the current one.
public enum TransitionPlan: Sendable, Equatable {
    /// Start the next track at the render boundary with no overlap.
    case gapless
    /// Fade over the configured duration from the moment the transition starts.
    case crossfade(duration: TimeInterval)
    /// Start the next track `seconds` before the current one ends and fade
    /// across that window.
    case overlap(seconds: TimeInterval)
}

/// Pure planner for loudness-aware transitions. Given both tracks' analyses
/// and the gains that will be applied to them, it returns how long the
/// outgoing fade-out and the incoming fade-in overlap at the target level.
public enum TransitionPlanner {
    /// Level at which one track hands over to the next, aligned with the
    /// normalization target for untagged tracks.
    public static let targetLUFS: Float = -16
    public static let maximumOverlap: TimeInterval = 15
    /// Overlaps shorter than this are played gapless; they would only add a
    /// scheduling edge.
    public static let minimumOverlap: TimeInterval = 0.05

    public struct Endpoint: Sendable, Equatable {
        public let albumKey: String?
        public let discNumber: Int?
        public let trackNumber: Int?
        public let profile: TrackLoudnessProfile?
        public let gainDB: Float

        public init(
            albumKey: String?,
            discNumber: Int?,
            trackNumber: Int?,
            profile: TrackLoudnessProfile?,
            gainDB: Float
        ) {
            self.albumKey = albumKey
            self.discNumber = discNumber
            self.trackNumber = trackNumber
            self.profile = profile
            self.gainDB = gainDB
        }
    }

    public static func plan(
        from outgoing: Endpoint,
        to incoming: Endpoint,
        mode: TransitionMode,
        crossfadeDuration: TimeInterval
    ) -> TransitionPlan {
        switch mode {
        case .off:
            return .gapless
        case .crossfade:
            return crossfadeDuration > 0 ? .crossfade(duration: crossfadeDuration) : .gapless
        case .smart:
            break
        }

        if areAlbumConsecutive(outgoing, incoming) {
            return .gapless
        }
        guard let outgoingProfile = outgoing.profile, let incomingProfile = incoming.profile else {
            return crossfadeDuration > 0 ? .crossfade(duration: crossfadeDuration) : .gapless
        }

        // The gain offsets move the handover level into each track's own
        // scale: a track attenuated by 6 dB reaches the target where its raw
        // level is 6 dB higher.
        let outgoingLevel = targetLUFS - outgoing.gainDB
        let incomingLevel = targetLUFS - incoming.gainDB
        let fadeOut = LoudnessRamps.time(onRamp: outgoingProfile.endRamp, reaching: outgoingLevel) ?? 0
        let fadeIn = LoudnessRamps.time(onRamp: incomingProfile.startRamp, reaching: incomingLevel) ?? 0
        let overlap = min(maximumOverlap, TimeInterval(max(0, fadeOut) + max(0, fadeIn)))
        return overlap >= minimumOverlap ? .overlap(seconds: overlap) : .gapless
    }

    /// Consecutive tracks of one album and disc are meant to run together;
    /// they are never overlapped.
    static func areAlbumConsecutive(_ outgoing: Endpoint, _ incoming: Endpoint) -> Bool {
        guard let album = outgoing.albumKey, !album.isEmpty, album == incoming.albumKey,
              outgoing.discNumber == incoming.discNumber,
              let current = outgoing.trackNumber, let next = incoming.trackNumber
        else {
            return false
        }
        return next == current + 1
    }
}
