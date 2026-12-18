@testable import Fonic_HiFi
import Foundation
import SwiftData
import Testing

@Suite("Playlist request and local selection")
struct PlaylistSelectionTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func validatesBeforeSelection() throws {
        let targets: [PlaylistRequest.Target] = [.count(0), .count(501), .atMostMinutes(-1), .aboutMinutes(1441)]
        for target in targets {
            #expect(throws: PlaylistRequest.Issue.invalidTarget) { try PlaylistRequest(.init(target: target)) }
        }
        #expect(throws: PlaylistRequest.Issue.invalidYears) { try PlaylistRequest(.init(fromYear: 2000, throughYear: 1999)) }
        #expect(throws: PlaylistRequest.Issue.invalidDays) { try PlaylistRequest(.init(notPlayedInDays: -1)) }
        #expect(throws: PlaylistRequest.Issue.invalidArtistLimit) { try PlaylistRequest(.init(maxPerArtist: 0)) }
        #expect(throws: PlaylistRequest.Issue.conflictingRequirements) {
            try PlaylistRequest(.init(genres: ["Jazz"], excludedGenres: [" jazz "]))
        }
        #expect(throws: PlaylistRequest.Issue.conflictingRequirements) {
            try PlaylistRequest(.init(artists: ["First"], excludedArtists: ["FIRST"]))
        }
        #expect(throws: PlaylistRequest.Issue.conflictingRequirements) {
            try PlaylistRequest(.init(preferences: [.rarelyPlayed, .frequentlyPlayed]))
        }
        let request = try PlaylistRequest(.init(genres: [" Alt-Rock ", "ALT-ROCK"]))
        #expect(request.criteria.genres == ["Alt-Rock"])
        #expect(request.criteria.target == nil)
        #expect(request.target == .count(20))
    }

    @Test func findsOnlyAvailableMatchBeyondHomeAndFirstBatch() async throws {
        let actor = try library()
        let match = track("Match")
        match.genre = "Alt-Rock"
        match.year = 1999
        match.playCount = 1
        match.dateAdded = now.addingTimeInterval(-1000)
        match.lastPlayed = now.addingTimeInterval(-31 * 86_400)
        let unavailable = track("Unavailable")
        unavailable.genre = match.genre
        unavailable.year = match.year
        unavailable.unavailableCheckCount = 1
        let context = ModelContext(actor.modelContainer)
        for index in 0 ..< 501 {
            let other = track("Other \(index)")
            other.playCount = 5
            other.isFavorite = true
            other.dateAdded = now
            context.insert(other)
        }
        context.insert(match)
        context.insert(unavailable)
        try context.save()
        let home = try await actor.getHomeMixCandidates(limit: 20)
        #expect(!home.contains { $0.trackID == match.id })

        let request = try PlaylistRequest(.init(genres: ["alt-rock"], fromYear: 1990, throughYear: 1999, notPlayedInDays: 30, target: .count(2)))
        let pool = try await actor.playlistCandidates(for: request, now: now)
        let result = try pool.select(preferredIDs: [unavailable.id, match.id, match.id])
        #expect(result.tracks.map(\.id) == [match.id])
        #expect(result.shortfall == .tracks(1))
        #expect(try context.fetchCount(FetchDescriptor<Playlist>()) == 0)
    }

    @Test func artistCapUsesFullNormalizedCreditAndNeverBackfills() async throws {
        let first = track("First", artist: "  ONE\n")
        first.albumArtist = "Album A"
        let same = track("Same", artist: "one")
        same.albumArtist = "Album B"
        let featured = track("Feature", artist: "One feat. Two")
        featured.albumArtist = first.albumArtist
        let blank = track("Blank", artist: "  \n")
        let missing = track("Missing", artist: " Unknown Artist ")
        let actor = try library([first, same, featured, blank, missing])
        let request = try PlaylistRequest(.init(maxPerArtist: 1, target: .count(5)))
        let pool = try await actor.playlistCandidates(for: request)
        let result = try pool.select(preferredIDs: [first.id, same.id, first.id])
        #expect(result.tracks.map(\.id) == [first.id, featured.id])
        #expect(result.shortfall == .tracks(3))
        let firstPass = try pool.select()
        #expect(try pool.select() == firstPass)
    }

    @Test func missingTagsAndRecentPlaysCannotProveEligibility() async throws {
        let tracks = (0 ..< 6).map { track("Track \($0)") }
        for song in tracks {
            song.genre = "Alternative"
            song.year = 1990
            song.isFavorite = true
        }
        tracks[1].lastPlayed = now.addingTimeInterval(-30 * 86_400)
        tracks[2].year = nil
        tracks[3].genre = nil
        tracks[4].isFavorite = false
        tracks[5].playCount = 7
        let actor = try library(tracks)
        let request = try PlaylistRequest(.init(genres: ["Alternative"], fromYear: 1990, favoritesOnly: true, notPlayedInDays: 30))
        let pool = try await actor.playlistCandidates(for: request, now: now)
        #expect(try pool.select().tracks.map(\.id) == [tracks[0].id])
        let none = try PlaylistRequest(.init(excludedGenres: ["Alternative"], artists: ["Different"]))
        let empty = try await actor.playlistCandidates(for: none)
        #expect(try empty.select().shortfall == .noMatches)
    }

    @Test func durationUsesCloserTotalOrSkipsOversizeTracksForCeiling() async throws {
        let tracks = [230, 120, 60, 0].map { track("Track \($0)", artist: "Artist \($0)", seconds: Double($0)) }
        let ids = tracks.map(\.id)
        let actor = try library(tracks)
        let about = try PlaylistRequest(.init(target: .aboutMinutes(5)))
        let cap = try PlaylistRequest(.init(target: .atMostMinutes(5)))
        let approximate = try await actor.playlistCandidates(for: about)
        let strict = try await actor.playlistCandidates(for: cap)
        #expect(try approximate.select(preferredIDs: ids).totalDuration == 350)
        let below = try approximate.select(preferredIDs: [ids[0], ids[2]])
        #expect(below.totalDuration == 290)
        #expect(below.shortfall == nil)
        let limited = try await actor.playlistCandidates(for: about, excluding: [ids[1]])
        let exhausted = try limited.select()
        #expect(exhausted.totalDuration == 290)
        #expect(exhausted.shortfall == .seconds(10))
        let bounded = try strict.select(preferredIDs: ids)
        #expect(bounded.tracks.map(\.id) == [ids[0], ids[2]])
        #expect(bounded.totalDuration == 290)
        #expect(bounded.shortfall == nil)
    }

    @Test func preferencesAndRegenerationRespectEditsAndReservedCapacity() async throws {
        let favorite = track("Favorite", artist: "A")
        favorite.isFavorite = true
        favorite.playCount = 9
        favorite.lastPlayed = now
        let unplayed = track("Unplayed", artist: "A")
        let manual = track("Manual", artist: "B")
        manual.unavailableCheckCount = 1
        let removed = track("Removed", artist: "C")
        let actor = try library([favorite, unplayed, manual, removed])
        let request = try PlaylistRequest(.init(maxPerArtist: 1, target: .count(2), preferences: [.favorites]))
        let pool = try await actor.playlistCandidates(for: request, excluding: [removed.id], keeping: [manual.id])
        #expect(try pool.select().tracks.map(\.id) == [manual.id, favorite.id])
        let alternative = try await actor.playlistCandidates(for: request, excluding: [removed.id], keeping: [manual.id], avoiding: [favorite.id])
        #expect(try alternative.select(preferredIDs: [favorite.id]).tracks.map(\.id) == [manual.id, unplayed.id])
        let constrained = try PlaylistRequest(.init(favoritesOnly: true))
        let conflict = try await actor.playlistCandidates(for: constrained, keeping: [manual.id])
        #expect(try conflict.select().conflictingManualIDs == [manual.id])
    }

    @Test func keepingAFilterExceptionReservesTimeCountAndArtistCapacityBeforeFilling() async throws {
        let hand = track("Hand", artist: "A", seconds: 120)
        let long = track("Long", artist: "B", seconds: 300)
        let repeatArtist = track("Repeat", artist: "A", seconds: 60)
        let fits = track("Fits", artist: "C", seconds: 180)
        for pick in [long, repeatArtist, fits] { pick.isFavorite = true }
        let actor = try library([hand, long, repeatArtist, fits])
        let ranked = [long.id, repeatArtist.id, fits.id]
        let time = try PlaylistRequest(.init(favoritesOnly: true, maxPerArtist: 1, target: .atMostMinutes(5)))
        let pool = try await actor.playlistCandidates(for: time, keeping: [hand.id])
        let strict = try pool.select(preferredIDs: ranked)
        #expect(strict.conflictingManualIDs == [hand.id])
        #expect(strict.tracks.map(\.id) == [long.id])
        let alternative = try pool.selectKeepingConflicts(preferredIDs: ranked)
        let kept = try #require(alternative)
        #expect(kept.tracks.map(\.id) == [hand.id, fits.id])
        #expect(kept.totalDuration == 300)
        let count = try PlaylistRequest(.init(favoritesOnly: true, target: .count(1)))
        let one = try await actor.playlistCandidates(for: count, keeping: [hand.id])
        #expect(try one.selectKeepingConflicts(preferredIDs: ranked)?.tracks.map(\.id) == [hand.id])
        let two = try await actor.playlistCandidates(for: count, keeping: [hand.id, fits.id])
        #expect(try two.selectKeepingConflicts(preferredIDs: ranked) == nil)
    }

    @Test func handReAddWinsOverAnEarlierRemoval() async throws {
        let readded = track("Re-added")
        let removed = track("Removed")
        let actor = try library([readded, removed])
        let request = try PlaylistRequest(.init())
        let pool = try await actor.playlistCandidates(for: request, excluding: [readded.id, removed.id], keeping: [readded.id])
        let result = try pool.select()
        #expect(result.tracks.map(\.id) == [readded.id])
        #expect(result.conflictingManualIDs.isEmpty)
    }

    @Test func manualExceptionsStillNeedAnExistingRowAndRoomUnderStrictLimits() async throws {
        let first = track("First")
        let second = track("Second")
        let missing = UUID()
        let actor = try library([first, second])
        let prior = try PlaylistRequest(.init(favoritesOnly: true))
        let limits: [PlaylistRequest.Criteria] = [
            .init(favoritesOnly: true, maxPerArtist: 1),
            .init(favoritesOnly: true, target: .count(1)),
            .init(favoritesOnly: true, target: .atMostMinutes(5)),
        ]
        for limit in limits {
            let pool = try await actor.playlistCandidates(for: PlaylistRequest(limit), prior: prior, keeping: [first.id, second.id, missing])
            let selection = try pool.select()
            #expect(selection.tracks.map(\.id) == [first.id])
            #expect(selection.conflictingManualIDs == [second.id, missing])
            #expect(try pool.selectKeepingConflicts(preferredIDs: []) == nil)
        }
    }

    @Test func cancelledScanDoesNotPublish() async throws {
        let actor = try library([track("Match")])
        let request = try PlaylistRequest(.init())
        let scan = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await actor.playlistCandidates(for: request)
        }
        await #expect(throws: CancellationError.self) { try await scan.value }
    }

    @Test func cancellationDuringScanStopsBeforeTheNextRow() async throws {
        let actor = try library([track("First"), track("Second"), track("Third")])
        let scan = Task { try await actor.cancelAfterFirstPlaylistRow() }
        await #expect(throws: CancellationError.self) { try await scan.value }
        let retry = try await actor.playlistCandidates(for: PlaylistRequest(.init()))
        #expect(try retry.select().tracks.count == 3)
    }

    private func library(_ tracks: [Track] = []) throws -> TrackDataActor {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)
        for track in tracks { context.insert(track) }
        try context.save()
        return TrackDataActor(modelContainer: container)
    }

    private func track(_ title: String, artist: String = "Artist", seconds: TimeInterval = 180) -> Track {
        Track(url: URL(filePath: "/tmp/\(title).flac"), title: title, artist: artist, album: "Album", audioFormat: "FLAC", duration: seconds)
    }
}

private extension TrackDataActor {
    func cancelAfterFirstPlaylistRow() throws {
        var visited = 0
        defer { #expect(visited == 1) }
        try enumeratePlaylistTracks { _ in
            visited += 1
            if visited == 1 { withUnsafeCurrentTask { $0?.cancel() } }
        }
    }
}
