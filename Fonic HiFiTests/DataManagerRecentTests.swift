@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class DataManagerRecentTests: XCTestCase {
    private var container: ModelContainer!
    private var manager: DataManager!
    private var temporaryDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()

        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)

        let schema = Schema([
            Track.self,
            Album.self,
            Artist.self,
            Playlist.self,
            RecentSearch.self,
            ListeningSession.self
        ])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: schema, configurations: [configuration])
        manager = DataManager(container: container, isFallback: false)
    }

    override func tearDown() async throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        manager = nil
        container = nil
        temporaryDirectory = nil
        try await super.tearDown()
    }

    func testGetRecentlyAddedTracksReturnsNewestFirst() async throws {
        let baseDate = Date()
        for index in 0..<5 {
            try insertTrack(
                name: "Track-\(index)",
                dateAdded: baseDate.addingTimeInterval(Double(index) * 60)
            )
        }
        try manager.mainContext.save()

        let recent = try await manager.getRecentlyAddedTracks(limit: 3)
        XCTAssertEqual(recent.count, 3)
        XCTAssertEqual(recent.first?.title, "Track-4")
        XCTAssertEqual(recent.map(\.title), ["Track-4", "Track-3", "Track-2"])
    }

    func testGetRecentlyPlayedTracksFiltersByPlaybackDate() async throws {
        let baseDate = Date()

        try insertTrack(
            name: "NeverPlayed",
            dateAdded: baseDate,
            lastPlayed: nil
        )

        try insertTrack(
            name: "Yesterday",
            dateAdded: baseDate,
            lastPlayed: baseDate.addingTimeInterval(-86_400)
        )

        try insertTrack(
            name: "Today",
            dateAdded: baseDate,
            lastPlayed: baseDate
        )

        try manager.mainContext.save()

        let played = try await manager.getRecentlyPlayedTracks(limit: 5)
        XCTAssertEqual(played.count, 2)
        XCTAssertEqual(played.map(\.title), ["Today", "Yesterday"])
    }

    func testRecentSearchDelegationFlowsThroughActor() async throws {
        try await manager.addRecentSearch("ambient")
        try await manager.addRecentSearch("jazz")

        var searches = try await manager.getRecentSearches(limit: 10)
        XCTAssertEqual(searches.count, 2)
        XCTAssertEqual(searches.first?.query, "jazz")

        try await manager.clearRecentSearches()
        searches = try await manager.getRecentSearches(limit: 5)
        XCTAssertTrue(searches.isEmpty)
    }

    func testGetAllArtistsReturnsSortedByName() async throws {
        try insertArtist(name: "Zeppelin")
        try insertArtist(name: "ABBA")
        try insertArtist(name: "Metallica")
        try manager.mainContext.save()

        let artists = try await manager.getAllArtists(limit: 10)
        XCTAssertEqual(artists.count, 3)
        XCTAssertEqual(artists.map { $0.name }, ["ABBA", "Metallica", "Zeppelin"])
    }

    func testGetUniqueGenresReturnsDistinctGenresSorted() async throws {
        try insertTrack(name: "Track1", dateAdded: Date(), genre: "Rock")
        try insertTrack(name: "Track2", dateAdded: Date(), genre: "Jazz")
        try insertTrack(name: "Track3", dateAdded: Date(), genre: "Rock") // Duplicate
        try insertTrack(name: "Track4", dateAdded: Date(), genre: "Electronic")
        try insertTrack(name: "Track5", dateAdded: Date(), genre: nil) // No genre
        try insertTrack(name: "Track6", dateAdded: Date(), genre: "") // Empty genre is ignored
        try manager.mainContext.save()

        let genres = try await manager.getUniqueGenres()
        XCTAssertEqual(genres, ["Electronic", "Jazz", "Rock"])
    }

    func testGetAllAlbumsReturnsSortedByDateAdded() async throws {
        let baseDate = Date()
        try insertAlbum(title: "Old Album", dateAdded: baseDate.addingTimeInterval(-3600))
        try insertAlbum(title: "New Album", dateAdded: baseDate)
        try insertAlbum(title: "Mid Album", dateAdded: baseDate.addingTimeInterval(-1800))
        try manager.mainContext.save()

        let albums = try await manager.getAllAlbums(limit: 10)
        XCTAssertEqual(albums.count, 3)
        XCTAssertEqual(albums.map { $0.title }, ["New Album", "Mid Album", "Old Album"])
    }

    func testContinueListeningUsesOnlyThePositionOfTheLatestSession() async throws {
        let track = try insertTrack(name: "Resume", dateAdded: Date())
        let start = Date().addingTimeInterval(-100)
        try insertListeningSession(trackId: track.id, startedAt: start)
        try manager.mainContext.save()
        let point = ListeningSessionService.ResumePoint(trackID: track.id, startedAt: start, position: 62)
        let recent = try await manager.continueListeningItems(limit: 3, positions: [point])
        XCTAssertEqual(recent.first?.position, 62)
        try insertListeningSession(trackId: track.id, startedAt: start.addingTimeInterval(70))
        try manager.mainContext.save()
        let superseded = try await manager.continueListeningItems(limit: 3, positions: [point])
        XCTAssertEqual(superseded.map(\.track.id), [track.id])
        XCTAssertNil(superseded.first?.position, "An older session must never supply the seek position")
        let legacy = try await manager.continueListeningItems(limit: 3, positions: [])
        XCTAssertEqual(legacy.map(\.track.id), [track.id])
        XCTAssertNil(legacy.first?.position)
    }

    func testContinueListeningDeduplicatesRepeatedSessionsForOneTrack() async throws {
        let track = try insertTrack(name: "Repeated", dateAdded: Date())
        let baseDate = Date()
        try insertListeningSession(trackId: track.id, startedAt: baseDate.addingTimeInterval(-60))
        try insertListeningSession(trackId: track.id, startedAt: baseDate.addingTimeInterval(-120))
        try manager.mainContext.save()

        let tracks = try await manager.getContinueListeningTracks(limit: 3)

        XCTAssertEqual(tracks.map(\.id), [track.id])
    }

    func testContinueListeningFillsLimitWithUniqueTracksInSessionRecencyOrder() async throws {
        let first = try insertTrack(name: "First", dateAdded: Date())
        let second = try insertTrack(name: "Second", dateAdded: Date())
        let third = try insertTrack(name: "Third", dateAdded: Date())
        let baseDate = Date()

        // Interleave duplicate sessions. The newest session for each track
        // determines the returned order, and duplicates do not consume limit.
        try insertListeningSession(trackId: first.id, startedAt: baseDate.addingTimeInterval(-60))
        try insertListeningSession(trackId: second.id, startedAt: baseDate.addingTimeInterval(-120))
        try insertListeningSession(trackId: first.id, startedAt: baseDate.addingTimeInterval(-180))
        try insertListeningSession(trackId: third.id, startedAt: baseDate.addingTimeInterval(-240))
        try insertListeningSession(trackId: second.id, startedAt: baseDate.addingTimeInterval(-300))
        try manager.mainContext.save()

        let tracks = try await manager.getContinueListeningTracks(limit: 3)

        XCTAssertEqual(tracks.map(\.id), [first.id, second.id, third.id])
    }

    func testContinueListeningPagesPastDuplicateSessionsToFillLimit() async throws {
        let repeated = try insertTrack(name: "Repeated Page", dateAdded: Date())
        let firstOlderTrack = try insertTrack(name: "First Older", dateAdded: Date())
        let secondOlderTrack = try insertTrack(name: "Second Older", dateAdded: Date())
        let baseDate = Date()

        for index in 0..<51 {
            try insertListeningSession(
                trackId: repeated.id,
                startedAt: baseDate.addingTimeInterval(-Double(index))
            )
        }
        try insertListeningSession(
            trackId: firstOlderTrack.id,
            startedAt: baseDate.addingTimeInterval(-100)
        )
        try insertListeningSession(
            trackId: secondOlderTrack.id,
            startedAt: baseDate.addingTimeInterval(-101)
        )
        try manager.mainContext.save()

        let tracks = try await manager.getContinueListeningTracks(limit: 3)

        XCTAssertEqual(tracks.map(\.id), [repeated.id, firstOlderTrack.id, secondOlderTrack.id])
    }

    func testContinueListeningSkipsATrackWhoseNewestSessionIsFinished() async throws {
        let finished = try insertTrack(name: "Finished Later", dateAdded: Date())
        let unfinished = try insertTrack(name: "Still Unfinished", dateAdded: Date())
        let baseDate = Date()

        // The newest session decides each track: the older half-played session
        // of a track finished since must not bring it back.
        try insertListeningSession(
            trackId: finished.id,
            startedAt: baseDate.addingTimeInterval(-60),
            completionPercentage: 0.97
        )
        try insertListeningSession(trackId: unfinished.id, startedAt: baseDate.addingTimeInterval(-120))
        try insertListeningSession(trackId: finished.id, startedAt: baseDate.addingTimeInterval(-180))
        try manager.mainContext.save()

        let tracks = try await manager.getContinueListeningTracks(limit: 3)

        XCTAssertEqual(tracks.map(\.id), [unfinished.id])
    }

    private func insertAlbum(title: String, dateAdded: Date = Date()) throws {
        let album = Album(title: title, albumArtist: "Artist")
        album.dateAdded = dateAdded
        manager.mainContext.insert(album)
    }

    private func insertArtist(name: String) throws {
        let artist = Artist(name: name)
        manager.mainContext.insert(artist)
    }

    @discardableResult
    private func insertTrack(
        name: String,
        dateAdded: Date,
        lastPlayed: Date? = nil,
        genre: String? = nil
    ) throws -> Track {
        let url = temporaryDirectory.appendingPathComponent("\(name).flac")
        let data = Data(repeating: 0xAB, count: 2048)
        try data.write(to: url)

        let track = Track(
            url: url,
            title: name,
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 180,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 2,
            isLossless: true
        )

        track.dateAdded = dateAdded
        track.lastPlayed = lastPlayed
        track.genre = genre
        manager.mainContext.insert(track)
        return track
    }

    private func insertListeningSession(
        trackId: UUID,
        startedAt: Date,
        completionPercentage: Double = 0.5
    ) throws {
        let session = ListeningSession(
            trackId: trackId,
            startedAt: startedAt,
            durationListened: 90,
            trackDuration: 180,
            completionPercentage: completionPercentage,
            wasSkipped: true,
            wasCompleted: false
        )
        manager.mainContext.insert(session)
    }
}
