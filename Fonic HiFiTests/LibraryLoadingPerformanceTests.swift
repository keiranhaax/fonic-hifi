import CoreFoundation
import OSLog
import SwiftData
import XCTest
@testable import Fonic_HiFi

@MainActor
final class LibraryLoadingPerformanceTests: XCTestCase {
    func testLoadingTenThousandTrackLibrary() async throws {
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
        let manager = DataManager(container: container, isFallback: false)
        let repository = manager.makeLibraryRepository()

        for iteration in 0 ..< 3 {
            let complete = try await record("complete-search-\(iteration)") {
                try await manager.searchTracks("Scale")
            }
            XCTAssertEqual(complete.count, 10_000)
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
