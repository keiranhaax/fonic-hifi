@testable import Fonic_HiFi
import Foundation
import SwiftData
import Testing

@Suite("Home recommendation shortlist")
struct PlaylistShortlistTests {
    struct Metrics: Equatable {
        let artists: Int
        let recent: Int
        let playable: Int
    }

    enum Library: CaseIterable {
        case recentFavorites, olderFavorites, singleArtist, limitedVariety, allRecent, sparse

        var expected: (before: Metrics, after: Metrics) {
            switch self {
            case .recentFavorites:
                (.init(artists: 11, recent: 10, playable: 20), .init(artists: 20, recent: 1, playable: 20))
            case .olderFavorites:
                (.init(artists: 11, recent: 0, playable: 20), .init(artists: 20, recent: 0, playable: 20))
            case .singleArtist:
                (.init(artists: 1, recent: 10, playable: 20), .init(artists: 1, recent: 0, playable: 20))
            case .limitedVariety:
                (.init(artists: 5, recent: 10, playable: 20), .init(artists: 5, recent: 4, playable: 20))
            case .allRecent:
                (.init(artists: 7, recent: 20, playable: 20), .init(artists: 20, recent: 20, playable: 20))
            case .sparse:
                (.init(artists: 7, recent: 3, playable: 7), .init(artists: 7, recent: 3, playable: 7))
            }
        }

        func artist(index: Int, favorite: Bool) -> String {
            switch self {
            case .singleArtist: index.isMultiple(of: 2) ? "Solo" : "  SOLO\n"
            case .limitedVariety: favorite ? "Favorite \(index % 4)" : "Catalog"
            case .sparse: "Artist \(index)"
            default: favorite ? "Favorite" : "Artist \(index)"
            }
        }
    }

    @Test(arguments: Library.allCases)
    func compareWithRoundRobin(_ library: Library) async throws {
        let now = Date.now
        let (actor, available) = try seed(library, now: now)
        let pool = try await actor.recommendationPool(limit: 20, forHomeMix: true)
        let before = try await actor.getRecommendationCandidates(limit: 20)
        let after = actor.recommendationShortlist(from: pool, limit: 20, now: now)
        let offered = try await actor.getHomeMixCandidates(limit: 20)
        let revisited = try await actor.getHomeMixCandidates(limit: 20)

        #expect(Set(pool.map(\.trackID)) == available)
        #expect(pool.count == available.count)
        #expect(before.map(\.trackID) == pool.prefix(20).map(\.trackID))
        #expect(metrics(before, available: available, now: now) == library.expected.before)
        #expect(metrics(after, available: available, now: now) == library.expected.after)
        #expect(artists(before).isSubset(of: artists(after)))
        if library == .recentFavorites {
            #expect(after.filter(\.isFavorite).count == 1)
        }
        #expect(after.count == before.count)
        #expect(offered.map(\.trackID) == after.map(\.trackID))
        #expect(revisited.map(\.trackID) == offered.map(\.trackID))
    }

    @Test func lateOlderTrackRepresentsItsOriginalArtistBeforeNewArtistsFillTheLimit() throws {
        let now = Date.now
        let (actor, _) = try seed(.sparse, now: now)
        let pool = ["A", "A", "B", "C", "D", "E", " c "].enumerated().map { index, artist in
            RecommendationCandidateData(
                trackID: UUID(), title: "Song \(index)", artist: artist, album: "Collection",
                lastPlayed: index < 4 ? now : nil
            )
        }
        let offered = actor.recommendationShortlist(from: pool, limit: 4, now: now)
        #expect(offered.map(\.trackID) == [pool[4], pool[6], pool[0], pool[2]].map(\.trackID))
    }

    @Test func surpriseMeRetainsRoundRobinOrderAcrossOverlappingBuckets() async throws {
        let (actor, _) = try seed(.recentFavorites, now: .now, groupSize: 50)
        let offered = try await actor.getRecommendationCandidates(limit: 40)
        // Each cycle takes two favorites, then the newest and oldest unplayed tracks.
        let indices = (0 ..< 10).flatMap { cycle -> [Int] in
            let favorite = 49 - 2 * cycle
            return [favorite, favorite - 1, 99 - cycle, 50 + cycle]
        }
        #expect(offered.map(\.title) == indices.map { "Song \($0)" })
    }

    @Test func tiedHomeBucketsStayStableAtBothLimits() async throws {
        let (actor, available) = try seed(.recentFavorites, now: .now, groupSize: 50, tied: true)
        for limit in [20, 40] {
            let first = try await actor.getHomeMixCandidates(limit: limit)
            let second = try await actor.getHomeMixCandidates(limit: limit)
            let ids = first.map(\.trackID)
            #expect(ids.count == limit)
            #expect(Set(ids).count == limit)
            #expect(Set(ids).isSubset(of: available))
            #expect(second.map(\.trackID) == ids)
        }
    }

    private func artists(_ tracks: [RecommendationCandidateData]) -> Set<String> {
        Set(tracks.map { $0.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            .subtracting(["", "unknown artist"])
    }

    private func metrics(_ tracks: [RecommendationCandidateData], available: Set<UUID>, now: Date) -> Metrics {
        let cutoff = now.addingTimeInterval(-7 * 86_400)
        let recent = tracks.filter { ($0.lastPlayed ?? .distantPast) >= cutoff }
        return Metrics(
            artists: artists(tracks).count,
            recent: recent.count,
            playable: Set(tracks.map(\.trackID)).intersection(available).count
        )
    }

    /// Favorites overlap the most-played bucket. Later additions also
    /// occupy the unplayed bucket except in the all-recent library.
    private func seed(
        _ library: Library, now: Date, groupSize: Int = 20, tied: Bool = false
    ) throws -> (TrackDataActor, Set<UUID>) {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        var available = Set<UUID>()
        let size = library == .sparse ? 4 : groupSize
        for index in 0 ..< (2 * size) {
            let favorite = index < size
            let song = Track(
                url: URL(filePath: "/tmp/shortlist-\(index).flac"), title: "Song \(index)",
                artist: library.artist(index: index, favorite: favorite),
                album: "Collection", audioFormat: "FLAC", duration: 180
            )
            song.dateAdded = now.addingTimeInterval(-Double(tied ? 100 : 100 - index) * 86_400)
            song.isFavorite = favorite
            if favorite || library == .allRecent {
                song.playCount = favorite ? 10 : 1
                song.lastPlayed = now.addingTimeInterval(library == .olderFavorites ? -30 * 86_400 : -86_400)
            }
            if library == .sparse && index == 0 {
                song.unavailableCheckCount = 1
                song.unavailableSince = now
                song.availabilityLastCheckedAt = now
            } else {
                available.insert(song.id)
            }
            context.insert(song)
        }
        try context.save()
        return (TrackDataActor(modelContainer: container), available)
    }
}
