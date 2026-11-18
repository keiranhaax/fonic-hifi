@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class DataManagerPaginationTests: XCTestCase {
    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(SchemaV3.models)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none,
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private func makeDataManager(container: ModelContainer) async -> DataManager {
        await MainActor.run {
            DataManager(container: container, isFallback: false)
        }
    }

    func testLibraryTracksForPlaybackReturnsEveryTrackNewestFirst() async throws {
        let container = try makeInMemoryContainer()
        let dataManager = await makeDataManager(container: container)
        for index in 0 ..< 1_001 {
            let track = Track(
                url: URL(fileURLWithPath: "/tmp/playback-track-\(index).flac"),
                title: "Track \(index)",
                artist: "Artist",
                album: "Album",
                audioFormat: "FLAC"
            )
            track.dateAdded = Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            track.trackNumber = index
            track.replayGainTrack = -3
            dataManager.mainContext.insert(track)
        }
        try dataManager.mainContext.save()

        let tracks = try await dataManager.libraryTracksForPlayback()

        XCTAssertEqual(tracks.count, 1_001, "no page cap")
        XCTAssertEqual(tracks.first?.title, "Track 1000")
        XCTAssertEqual(tracks.last?.title, "Track 0")
        let representation = try XCTUnwrap(tracks.first).asTrackRepresentation()
        XCTAssertEqual(representation.trackNumber, 1_000)
        XCTAssertEqual(representation.replayGainTrack, -3)
    }

    func testSearchArtistsRespectsPagination() async throws {
        let container = try makeInMemoryContainer()
        let dataManager = await makeDataManager(container: container)

        try await MainActor.run {
            for index in 0 ..< 60 {
                let artist = Artist(name: String(format: "Artist-%03d", index))
                dataManager.mainContext.insert(artist)
            }
            try dataManager.mainContext.save()
        }

        let repository = dataManager.makeLibraryRepository()
        let firstPage = try await repository.artists(page: 0, pageSize: 15, searchQuery: "Artist")
        XCTAssertEqual(firstPage.items.count, 15)
        XCTAssertTrue(firstPage.hasMore)
        XCTAssertEqual(firstPage.items.first?.name, "Artist-000")
        XCTAssertEqual(firstPage.items.last?.name, "Artist-014")

        let thirdPage = try await repository.artists(page: 2, pageSize: 15, searchQuery: "Artist")
        XCTAssertEqual(thirdPage.items.count, 15)
        XCTAssertTrue(thirdPage.hasMore)
        XCTAssertEqual(thirdPage.items.first?.name, "Artist-030")
        XCTAssertEqual(thirdPage.items.last?.name, "Artist-044")

        let finalPage = try await repository.artists(page: 3, pageSize: 15, searchQuery: "Artist")
        XCTAssertEqual(finalPage.items.count, 15)
        XCTAssertFalse(finalPage.hasMore)
        XCTAssertEqual(finalPage.items.first?.name, "Artist-045")
        XCTAssertEqual(finalPage.items.last?.name, "Artist-059")
    }

    func testSearchPlaylistsRespectsPagination() async throws {
        let container = try makeInMemoryContainer()
        let dataManager = await makeDataManager(container: container)

        try await MainActor.run {
            for index in 0 ..< 40 {
                let playlist = Playlist(name: String(format: "Playlist-%03d", index))
                dataManager.mainContext.insert(playlist)
            }
            try dataManager.mainContext.save()
        }

        let repository = dataManager.makeLibraryRepository()
        let firstPage = try await repository.playlists(page: 0, pageSize: 10, searchQuery: "Playlist")
        XCTAssertEqual(firstPage.items.count, 10)
        XCTAssertTrue(firstPage.hasMore)
        XCTAssertEqual(firstPage.items.first?.name, "Playlist-000")
        XCTAssertEqual(firstPage.items.last?.name, "Playlist-009")

        let middlePage = try await repository.playlists(page: 2, pageSize: 10, searchQuery: "Playlist")
        XCTAssertEqual(middlePage.items.count, 10)
        XCTAssertTrue(middlePage.hasMore)
        XCTAssertEqual(middlePage.items.first?.name, "Playlist-020")
        XCTAssertEqual(middlePage.items.last?.name, "Playlist-029")

        let finalPage = try await repository.playlists(page: 3, pageSize: 10, searchQuery: "Playlist")
        XCTAssertEqual(finalPage.items.count, 10)
        XCTAssertFalse(finalPage.hasMore)
        XCTAssertEqual(finalPage.items.first?.name, "Playlist-030")
        XCTAssertEqual(finalPage.items.last?.name, "Playlist-039")
    }

    func testCompleteTrackSearchHasNoHiddenResultCap() async throws {
        let container = try makeInMemoryContainer()
        let dataManager = await makeDataManager(container: container)

        try await MainActor.run {
            for index in 0 ..< 125 {
                let track = Track(
                    url: URL(fileURLWithPath: "/tmp/search-track-\(index).flac"),
                    title: String(format: "Needle-%03d", index),
                    artist: "Search Artist",
                    album: "Search Album",
                    audioFormat: "FLAC",
                    duration: 180,
                )
                dataManager.mainContext.insert(track)
            }
            try dataManager.mainContext.save()
        }

        let repository = dataManager.makeLibraryRepository()
        var matches: [TrackEntity] = []
        var page = 0
        var hasMore = true
        while hasMore {
            let result = try await repository.tracks(page: page, pageSize: 50, searchQuery: "Needle", sort: .titleAscending)
            matches += result.items
            hasMore = result.hasMore
            page = result.nextPage
        }

        XCTAssertEqual(matches.count, 125)
        XCTAssertEqual(matches.first?.title, "Needle-000")
        XCTAssertEqual(matches.last?.title, "Needle-124")
    }

    func testLibraryInvalidationAdvancesOneRevision() async throws {
        let container = try makeInMemoryContainer()
        let dataManager = await makeDataManager(container: container)

        XCTAssertEqual(dataManager.libraryRevision, 0)

        dataManager.invalidateLibrary()

        XCTAssertEqual(dataManager.libraryRevision, 1)
    }

    func testSuccessfulImportInvalidatesLibraryAndRepositoryReturnsTrack() async throws {
        let container = try makeInMemoryContainer()
        let dataManager = await makeDataManager(container: container)
        let sourceURL = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)

        XCTAssertEqual(dataManager.libraryRevision, 0)

        await dataManager.importService.executeImportPipeline(urls: [sourceURL])

        XCTAssertEqual(dataManager.libraryRevision, 1)
        let page = try await dataManager.makeLibraryRepository().tracks(
            page: 0,
            pageSize: 20,
            searchQuery: nil
        )
        let importedTrack = try XCTUnwrap(page.items.first)
        XCTAssertEqual(page.items.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: importedTrack.fileURL.path))

        try? FileManager.default.removeItem(at: importedTrack.fileURL)
    }
}
