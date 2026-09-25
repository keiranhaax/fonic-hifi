import XCTest
import SwiftData

@testable import Fonic_HiFi

@MainActor
final class DataManagerSearchAggregationTests: XCTestCase {
    func testSearchTracksFindsSavedTitle() async throws {
        let manager = try XCTUnwrap(DataManager.makePreviewDataManager())
        let track = Track(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("semantic-search.wav"),
            title: "Semantic Track",
            artist: "Semantic Artist",
            album: "Semantic Album",
            audioFormat: "WAV"
        )
        let artist = Artist(name: "Semantic Artist")
        let album = Album(title: "Semantic Album", albumArtist: "Semantic Artist")
        let playlist = Playlist(name: "Semantic Playlist")
        track.artistRelation = artist
        track.albumRelation = album
        playlist.addTrack(track.id)
        playlist.tracks = [track]
        manager.mainContext.insert(track)
        manager.mainContext.insert(artist)
        manager.mainContext.insert(album)
        manager.mainContext.insert(playlist)
        try manager.mainContext.save()

        let results = LibraryViewModel(repository: manager.makeLibraryRepository())
        await results.search("Semantic")

        XCTAssertEqual(results.tracks.map(\.title), ["Semantic Track"])
        XCTAssertEqual(results.albums.map(\.title), ["Semantic Album"])
        XCTAssertEqual(results.artists.map(\.name), ["Semantic Artist"])
        XCTAssertEqual(results.playlists.map(\.name), ["Semantic Playlist"])
    }

    func testSearchStartsWithOnePageAndPagingPreservesAllCategories() async throws {
        let manager = try XCTUnwrap(DataManager.makePreviewDataManager())
        let context = manager.mainContext
        let artist = Artist(name: "Bounded Artist")
        let album = Album(title: "Bounded Album", albumArtist: artist.name)
        let playlist = Playlist(name: "Bounded Playlist")
        playlist.systemIcon = "star.fill"
        context.insert(artist)
        context.insert(album)
        context.insert(playlist)
        var expectedIDs = Set<UUID>()
        for index in 0 ..< 61 {
            let track = Track(url: URL(fileURLWithPath: "/fixture/bounded-\(index).wav"),
                              title: String(format: "Bounded %02d", index), artist: artist.name,
                              album: album.title, audioFormat: "WAV")
            track.albumRelation = album
            track.artistRelation = artist
            expectedIDs.insert(track.id)
            context.insert(track)
        }
        try context.save()
        let model = LibraryViewModel(repository: manager.makeLibraryRepository(), configuration: .init(pageSize: 25))
        await model.search("Bounded")
        XCTAssertNil(model.lastError)
        XCTAssertEqual(model.tracks.count, 25)
        XCTAssertTrue(model.hasMoreResults(in: .tracks))
        XCTAssertEqual(model.playlists.first?.systemIcon, "star.fill")
        for expectedCount in [50, 61] {
            await model.loadNextPageIfNeeded(section: .tracks, currentItemIndex: .max, query: "Bounded")
            XCTAssertEqual(model.tracks.count, expectedCount)
            XCTAssertEqual(model.albums.map(\.id), [album.id])
            XCTAssertEqual(model.artists.map(\.id), [artist.id])
            XCTAssertEqual(model.playlists.map(\.id), [playlist.id])
        }
        XCTAssertEqual(Set(model.tracks.map(\.id)), expectedIDs)
        XCTAssertFalse(model.hasMoreResults(in: .tracks))
        await model.search("No matching content")
        XCTAssertTrue(model.tracks.isEmpty)
        XCTAssertTrue(model.albums.isEmpty)
        XCTAssertTrue(model.artists.isEmpty)
        XCTAssertTrue(model.playlists.isEmpty)
    }

    func testSearchTrackSelectionKeepsStoredLyricsRelationshipsAndCurrentAvailability() async throws {
        let manager = try XCTUnwrap(DataManager.makePreviewDataManager())
        let album = Album(title: "Snapshot Album", albumArtist: "Snapshot Artist")
        let track = Track(url: URL(fileURLWithPath: "/fixture/snapshot.wav"), title: "Snapshot Track",
                          artist: album.albumArtist, album: album.title, audioFormat: "WAV")
        track.lyrics = "Stored library lyrics"
        track.albumRelation = album
        manager.mainContext.insert(album)
        manager.mainContext.insert(track)
        try manager.mainContext.save()
        let results = LibraryViewModel(repository: manager.makeLibraryRepository())
        await results.search("Snapshot")
        let snapshot = try XCTUnwrap(results.tracks.first)

        track.url = URL(fileURLWithPath: "/fixture/relocated.wav")
        track.unavailableCheckCount = 1
        track.unavailableSince = Date()
        track.availabilityLastCheckedAt = track.unavailableSince
        try manager.mainContext.save()
        let selected = try XCTUnwrap(manager.track(id: snapshot.id))
        XCTAssertTrue(selected === track)
        XCTAssertEqual(selected.lyrics, "Stored library lyrics")
        XCTAssertEqual(selected.albumRelation?.id, album.id)
        XCTAssertEqual(selected.url.lastPathComponent, "relocated.wav")
        XCTAssertFalse(selected.fileAvailability.isAvailable)
        XCTAssertTrue(snapshot.isAvailable)
        manager.invalidateLibrary()
        await results.search("Snapshot")
        XCTAssertEqual(results.tracks.first?.isAvailable, false)

        track.unavailableCheckCount = 0
        track.unavailableSince = nil
        track.availabilityLastCheckedAt = nil
        try manager.mainContext.save()
        manager.invalidateLibrary()
        await results.search("Snapshot")
        XCTAssertEqual(results.tracks.first?.isAvailable, true)

        manager.mainContext.delete(track)
        try manager.mainContext.save()
        XCTAssertNil(try manager.track(id: snapshot.id))
    }

    func testSearchSelectionKeepsOriginalModelsAndLegacyAlbumTrackMatching() throws {
        let manager = try XCTUnwrap(DataManager.makePreviewDataManager())
        let album = Album(title: "Legacy Album", albumArtist: "Legacy Artist")
        let artist = Artist(name: album.albumArtist)
        let playlist = Playlist(name: "Legacy Playlist")
        let track = Track(url: URL(fileURLWithPath: "/fixture/legacy.wav"), title: "Legacy Track",
                          artist: artist.name, album: album.title, audioFormat: "WAV")
        manager.mainContext.insert(album)
        manager.mainContext.insert(artist)
        manager.mainContext.insert(playlist)
        manager.mainContext.insert(track)
        try manager.mainContext.save()
        let selectedAlbum = try XCTUnwrap(manager.album(id: album.id))
        XCTAssertTrue(selectedAlbum === album)
        XCTAssertTrue(try manager.artist(id: artist.id) === artist)
        XCTAssertTrue(try manager.playlist(id: playlist.id) === playlist)
        let tracks = try manager.mainContext.fetch(FetchDescriptor<Track>(predicate: AlbumSheetView.trackPredicate(for: selectedAlbum)))
        XCTAssertEqual(tracks.map(\.id), [track.id])
        XCTAssertNil(try manager.album(id: UUID()))
    }
}
