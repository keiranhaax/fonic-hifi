import Foundation

struct PlaylistCandidate: Sendable {
    let data: RecommendationCandidateData
    let duration: TimeInterval
    let artist: String

    var snapshot: PlaylistTrackSnapshot {
        PlaylistTrackSnapshot(id: data.trackID, title: data.title, artist: data.artist, album: data.album, duration: duration)
    }
}

/// A model may change the order in which we consider eligible IDs. The same
/// local limits apply before, during and after that ordering.
struct PlaylistCandidates: Sendable {
    private let reserved: Selection
    private let includingConflicts: Selection?
    private let conflicts: [UUID]
    private let byID: [UUID: PlaylistCandidate]
    private let ordered: [UUID]
    private let avoiding: Set<UUID>

    init(
        request: PlaylistRequest,
        eligible: [UUID: PlaylistCandidate],
        keeping: [UUID],
        manualConflicts: Set<UUID>,
        avoiding: Set<UUID>
    ) throws {
        var remaining = eligible
        var manual = Selection(request: request)
        var conflicts: [UUID] = []
        for id in keeping {
            guard let candidate = remaining.removeValue(forKey: id), !manualConflicts.contains(id), manual.allows(candidate) else {
                conflicts.append(id)
                continue
            }
            manual.append(candidate)
        }
        self.reserved = manual
        // Offer the keep option only if all the hand additions still exist
        // and fit the strict limits. Reserve them before considering any picks.
        var withExceptions = manual
        for id in conflicts {
            guard let candidate = eligible[id], withExceptions.allows(candidate) else { break }
            withExceptions.append(candidate)
        }
        includingConflicts = !conflicts.isEmpty && withExceptions.tracks.count == keeping.count ? withExceptions : nil
        self.conflicts = conflicts
        self.avoiding = avoiding
        byID = remaining
        let preferences = request.criteria.preferences + [.leastRecent, .favorites, .rarelyPlayed]
        let ranked = try remaining.values.sorted { left, right in
            try Task.checkCancellation()
            return Self.precedes(left.data, right.data, by: preferences)
        }

        // Prefer alternatives on regeneration and give different artists a
        // first pass. Repeats still face the strict artist cap during selection.
        var artists = Set(manual.artistCounts.keys)
        var first: [UUID] = []
        var repeats: [UUID] = []
        var previous: [UUID] = []
        for track in ranked {
            try Task.checkCancellation()
            guard manual.allows(track) else { continue }
            let id = track.data.trackID
            if avoiding.contains(id) {
                previous.append(id)
            } else if artists.insert(track.artist).inserted {
                first.append(id)
            } else {
                repeats.append(id)
            }
        }
        ordered = first + repeats + previous
    }

    func shortlist(limit: Int) -> [RecommendationCandidateData] {
        ordered.prefix(limit).compactMap { byID[$0]?.data }
    }

    func select(preferredIDs: [UUID] = []) throws -> PlaylistSelection {
        try select(from: reserved, preferredIDs: preferredIDs, conflicts: conflicts)
    }

    func selectKeepingConflicts(preferredIDs: [UUID]) throws -> PlaylistSelection? {
        guard let includingConflicts else { return nil }
        return try select(from: includingConflicts, preferredIDs: preferredIDs, conflicts: [])
    }

    private func select(from initial: Selection, preferredIDs: [UUID], conflicts: [UUID]) throws -> PlaylistSelection {
        var selection = initial
        var seen = Set<UUID>()
        var exhausted = true
        let preferred = preferredIDs.filter { !avoiding.contains($0) }
        for id in preferred + ordered {
            try Task.checkCancellation()
            guard seen.insert(id).inserted, let track = byID[id], selection.allows(track) else { continue }
            if selection.reachedGoal(before: track) {
                exhausted = false
                break
            }
            selection.append(track)
        }
        try Task.checkCancellation()
        return PlaylistSelection(
            tracks: selection.tracks,
            totalDuration: selection.duration,
            shortfall: exhausted ? PlaylistSelection.shortfall(
                for: selection.request.target, count: selection.tracks.count, duration: selection.duration
            ) : nil,
            conflictingManualIDs: conflicts
        )
    }

    private static func precedes(
        _ lhs: RecommendationCandidateData,
        _ rhs: RecommendationCandidateData,
        by preferences: [PlaylistRequest.Preference]
    ) -> Bool {
        for preference in preferences {
            switch preference {
            case .favorites where lhs.isFavorite != rhs.isFavorite:
                return lhs.isFavorite
            case .rarelyPlayed where lhs.playCount != rhs.playCount:
                return lhs.playCount < rhs.playCount
            case .frequentlyPlayed where lhs.playCount != rhs.playCount:
                return lhs.playCount > rhs.playCount
            case .leastRecent where lhs.lastPlayed != rhs.lastPlayed:
                return (lhs.lastPlayed ?? .distantPast) < (rhs.lastPlayed ?? .distantPast)
            default:
                continue
            }
        }
        return lhs.trackID < rhs.trackID
    }

    private struct Selection {
        let request: PlaylistRequest
        var tracks: [PlaylistTrackSnapshot] = []
        var artistCounts: [String: Int] = [:]
        var duration: TimeInterval = 0

        func allows(_ track: PlaylistCandidate) -> Bool {
            if let cap = request.criteria.maxPerArtist, artistCounts[track.artist, default: 0] >= cap {
                return false
            }
            switch request.target {
            case .count(let count): return tracks.count < count
            case .atMostMinutes(let minutes): return duration + track.duration <= Double(minutes) * 60
            case .aboutMinutes: return true
            }
        }

        func reachedGoal(before track: PlaylistCandidate) -> Bool {
            guard case .aboutMinutes(let minutes) = request.target else { return false }
            let remaining = Double(minutes) * 60 - duration
            return !tracks.isEmpty && remaining <= track.duration - remaining
        }

        mutating func append(_ track: PlaylistCandidate) {
            tracks.append(track.snapshot)
            artistCounts[track.artist, default: 0] += 1
            duration += track.duration
        }
    }
}
