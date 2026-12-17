import CoreFoundation
import OSLog
import SwiftData
import XCTest
@testable import Fonic_HiFi

@MainActor
final class LibraryLoadingPerformanceTests: XCTestCase {
    private func makeTenThousandTrackLibrary() throws -> DataManager {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("Library.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext
        let artists = (0 ..< 50).map { Artist(name: "Scale Artist \($0)") }
        let albums = (0 ..< 100).map { Album(title: "Scale Album \($0)", albumArtist: artists[$0 % 50].name) }
        artists.forEach(context.insert)
        for (index, album) in albums.enumerated() {
            album.artistRelation = artists[index % artists.count]
            context.insert(album)
        }
        for index in 0 ..< 10_000 {
            let track = Track(
                url: directory.appendingPathComponent("fixture-\(index).wav"),
                title: String(format: "Scale Track %05d", index),
                artist: artists[index % artists.count].name,
                album: albums[index % albums.count].title,
                audioFormat: "WAV", duration: 180
            )
            track.genre = "Genre \(index % 12)"
            track.playCount = index % 5
            track.albumRelation = albums[index % albums.count]
            track.artistRelation = artists[index % artists.count]
            context.insert(track)
        }
        try context.save()
        return DataManager(container: container, isFallback: false)
    }

    func testLoadingTenThousandTrackLibrary() async throws {
        let manager = try makeTenThousandTrackLibrary()
        let repository = manager.makeLibraryRepository()

        for iteration in 0 ..< 3 {
            let page = try await record("first-search-page-\(iteration)") {
                try await repository.tracks(page: 0, pageSize: 100, searchQuery: "Scale", sort: .titleAscending)
            }
            XCTAssertEqual(page.items.count, 100)
            XCTAssertTrue(page.hasMore)
            let search = LibraryViewModel(repository: repository, configuration: .init(pageSize: 25))
            await record("initial-search-categories-\(iteration)") { await search.search("Scale") }
            XCTAssertNil(search.lastError)
            XCTAssertEqual(search.tracks.count, 25)
            XCTAssertEqual(search.albums.count, 25)
            XCTAssertEqual(search.artists.count, 25)
            let genreList = try await record("genres-\(iteration)") { try await manager.getUniqueGenres() }
            XCTAssertEqual(genreList.count, 12)
            let albumPage = try await record("album-page-\(iteration)") {
                try await repository.albums(page: 0, pageSize: 25, searchQuery: nil)
            }
            let artistPage = try await record("artist-page-\(iteration)") {
                try await repository.artists(page: 0, pageSize: 25, searchQuery: nil)
            }
            XCTAssertTrue(albumPage.items.allSatisfy { $0.trackCount == 100 })
            XCTAssertTrue(artistPage.items.allSatisfy { $0.trackCount == 200 })
        }
    }

    func testSearchLatency() async throws {
        let manager = try makeTenThousandTrackLibrary()
        manager.mainContext.insert(Playlist(name: "Scale Mix"))
        try manager.mainContext.save()
        let search = LibraryViewModel(repository: manager.makeLibraryRepository(), configuration: .init(pageSize: 25))
        let signposter = OSSignposter(logger: Log.logger(.dataManager))

        func latency(_ query: String) async -> UInt64 {
            let interval = signposter.beginInterval("Library Search")
            let start = DispatchTime.now().uptimeNanoseconds
            await search.search(query)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            signposter.endInterval("Library Search", interval)
            XCTAssertNil(search.lastError)
            XCTAssertTrue(search.sectionErrors.isEmpty)
            return elapsed
        }

        // Expected first pages follow the Search tab's title sort (localized standard order).
        func firstPage(_ prefix: String, of count: Int) -> [String] {
            Array((0 ..< count).map { "\(prefix) \($0)" }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.prefix(25))
        }
        func moreResults() -> [Bool] {
            [.tracks, .albums, .artists, .playlists].map { search.hasMoreResults(in: $0) }
        }
        let expectedAlbums = firstPage("Scale Album", of: 100)
        let expectedArtists = firstPage("Scale Artist", of: 50)

        // Round 0 is the cold round: recorded, but outside the seven-round median.
        // Keep fixture setup, checks and reporting outside the timed intervals.
        var rows = ["round,broad_ns,selective_ns,miss_ns,total_ns"]
        for round in 0 ... 7 {
            let broad = await latency("Scale")
            XCTAssertEqual(search.tracks.map(\.title), (0 ..< 25).map { String(format: "Scale Track %05d", $0) })
            XCTAssertEqual(search.albums.map(\.title), expectedAlbums)
            XCTAssertEqual(search.artists.map(\.name), expectedArtists)
            XCTAssertEqual(search.playlists.map(\.name), ["Scale Mix"])
            XCTAssertEqual(moreResults(), [true, true, true, false])

            let selective = await latency("Track 06842")
            XCTAssertEqual(search.tracks.map(\.title), ["Scale Track 06842"])
            XCTAssertTrue(search.albums.isEmpty && search.artists.isEmpty && search.playlists.isEmpty)
            XCTAssertEqual(moreResults(), [false, false, false, false])

            let miss = await latency("Absent")
            XCTAssertTrue(search.tracks.isEmpty && search.albums.isEmpty && search.artists.isEmpty && search.playlists.isEmpty)
            XCTAssertEqual(moreResults(), [false, false, false, false])
            rows.append("\(round),\(broad),\(selective),\(miss),\(broad + selective + miss)")
        }
        let attachment = XCTAttachment(string: rows.joined(separator: "\n"))
        attachment.name = "SearchLatency"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The Library tab's album and artist pages, with and without a filter,
    /// carry the per-entity totals its rows and detail views show. Not timed:
    /// the Search rows show none of these values, so the latency benchmark
    /// leaves them to this test.
    func testLibraryPagesCarryCollectionTotals() async throws {
        let manager = try makeTenThousandTrackLibrary()
        let library = LibraryViewModel(repository: manager.makeLibraryRepository())
        func fixtureIndex(_ title: String) -> Int {
            Int(title.split(separator: " ").last ?? "") ?? -1
        }
        for query in [nil, "Scale"] as [String?] {
            await library.refreshInBackground(section: .albums, query: query, libraryRevision: 0)
            await library.refreshInBackground(section: .artists, query: query, libraryRevision: 0)
            XCTAssertTrue(library.sectionErrors.isEmpty)
            XCTAssertEqual(library.albums.count, 100)
            XCTAssertEqual(library.artists.count, 50)
            for album in library.albums {
                let index = fixtureIndex(album.title)
                XCTAssertEqual(album.trackCount, 100, album.title)
                XCTAssertEqual(album.playCount, 100 * (index % 5), album.title)
                XCTAssertEqual(album.totalDuration, 18_000, album.title)
            }
            for artist in library.artists {
                let index = fixtureIndex(artist.name)
                XCTAssertEqual(artist.trackCount, 200, artist.name)
                XCTAssertEqual(artist.playCount, 200 * (index % 5), artist.name)
                XCTAssertEqual(artist.albumCount, 2, artist.name)
            }
        }
    }

    private func record<Result>(_ name: String, operation: () async throws -> Result) async rethrows -> Result {
        let signposter = OSSignposter(logger: Log.logger(.dataManager))
        let interval = signposter.beginInterval("Library Loading")
        defer { signposter.endInterval("Library Loading", interval) }
        let start = CFAbsoluteTimeGetCurrent()
        let result = try await operation()
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTContext.runActivity(named: name) { activity in
            let attachment = XCTAttachment(string: "seconds=\(elapsed)")
            attachment.name = name
            attachment.lifetime = .keepAlways
            activity.add(attachment)
        }
        return result
    }
}
