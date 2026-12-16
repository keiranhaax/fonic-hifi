@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

private struct StoredNowPlayingTrack: CustomStringConvertible {
    var id: UUID
    var lyrics: String?
    var isFavorite: Bool

    var description: String {
        "\(id.uuidString.prefix(4)) lyrics \(lyrics == nil ? "none" : "some") favorite \(isFavorite)"
    }
}

private struct NowPlayingRequests: CustomStringConvertible {
    var stored: [StoredNowPlayingTrack]
    var requested: [UUID]

    var description: String {
        "stored \(stored), requested \(requested.map { String($0.uuidString.prefix(4)) })"
    }
}

/// Property tests for the Now Playing details (P-NPL-01): what the screen shows beyond the
/// display copy (lyrics, catalog fields, favorite) belongs to the track it was loaded for.
@MainActor
final class PlaybackNowPlayingPropertyTests: XCTestCase {
    private static let lyrics = ["Verse one\nVerse two", "A single line", "Ünïcode ♪\n\nSecond stanza"]

    private static func requests(using generator: inout QueueSeededRandomNumberGenerator) -> NowPlayingRequests {
        var stored: [StoredNowPlayingTrack] = []
        for _ in 0 ..< Int.random(in: 1 ... 5, using: &generator) {
            stored.append(StoredNowPlayingTrack(
                id: UUID.random(using: &generator),
                lyrics: Bool.random(using: &generator) ? lyrics.pick(using: &generator) : nil,
                isFavorite: Bool.random(using: &generator)
            ))
        }
        var requested: [UUID] = []
        for _ in 0 ..< Int.random(in: 2 ... 7, using: &generator) {
            if Int.random(in: 0 ..< 5, using: &generator) == 0 {
                requested.append(UUID.random(using: &generator))
            } else {
                requested.append(stored.pick(using: &generator).id)
            }
        }
        return NowPlayingRequests(stored: stored, requested: requested)
    }

    private func makeLibrary(_ stored: [StoredNowPlayingTrack]) throws -> SwiftDataLibraryRepository {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        for entry in stored {
            let track = Track(
                id: entry.id,
                url: URL(fileURLWithPath: "/tmp/now-playing-property-\(entry.id.uuidString).flac"),
                title: "Title \(entry.id.uuidString.prefix(4))",
                artist: "Artist",
                album: "Album",
                audioFormat: "FLAC",
                duration: 200
            )
            track.lyrics = entry.lyrics
            track.isFavorite = entry.isFavorite
            container.mainContext.insert(track)
        }
        try container.mainContext.save()
        return SwiftDataLibraryRepository(container: container)
    }

    /// What the details of `id` must carry: the stored row's own lyrics and favorite, or nothing
    /// at all for a track the library does not store, so the display copy stays the only source.
    private static func mismatch(of details: NowPlayingTrackDetails, for id: UUID, in stored: [StoredNowPlayingTrack]) -> String? {
        guard details.trackID == id else { return "details for \(details.trackID) were returned for \(id)" }
        guard let entry = stored.first(where: { $0.id == id }) else {
            if details.track != nil || details.lyrics != nil || details.isFavorite != nil {
                return "details for a track the library does not store carry data"
            }
            return nil
        }
        if details.track?.id != id { return "the stored row is another track's" }
        if details.lyrics != entry.lyrics { return "lyrics \(String(describing: details.lyrics)), stored \(String(describing: entry.lyrics))" }
        if details.isFavorite != entry.isFavorite { return "favorite \(String(describing: details.isFavorite)), stored \(entry.isFavorite)" }
        return nil
    }

    /// P-NPL-01: loads that overlap and finish in any order each return the details of the track
    /// they were asked for, with that track's own lyrics, catalog row and favorite, and nothing
    /// for a track the library does not store.
    func testEveryLoadReturnsTheDetailsOfItsOwnTrackInAnyCompletionOrder() async {
        let rates = PropertyHitRates(["unknownRequested", "storedRequested", "lyricsStored", "favoriteStored"])
        await forAll(cases: 30, { generator in Self.requests(using: &generator) }, { input in
            let repository = try self.makeLibrary(input.stored)
            var loads: [Task<NowPlayingTrackDetails, Error>] = []
            for id in input.requested {
                loads.append(Task { @MainActor in try await NowPlayingTrackDetails.load(trackID: id, from: repository) })
            }
            var returned: [NowPlayingTrackDetails] = []
            for load in loads {
                returned.append(try await load.value)
            }
            try require(returned.count == input.requested.count, "\(returned.count) results for \(input.requested.count) loads")
            // Results arrive in completion order; each must be self-consistent, and together they
            // must answer exactly the requested identities.
            for details in returned {
                if let problem = Self.mismatch(of: details, for: details.trackID, in: input.stored) { throw PropertyViolation(description: problem) }
            }
            let answered = returned.map(\.trackID).sorted { $0.uuidString < $1.uuidString }
            let asked = input.requested.sorted { $0.uuidString < $1.uuidString }
            try require(answered == asked, "the loads answered \(answered.count) identities that differ from the ones requested")
            rates.beginCase()
            rates.hit("unknownRequested", when: input.requested.contains { id in !input.stored.contains { $0.id == id } })
            rates.hit("storedRequested", when: input.requested.contains { id in input.stored.contains { $0.id == id } })
            rates.hit("lyricsStored", when: input.stored.contains { $0.lyrics != nil })
            rates.hit("favoriteStored", when: input.stored.contains { $0.isFavorite })
        })
        rates.assertReached()
    }

    /// P-NPL-01: a load that Now Playing cancelled (the track changed while it was in flight)
    /// never hands back details, for a stored or an unknown track, so a late result cannot
    /// replace what the new track shows. The next load for another track is unaffected.
    func testALoadCancelledByATrackChangeNeverReturnsDetails() async {
        await forAll(cases: 30, { generator in Self.requests(using: &generator) }, { input in
            let repository = try self.makeLibrary(input.stored)
            for (index, id) in input.requested.enumerated() {
                let abandoned = Task { @MainActor in try await NowPlayingTrackDetails.load(trackID: id, from: repository) }
                abandoned.cancel()
                switch await abandoned.result {
                case .success:
                    throw PropertyViolation(description: "a cancelled load returned details for \(id)")
                case let .failure(error):
                    try require(error is CancellationError, "a cancelled load failed with \(error)")
                }
                let next = input.requested[(index + 1) % input.requested.count]
                let details = try await NowPlayingTrackDetails.load(trackID: next, from: repository)
                if let problem = Self.mismatch(of: details, for: next, in: input.stored) { throw PropertyViolation(description: problem) }
            }
        })
    }
}
