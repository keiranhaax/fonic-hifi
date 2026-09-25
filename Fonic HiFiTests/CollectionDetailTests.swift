import SwiftData
import XCTest
@testable import Fonic_HiFi

@MainActor
final class CollectionDetailTests: XCTestCase {
    private func container() throws -> ModelContainer {
        let schema = Schema(versionedSchema: SchemaV3.self)
        return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
    }

    func testArtistDetailsReadExactCollectionWithoutChangingLibraryTabState() async throws {
        let container = try container()
        let context = container.mainContext
        let artist = "Exact Artist"
        for index in 0 ..< 7 {
            let name = index == 6 ? "Exact Artist Ensemble" : artist
            let album = Album(title: "Release \(index)", albumArtist: name, year: 2020 + index)
            let track = Track(url: URL(fileURLWithPath: "/fixture/\(index).wav"), title: "Song \(index)", artist: name, album: album.title, audioFormat: "WAV")
            track.albumRelation = album
            context.insert(album)
            context.insert(track)
        }
        try context.save()
        let viewModel = LibraryViewModel(repository: SwiftDataLibraryRepository(container: container), configuration: .init(pageSize: 2, prefetchThreshold: 1))
        await viewModel.refresh(section: .albums, query: nil)
        let visibleIDs = viewModel.albums.map(\.id)
        let albums = try await viewModel.albums(by: artist)
        let tracks = try await viewModel.tracks(by: artist)
        XCTAssertEqual(albums.count, 6)
        XCTAssertEqual(tracks.count, 6)
        XCTAssertEqual(albums.map(\.year), [2025, 2024, 2023, 2022, 2021, 2020])
        XCTAssertEqual(viewModel.albums.map(\.id), visibleIDs)
        XCTAssertTrue(viewModel.tracks.isEmpty)
    }

    func testAlbumProjectionPreservesExistingLocalCreditsAndReleaseMetadata() async throws {
        let container = try container()
        let album = Album(title: "Release", albumArtist: "Artist", releaseType: .ep)
        album.producer = "Producer"
        album.notes = "Local notes"
        let track = Track(url: URL(fileURLWithPath: "/fixture/track.wav"), title: "Song", artist: "Artist", album: album.title, audioFormat: "WAV", duration: 123)
        track.composer = "Composer"
        track.albumRelation = album
        container.mainContext.insert(album)
        container.mainContext.insert(track)
        try container.mainContext.save()
        let repository = SwiftDataLibraryRepository(container: container)
        let page = try await repository.albums(page: 0, pageSize: 10, searchQuery: nil)
        let projected = try XCTUnwrap(page.items.first)
        XCTAssertEqual(projected.releaseType, "EP")
        XCTAssertEqual(projected.producer, "Producer")
        XCTAssertEqual(projected.notes, "Local notes")
        XCTAssertEqual(projected.totalDuration, 123)
        let tracks = try await repository.tracks(inAlbum: album.id)
        XCTAssertEqual(tracks.first?.composer, "Composer")
        XCTAssertEqual(tracks.first?.asTrackRepresentation().composer, "Composer")
    }

    func testCreditsCombineRolesAndOmitMissingContributors() {
        let credits = CollectionCredit.grouped(artist: " Artist ", producer: "Artist", composers: ["Artist", "Composer", "Composer", "  "])
        XCTAssertEqual(credits.map(\.name), ["Artist", "Composer"])
        XCTAssertEqual(credits.map(\.roles), [["Artist", "Producer", "Composer"], ["Composer"]])
        XCTAssertTrue(CollectionCredit.grouped(artist: "", producer: nil, composers: []).isEmpty)
    }

    func testDetailRefreshReadsUpdatedMetadataWithoutReplacingLibraryPages() async throws {
        let container = try container()
        let artist = Artist(name: "Refresh Artist")
        let album = Album(title: "Refresh Album", albumArtist: artist.name)
        container.mainContext.insert(artist)
        container.mainContext.insert(album)
        try container.mainContext.save()
        let viewModel = LibraryViewModel(repository: SwiftDataLibraryRepository(container: container))
        await viewModel.refresh(section: .artists, query: nil)
        await viewModel.refresh(section: .albums, query: nil)
        let artistIDs = viewModel.artists.map(\.id)
        let albumIDs = viewModel.albums.map(\.id)
        artist.biography = "New biography"
        album.notes = "New notes"
        artist.name = "Renamed Artist"
        album.title = "Renamed Album"
        container.mainContext.insert(Artist(name: "Refresh Artist"))
        container.mainContext.insert(Album(title: "Refresh Album", albumArtist: "Refresh Artist"))
        try container.mainContext.save()
        let refreshedArtist = try await viewModel.artistDetails(id: artist.id)
        let refreshedAlbum = try await viewModel.albumDetails(id: album.id)
        XCTAssertEqual(refreshedArtist?.biography, "New biography")
        XCTAssertEqual(refreshedAlbum?.notes, "New notes")
        XCTAssertEqual(refreshedArtist?.name, "Renamed Artist")
        XCTAssertEqual(refreshedAlbum?.title, "Renamed Album")
        XCTAssertEqual(viewModel.artists.map(\.id), artistIDs)
        XCTAssertEqual(viewModel.albums.map(\.id), albumIDs)
    }

    func testCollectionTotalsStayFreshAfterTrackUpdatesAndDeletion() async throws {
        let container = try container()
        let context = container.mainContext
        let artist = Artist(name: "Totals Artist")
        let album = Album(title: "Totals Album", albumArtist: artist.name)
        context.insert(artist)
        context.insert(album)
        album.artistRelation = artist
        let first = Track(url: URL(fileURLWithPath: "/fixture/first.wav"), title: "First",
                          artist: artist.name, album: album.title, audioFormat: "WAV", duration: 120)
        first.albumRelation = album
        first.artistRelation = artist
        first.playCount = 2
        context.insert(first)
        try context.save()
        let repository = SwiftDataLibraryRepository(container: container)
        let initialAlbum = try await repository.album(id: album.id)
        XCTAssertEqual(initialAlbum?.trackCount, 1)
        XCTAssertEqual(initialAlbum?.totalDuration, 120)
        first.playCount = 5
        first.duration = 150
        let second = Track(url: URL(fileURLWithPath: "/fixture/second.wav"), title: "Second",
                           artist: artist.name, album: album.title, audioFormat: "WAV", duration: 60)
        second.albumRelation = album
        second.artistRelation = artist
        context.insert(second)
        try context.save()
        let updatedAlbum = try await repository.albums(page: 0, pageSize: 1, searchQuery: nil).items.first
        let updatedArtist = try await repository.artist(id: artist.id)
        XCTAssertEqual(updatedAlbum?.trackCount, 2)
        XCTAssertEqual(updatedAlbum?.totalDuration, 210)
        XCTAssertEqual(updatedAlbum?.playCount, 5)
        XCTAssertEqual(updatedArtist?.trackCount, 2)
        XCTAssertEqual(updatedArtist?.playCount, 5)
        context.delete(first)
        try context.save()
        let finalAlbum = try await repository.album(id: album.id)
        let finalArtist = try await repository.artists(page: 0, pageSize: 1, searchQuery: nil).items.first
        XCTAssertEqual(finalAlbum?.trackCount, 1)
        XCTAssertEqual(finalAlbum?.totalDuration, 60)
        XCTAssertEqual(finalArtist?.trackCount, 1)
        XCTAssertEqual(finalArtist?.playCount, 0)
    }
}
