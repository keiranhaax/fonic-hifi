import Foundation
import SwiftData

extension TrackDataActor {
    /// Scan the full library before ordering or applying a target. Only manual
    /// entries can survive an availability miss, just as in the playlist picker.
    func playlistCandidates(
        for request: PlaylistRequest,
        prior: PlaylistRequest? = nil,
        excluding: Set<UUID> = [],
        keeping: [UUID] = [],
        avoiding: Set<UUID> = [],
        now: Date = .now
    ) throws -> PlaylistCandidates {
        try Task.checkCancellation()
        let manual = Set(keeping)
        let unknown = PlaylistRequest.key(unknownArtistName)
        let filter = PlaylistFilter(request.criteria, now: now)
        let previous = prior.map { PlaylistFilter($0.criteria, now: now) }
        var eligible: [UUID: PlaylistCandidate] = [:]
        var manualConflicts = Set<UUID>()
        try enumeratePlaylistTracks { track in
            let kept = manual.contains(track.id)
            guard kept || (track.unavailableCheckCount == 0 && !excluding.contains(track.id)),
                  eligible[track.id] == nil else { return }
            let credit = PlaylistRequest.key(track.artist)
            let artist = credit == unknown ? "" : credit
            guard filter.canMeasure(track, artist: artist) else { return }
            // A manual exception to the accepted filters remains intentional.
            // Artist and target limits still apply when reserving its place.
            if !filter.matches(track, artist: artist) {
                guard kept else { return }
                if previous?.matches(track, artist: artist) != false {
                    manualConflicts.insert(track.id)
                }
            }
            eligible[track.id] = PlaylistCandidate(
                data: RecommendationCandidateData(track: track),
                duration: track.duration,
                artist: artist
            )
        }
        return try PlaylistCandidates(
            request: request, eligible: eligible, keeping: keeping, manualConflicts: manualConflicts, avoiding: avoiding
        )
    }

    /// Visit the selection columns synchronously inside the data actor.
    func enumeratePlaylistTracks(_ visit: (Track) -> Void) throws {
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        var descriptor = FetchDescriptor<Track>()
        descriptor.propertiesToFetch = [
            \Track.id, \Track.title, \Track.artist, \Track.album, \Track.genre, \Track.year,
            \Track.isFavorite, \Track.lastPlayed, \Track.playCount, \Track.duration, \Track.unavailableCheckCount,
        ]
        try context.enumerate(descriptor, batchSize: 500) { track in
            try Task.checkCancellation()
            visit(track)
        }
        try Task.checkCancellation()
    }
}

private struct PlaylistFilter {
    let criteria: PlaylistRequest.Criteria
    let artists: Set<String>
    let excludedArtists: Set<String>
    let genres: Set<String>
    let excludedGenres: Set<String>
    let cutoff: Date?

    init(_ criteria: PlaylistRequest.Criteria, now: Date) {
        self.criteria = criteria
        artists = Set(criteria.artists.map(PlaylistRequest.key))
        excludedArtists = Set(criteria.excludedArtists.map(PlaylistRequest.key))
        genres = Set(criteria.genres.map(PlaylistRequest.key))
        excludedGenres = Set(criteria.excludedGenres.map(PlaylistRequest.key))
        cutoff = criteria.notPlayedInDays.map { now.addingTimeInterval(-Double($0) * 86_400) }
    }

    func canMeasure(_ track: Track, artist: String) -> Bool {
        guard track.duration.isFinite, track.duration >= 0,
              criteria.maxPerArtist == nil || !artist.isEmpty else { return false }
        switch criteria.target {
        case .aboutMinutes, .atMostMinutes: return track.duration > 0
        case .count, nil: return true
        }
    }

    func matches(_ track: Track, artist: String) -> Bool {
        guard artists.isEmpty || artists.contains(artist), !excludedArtists.contains(artist),
              !criteria.favoritesOnly || track.isFavorite,
              !criteria.neverPlayed || (track.lastPlayed == nil && track.playCount == 0)
        else { return false }
        if let cutoff {
            if let last = track.lastPlayed {
                guard last < cutoff else { return false }
            } else if track.playCount > 0 {
                return false
            }
        }
        if criteria.fromYear != nil || criteria.throughYear != nil {
            guard let year = track.year, year >= (criteria.fromYear ?? 1), year <= (criteria.throughYear ?? 9999) else { return false }
        }
        let genre = PlaylistRequest.key(track.genre ?? "")
        return (genres.isEmpty || genres.contains(genre)) && !excludedGenres.contains(genre)
    }
}
