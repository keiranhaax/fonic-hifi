import Foundation
import SwiftData
import UIKit
import XCTest

@testable import Fonic_HiFi

@MainActor
final class ArtworkServiceTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var service: ArtworkService!
    private var tempDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        container = try ModelContainer(for: schema, configurations: [configuration])
        context = ModelContext(container)
        service = ArtworkService(container: container)

        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        service?.clearCache()
        service = nil
        context = nil
        container = nil
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        try await super.tearDown()
    }

    func testArtworkForTrackUsesCacheUntilCleared() async throws {
        let track = try makeTrack(
            title: "Track A",
            artist: "Artist A",
            album: "Album A",
            artwork: makePNGData(color: .systemBlue)
        )
        let originalData = track.artwork
        try context.save()

        let first = await service.artwork(for: track.id)
        XCTAssertEqual(first, originalData)

        track.artwork = makePNGData(color: .systemRed)
        let updatedData = track.artwork
        try context.save()

        let cached = await service.artwork(for: track.id)
        XCTAssertEqual(cached, originalData)

        service.clearCache()
        let refreshed = await service.artwork(for: track.id)
        XCTAssertEqual(refreshed, updatedData)
    }

    func testAlbumArtworkForMissingAlbumReturnsNil() async throws {
        try context.save()

        let result = await service.albumArtwork(for: UUID())

        XCTAssertNil(result)
    }

    func testAlbumArtworkByTitleAndArtistUsesCache() async throws {
        let track = try makeTrack(
            title: "Query Track",
            artist: "Query Artist",
            album: "Query Album",
            artwork: makePNGData(color: .systemPurple)
        )
        let originalData = track.artwork
        try context.save()

        let first = await service.albumArtwork(title: "Query Album", artist: "Query Artist")
        XCTAssertEqual(first, originalData)

        track.artwork = makePNGData(color: .black)
        let updatedData = track.artwork
        try context.save()

        let cached = await service.albumArtwork(title: "Query Album", artist: "Query Artist")
        XCTAssertEqual(cached, originalData)

        service.clearCache()
        let refreshed = await service.albumArtwork(title: "Query Album", artist: "Query Artist")
        XCTAssertEqual(refreshed, updatedData)
    }

    func testLoadArtworkDataDelegatesToTrackLookup() async throws {
        let track = try makeTrack(
            title: "Delegation Track",
            artist: "Delegation Artist",
            album: "Delegation Album",
            artwork: makePNGData(color: .brown)
        )
        try context.save()

        let direct = await service.artwork(for: track.id)
        service.clearCache()
        let viaAlias = await service.loadArtworkData(forTrackId: track.id)

        XCTAssertEqual(viaAlias, direct)
    }

    func testEmbeddedArtImportedLaterWinsOverDownloadedAlbumCoverEverywhere() async throws {
        let embedded = makePNGData(color: .systemGreen)
        let track = try makeTrack(title: "Embedded song", artist: "Artist", album: "Album", artwork: embedded)
        let album = Album(title: track.album, albumArtist: track.artist)
        album.artwork = makePNGData(color: .systemRed)
        album.artworkUrl = URL(string: "https://r2.theaudiodb.com/cover.jpg")
        track.albumRelation = album
        let other = Track(url: track.url, title: "Song without art", artist: track.artist, album: track.album, audioFormat: "WAV")
        other.albumArtist = track.artist
        other.albumRelation = album
        context.insert(album)
        context.insert(other)
        try context.save()
        let byID = await service.albumArtwork(for: album.id)
        let byName = await service.albumArtwork(title: album.title, artist: album.albumArtist)
        let sibling = await service.artwork(for: other.id)
        XCTAssertEqual(byID, embedded)
        XCTAssertEqual(byName, embedded)
        XCTAssertEqual(sibling, embedded)
    }

    func testManuallyAssignedAlbumArtworkIsPreserved() async throws {
        let track = try makeTrack(title: "Song", artist: "Artist", album: "Album", artwork: makePNGData(color: .systemGreen))
        let album = Album(title: track.album, albumArtist: track.artist)
        let manual = makePNGData(color: .systemPurple)
        album.artwork = manual
        track.albumRelation = album
        context.insert(album)
        try context.save()
        let byID = await service.albumArtwork(for: album.id)
        let byName = await service.albumArtwork(title: album.title, artist: album.albumArtist)
        XCTAssertEqual(byID, manual)
        XCTAssertEqual(byName, manual)
    }

    func testArtistArtworkFallsBackToAnAlbumThenATrack() async throws {
        let albumArt = makePNGData(color: .systemOrange)
        let trackArt = makePNGData(color: .systemTeal)
        let albumArtist = Artist(name: "Album Artist")
        let album = Album(title: "Covered", albumArtist: albumArtist.name)
        album.artwork = albumArt
        album.artistRelation = albumArtist
        let trackArtist = Artist(name: "Track Artist")
        let track = try makeTrack(title: "Song", artist: trackArtist.name, album: "Loose", artwork: trackArt)
        track.artistRelation = trackArtist
        let bareArtist = Artist(name: "Bare Artist")
        [albumArtist, trackArtist, bareArtist].forEach(context.insert)
        context.insert(album)
        try context.save()

        let viaAlbum = await service.artistArtwork(for: albumArtist.id)
        let viaTrack = await service.artistArtwork(for: trackArtist.id)
        let none = await service.artistArtwork(for: bareArtist.id)

        XCTAssertEqual(viaAlbum, albumArt)
        XCTAssertEqual(viaTrack, trackArt)
        XCTAssertNil(none)
    }

    private func makeTrack(
        title: String,
        artist: String,
        album: String,
        artwork: Data
    ) throws -> Track {
        let fileURL = tempDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("wav")
        try makeValidPCMTestWAVData(frameCount: 44_100).write(to: fileURL)

        let track = Track(
            url: fileURL,
            title: title,
            artist: artist,
            album: album,
            audioFormat: "WAV",
            duration: 180,
            isLossless: true
        )
        track.albumArtist = artist
        track.artwork = artwork
        context.insert(track)
        return track
    }

    private func makePNGData(color: UIColor) -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300))
        let image = renderer.image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
        }
        return image.pngData() ?? Data()
    }
}
