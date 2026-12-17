@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class SwiftDataLibraryRepositoryTests: XCTestCase {
    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    func testTrackProjectionPreservesIdentityAndPlaybackMetadata() {
        let id = UUID()
        let track = Track(
            id: id,
            url: URL(fileURLWithPath: "/tmp/projection.flac"),
            title: "Projection",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 180,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 2,
            isLossless: true,
        )
        track.replayGainTrack = -4
        track.replayGainAlbum = -2
        track.isFavorite = true

        let entity = TrackEntity(track: track)
        let representation = entity.asTrackRepresentation()

        XCTAssertEqual(entity.id, id)
        XCTAssertEqual(representation.id, id)
        XCTAssertEqual(representation.replayGainTrack, -4)
        XCTAssertEqual(representation.replayGainAlbum, -2)
        XCTAssertTrue(representation.isFavorite)
    }

    func testArtistDetailListsTracksAndAlbumsLinkedUnderAVariantSpelling() async throws {
        let container = try ModelContainer(
            for: Schema(versionedSchema: SchemaV5.self),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let actor = TrackDataActor(modelContainer: container)
        for (index, variant) in [("Beyoncé", "Lemonade"), ("Beyonce", "LEMONADE")].enumerated() {
            let url = URL(fileURLWithPath: "/tmp/artist-detail-\(index).flac")
            _ = try await actor.createTrack(from: TrackMetadata(
                url: url, title: "Song \(index)", artist: variant.0, album: variant.1,
                audioFormat: "FLAC", duration: 60, sampleRate: 44_100, bitDepth: 16, channels: 2, isLossless: true
            ))
        }
        let repository = SwiftDataLibraryRepository(container: container)
        let artistID = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<Artist>()).first?.id)

        let entity = try await repository.artist(id: artistID)
        let tracks = try await repository.tracks(by: "Beyoncé")
        let albums = try await repository.albums(by: "Beyoncé")

        XCTAssertEqual(entity?.trackCount, 2)
        XCTAssertEqual(tracks.map(\.title), ["Song 0", "Song 1"], "the counted tracks are the listed tracks")
        XCTAssertEqual(albums.map(\.title), ["Lemonade"])
        XCTAssertEqual(albums.first?.trackCount, 2)
    }

    func testSearchMatchesEveryWordAcrossFields() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let halo = Track(url: URL(fileURLWithPath: "/tmp/search-halo.flac"), title: "Halo", artist: "Beyoncé", album: "I Am", audioFormat: "FLAC")
        let ladies = Track(
            url: URL(fileURLWithPath: "/tmp/search-ladies.flac"), title: "Single Ladies", artist: "Beyoncé", album: "I Am", audioFormat: "FLAC"
        )
        let otherHalo = Track(url: URL(fileURLWithPath: "/tmp/search-other.flac"), title: "Halo", artist: "Someone Else", album: "Covers", audioFormat: "FLAC")
        [halo, ladies, otherHalo].forEach(context.insert)
        let album = Album(title: "I Am", albumArtist: "Beyoncé")
        context.insert(album)
        try context.save()
        let repository = SwiftDataLibraryRepository(container: container)

        let artistAndTitle = try await repository.tracks(page: 0, pageSize: 10, searchQuery: "beyonce halo")
        let oneWord = try await repository.tracks(page: 0, pageSize: 10, searchQuery: "Halo")
        let phrase = try await repository.tracks(page: 0, pageSize: 10, searchQuery: "  Single Ladies ")
        let noMatch = try await repository.tracks(page: 0, pageSize: 10, searchQuery: "beyonce covers")
        let albums = try await repository.albums(page: 0, pageSize: 10, searchQuery: "beyonce am")

        XCTAssertEqual(artistAndTitle.items.map(\.id), [halo.id])
        XCTAssertEqual(Set(oneWord.items.map(\.id)), [halo.id, otherHalo.id])
        XCTAssertEqual(phrase.items.map(\.id), [ladies.id])
        XCTAssertTrue(noMatch.items.isEmpty, "each word must match the same track")
        XCTAssertEqual(albums.items.map(\.id), [album.id])
    }

    func testArtistAndPlaylistSearchMatchEveryWord() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let floyd = Artist(name: "Pink Floyd")
        let pink = Artist(name: "Pink")
        let trip = Playlist(name: "Road Trip", playlistDescription: "Summer driving")
        let roadWork = Playlist(name: "Road Work")
        [floyd, pink].forEach(context.insert)
        [trip, roadWork].forEach(context.insert)
        try context.save()
        let repository = SwiftDataLibraryRepository(container: container)

        let reordered = try await repository.artists(page: 0, pageSize: 10, searchQuery: "floyd pink")
        let oneWord = try await repository.artists(page: 0, pageSize: 10, searchQuery: "Pink")
        let acrossFields = try await repository.playlists(page: 0, pageSize: 10, searchQuery: "road summer")
        let phrase = try await repository.playlists(page: 0, pageSize: 10, searchQuery: "Road Trip")

        XCTAssertEqual(reordered.items.map(\.id), [floyd.id])
        XCTAssertEqual(Set(oneWord.items.map(\.id)), [floyd.id, pink.id])
        XCTAssertEqual(acrossFields.items.map(\.id), [trip.id], "name and description words both match")
        XCTAssertEqual(phrase.items.map(\.id), [trip.id])
    }

    func testAlbumTracksWithoutNumbersFollowTheirFileNames() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let album = Album(title: "Unnumbered", albumArtist: "Artist")
        context.insert(album)
        for name in ["03 Gamma", "01 Alpha", "02 Beta"] {
            let track = Track(url: URL(fileURLWithPath: "/tmp/unnumbered/\(name).flac"), title: name, audioFormat: "FLAC")
            track.albumRelation = album
            context.insert(track)
        }
        try context.save()

        let tracks = try await SwiftDataLibraryRepository(container: container).tracks(inAlbum: album.id)

        XCTAssertEqual(tracks.map(\.title), ["01 Alpha", "02 Beta", "03 Gamma"])
    }

    func testLibraryStatisticsSumProjectedColumns() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let hiRes = Track(
            url: URL(fileURLWithPath: "/tmp/stats-hires.flac"), title: "Hi-Res", audioFormat: "FLAC",
            duration: 100, sampleRate: 96_000, bitDepth: 24, isLossless: true
        )
        hiRes.fileSize = 1_000
        let lossless = Track(
            url: URL(fileURLWithPath: "/tmp/stats-cd.flac"), title: "CD", audioFormat: "FLAC",
            duration: 50, sampleRate: 44_100, bitDepth: 16, isLossless: true
        )
        lossless.fileSize = 500
        let lossy = Track(url: URL(fileURLWithPath: "/tmp/stats-lossy.mp3"), title: "Lossy", audioFormat: "MP3", duration: 25)
        lossy.fileSize = 250
        [hiRes, lossless, lossy].forEach(context.insert)
        try context.save()

        let statistics = try await SwiftDataLibraryRepository(container: container).libraryStatistics()

        XCTAssertEqual(statistics.trackCount, 3)
        XCTAssertEqual(statistics.totalDuration, 175, accuracy: 0.001)
        XCTAssertEqual(statistics.totalFileSize, 1_750)
        XCTAssertEqual(statistics.losslessTrackCount, 2)
        XCTAssertEqual(statistics.hiResTrackCount, 1)
    }

    func testFavoriteTracksListOnlyHeartedTracksAsEntities() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let older = Track(url: URL(fileURLWithPath: "/tmp/fav-older.flac"), title: "Older", audioFormat: "FLAC")
        older.isFavorite = true
        older.dateAdded = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = Track(url: URL(fileURLWithPath: "/tmp/fav-newer.flac"), title: "Newer", audioFormat: "FLAC")
        newer.isFavorite = true
        newer.dateAdded = Date(timeIntervalSince1970: 1_700_000_100)
        let plain = Track(url: URL(fileURLWithPath: "/tmp/plain.flac"), title: "Plain", audioFormat: "FLAC")
        [older, newer, plain].forEach(context.insert)
        try context.save()
        let repository = SwiftDataLibraryRepository(container: container)

        let firstPage = try await repository.favoriteTracks(page: 0, pageSize: 1)
        let secondPage = try await repository.favoriteTracks(page: 1, pageSize: 1)
        let count = try await repository.favoriteTrackCount()

        XCTAssertEqual(firstPage.items.map(\.id), [newer.id])
        XCTAssertTrue(firstPage.hasMore)
        XCTAssertEqual(secondPage.items.map(\.id), [older.id])
        XCTAssertFalse(secondPage.hasMore)
        XCTAssertTrue(firstPage.items.allSatisfy(\.isFavorite))
        XCTAssertEqual(count, 2)
    }

    func testTenThousandTrackStoreReturnsPrefetchedAlbumAndArtistCounts() async throws {
        let storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: storeDirectory)
        }

        let schema = Schema(SchemaV3.models)
        let configuration = ModelConfiguration(
            "RepositoryFixture",
            schema: schema,
            url: storeDirectory.appendingPathComponent("Library.store"),
            allowsSave: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext

        let artists = (0 ..< 50).map { index in
            Artist(name: String(format: "Artist-%03d", index))
        }
        let albums = (0 ..< 100).map { index in
            let album = Album(
                title: String(format: "Album-%03d", index),
                albumArtist: artists[index % artists.count].name
            )
            album.artistRelation = artists[index % artists.count]
            return album
        }

        artists.forEach(context.insert)
        albums.forEach(context.insert)

        for index in 0 ..< 10000 {
            let track = Track(
                url: URL(fileURLWithPath: "/tmp/repository-track-\(index).flac"),
                title: String(format: "Track-%05d", index),
                artist: artists[index % artists.count].name,
                album: albums[index % albums.count].title,
                audioFormat: "FLAC",
                duration: 180
            )
            track.artistRelation = artists[index % artists.count]
            track.albumRelation = albums[index % albums.count]
            context.insert(track)
        }
        try context.save()

        let repository = SwiftDataLibraryRepository(container: container)
        let albumPage = try await repository.albums(page: 0, pageSize: 25, searchQuery: nil)
        let artistPage = try await repository.artists(page: 0, pageSize: 25, searchQuery: nil)

        XCTAssertEqual(albumPage.items.count, 25)
        XCTAssertTrue(albumPage.hasMore)
        XCTAssertNil(albumPage.totalCount)
        XCTAssertTrue(albumPage.items.allSatisfy { $0.trackCount == 100 })

        XCTAssertEqual(artistPage.items.count, 25)
        XCTAssertTrue(artistPage.hasMore)
        XCTAssertNil(artistPage.totalCount)
        XCTAssertTrue(artistPage.items.allSatisfy { $0.trackCount == 200 })
        XCTAssertTrue(artistPage.items.allSatisfy { $0.albumCount == 2 })
    }

    func testTrackSortOptionsUseRequestedDatabaseOrdering() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let now = Date()

        let first = Track(
            url: URL(fileURLWithPath: "/tmp/first.flac"),
            title: "Zulu",
            artist: "Bravo",
            album: "Album",
            audioFormat: "FLAC"
        )
        first.dateAdded = now.addingTimeInterval(-30)
        first.lastPlayed = now.addingTimeInterval(-10)
        first.playCount = 2

        let second = Track(
            url: URL(fileURLWithPath: "/tmp/second.flac"),
            title: "Alpha",
            artist: "Charlie",
            album: "Album",
            audioFormat: "FLAC"
        )
        second.dateAdded = now.addingTimeInterval(-20)
        second.lastPlayed = now.addingTimeInterval(-30)
        second.playCount = 8

        let third = Track(
            url: URL(fileURLWithPath: "/tmp/third.flac"),
            title: "Bravo",
            artist: "Alpha",
            album: "Album",
            audioFormat: "FLAC"
        )
        third.dateAdded = now.addingTimeInterval(-10)
        third.lastPlayed = now.addingTimeInterval(-20)
        third.playCount = 4

        [first, second, third].forEach(context.insert)
        try context.save()

        let repository = SwiftDataLibraryRepository(container: container)
        let titlePage = try await repository.tracks(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .titleAscending
        )
        let artistPage = try await repository.tracks(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .artistAscending
        )
        let addedPage = try await repository.tracks(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .recentlyAdded
        )
        let playedPage = try await repository.tracks(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .recentlyPlayed
        )
        let countPage = try await repository.tracks(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .mostPlayed
        )

        XCTAssertEqual(titlePage.items.map(\.title), ["Alpha", "Bravo", "Zulu"])
        XCTAssertEqual(artistPage.items.map(\.artist), ["Alpha", "Bravo", "Charlie"])
        XCTAssertEqual(addedPage.items.map(\.title), ["Bravo", "Alpha", "Zulu"])
        XCTAssertEqual(playedPage.items.map(\.title), ["Zulu", "Bravo", "Alpha"])
        XCTAssertEqual(countPage.items.map(\.title), ["Alpha", "Bravo", "Zulu"])
    }

    func testAlbumAndArtistSortOptionsUseRequestedDatabaseOrdering() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext

        let oldest = Album(title: "Zulu", albumArtist: "Alpha Artist")
        oldest.dateAdded = Date(timeIntervalSince1970: 10)
        let newest = Album(title: "Alpha", albumArtist: "Charlie Artist")
        newest.dateAdded = Date(timeIntervalSince1970: 30)
        let middle = Album(title: "Mike", albumArtist: "Bravo Artist")
        middle.dateAdded = Date(timeIntervalSince1970: 20)

        let zulu = Artist(name: "Zulu")
        let alpha = Artist(name: "Alpha")
        let mike = Artist(name: "Mike")

        [oldest, newest, middle].forEach(context.insert)
        [zulu, alpha, mike].forEach(context.insert)
        try context.save()

        let repository = SwiftDataLibraryRepository(container: container)
        let titlePage = try await repository.albums(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .titleAscending
        )
        let artistPage = try await repository.albums(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .artistAscending
        )
        let recentlyAddedPage = try await repository.albums(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .recentlyAdded
        )
        let artistsPage = try await repository.artists(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .titleAscending
        )

        XCTAssertEqual(titlePage.items.map(\.title), ["Alpha", "Mike", "Zulu"])
        XCTAssertEqual(artistPage.items.map(\.albumArtist), [
            "Alpha Artist",
            "Bravo Artist",
            "Charlie Artist",
        ])
        XCTAssertEqual(recentlyAddedPage.items.map(\.title), ["Alpha", "Mike", "Zulu"])
        XCTAssertEqual(artistsPage.items.map(\.name), ["Alpha", "Mike", "Zulu"])
    }

    func testAlbumAndArtistProjectionIncludesPlayCountsAndRepresentativeAlbum() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let artist = Artist(name: "Artist")
        let album = Album(title: "Representative", albumArtist: "Artist")
        album.artistRelation = artist

        let first = Track(
            url: URL(fileURLWithPath: "/tmp/representative-first.flac"),
            title: "First",
            artist: "Artist",
            album: album.title,
            audioFormat: "FLAC"
        )
        first.playCount = 3
        first.albumRelation = album
        first.artistRelation = artist

        let second = Track(
            url: URL(fileURLWithPath: "/tmp/representative-second.flac"),
            title: "Second",
            artist: "Artist",
            album: album.title,
            audioFormat: "FLAC"
        )
        second.playCount = 5
        second.albumRelation = album
        second.artistRelation = artist

        context.insert(artist)
        context.insert(album)
        context.insert(first)
        context.insert(second)
        try context.save()

        let repository = SwiftDataLibraryRepository(container: container)
        let albumPage = try await repository.albums(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .titleAscending
        )
        let artistPage = try await repository.artists(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .titleAscending
        )

        let projectedAlbum = try XCTUnwrap(albumPage.items.first)
        XCTAssertEqual(projectedAlbum.trackCount, 2)
        XCTAssertEqual(projectedAlbum.playCount, 8)

        let projectedArtist = try XCTUnwrap(artistPage.items.first)
        XCTAssertEqual(projectedArtist.trackCount, 2)
        XCTAssertEqual(projectedArtist.albumCount, 1)
        XCTAssertEqual(projectedArtist.playCount, 8)
        XCTAssertEqual(projectedArtist.representativeAlbumTitle, "Representative")
        XCTAssertEqual(projectedArtist.representativeAlbumArtist, "Artist")
    }

    func testPlaylistSortOptionsUseTitleAndDateCreated() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let now = Date()
        let newest = Playlist(name: "Newest")
        newest.dateCreated = now
        let oldest = Playlist(name: "Oldest")
        oldest.dateCreated = now.addingTimeInterval(-100)
        let middle = Playlist(name: "Middle")
        middle.dateCreated = now.addingTimeInterval(-50)
        [newest, oldest, middle].forEach(context.insert)
        try context.save()

        let repository = SwiftDataLibraryRepository(container: container)
        let titlePage = try await repository.playlists(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .titleAscending
        )
        let datePage = try await repository.playlists(
            page: 0,
            pageSize: 10,
            searchQuery: nil,
            sort: .recentlyAdded
        )

        XCTAssertEqual(titlePage.items.map(\.name), ["Middle", "Newest", "Oldest"])
        XCTAssertEqual(datePage.items.map(\.name), ["Newest", "Middle", "Oldest"])
    }

    func testTracksInAlbumAreSortedByDiscThenTrackAndEmptyAlbumsReturnNoTracks() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let album = Album(title: "Ordered", albumArtist: "Artist")
        let emptyAlbum = Album(title: "Empty", albumArtist: "Artist")
        let tracks = [
            ("Disc 2 Track 1", 2, 1),
            ("Disc 1 Track 2", 1, 2),
            ("Disc 1 Track 1", 1, 1),
        ].map { title, disc, number in
            let track = Track(
                url: URL(fileURLWithPath: "/tmp/\(title).flac"),
                title: title,
                artist: "Artist",
                album: album.title,
                audioFormat: "FLAC"
            )
            track.discNumber = disc
            track.trackNumber = number
            track.albumRelation = album
            return track
        }
        [album, emptyAlbum].forEach(context.insert)
        tracks.forEach(context.insert)
        try context.save()

        let repository = SwiftDataLibraryRepository(container: container)
        let ordered = try await repository.tracks(inAlbum: album.id)
        let empty = try await repository.tracks(inAlbum: emptyAlbum.id)

        XCTAssertEqual(ordered.map(\.title), ["Disc 1 Track 1", "Disc 1 Track 2", "Disc 2 Track 1"])
        XCTAssertTrue(empty.isEmpty)
    }

    func testTrackByIDReadsTheFavoriteSavedByTheDataActor() async throws {
        let container = try makeInMemoryContainer()
        let track = Track(
            url: URL(fileURLWithPath: "/tmp/favorite-read.flac"),
            title: "Favorite",
            artist: "Artist",
            audioFormat: "FLAC",
            sampleRate: 96_000,
            bitDepth: 24,
            isLossless: true
        )
        track.genre = "Jazz"
        track.year = 2021
        track.bitrate = 2_304
        track.fileSize = 42_000_000
        container.mainContext.insert(track)
        try container.mainContext.save()

        let repository = SwiftDataLibraryRepository(container: container)
        let before = try await repository.track(id: track.id)
        XCTAssertEqual(before?.isFavorite, false)

        // The heart writes through the data actor's own context.
        let persisted = try await TrackDataActor(modelContainer: container).toggleFavorite(trackUUID: track.id)
        let refreshed = try await repository.track(id: track.id)
        let after = try XCTUnwrap(refreshed)

        XCTAssertTrue(persisted)
        XCTAssertTrue(after.isFavorite)
        XCTAssertEqual(after.genre, "Jazz")
        XCTAssertEqual(after.year, 2021)
        XCTAssertEqual(after.bitrate, 2_304)
        XCTAssertEqual(after.fileSize, 42_000_000)
        XCTAssertEqual(after.sampleRate, 96_000)
        XCTAssertEqual(after.bitDepth, 24)
        let missing = try await repository.track(id: UUID())
        XCTAssertNil(missing)
    }

    func testLyricsAreReadByTrackID() async throws {
        let container = try makeInMemoryContainer()
        let withLyrics = Track(
            url: URL(fileURLWithPath: "/tmp/lyrics.flac"),
            title: "Sung",
            artist: "Artist",
            audioFormat: "FLAC"
        )
        withLyrics.lyrics = "First line\nSecond line"
        let instrumental = Track(
            url: URL(fileURLWithPath: "/tmp/instrumental.flac"),
            title: "Instrumental",
            artist: "Artist",
            audioFormat: "FLAC"
        )
        [withLyrics, instrumental].forEach(container.mainContext.insert)
        try container.mainContext.save()

        let repository = SwiftDataLibraryRepository(container: container)
        let lyrics = try await repository.lyrics(forTrack: withLyrics.id)
        let none = try await repository.lyrics(forTrack: instrumental.id)
        let unknown = try await repository.lyrics(forTrack: UUID())

        XCTAssertEqual(lyrics, "First line\nSecond line")
        XCTAssertNil(none)
        XCTAssertNil(unknown)
    }

    func testGenrePagesMatchTheGenreExactlyAndReportTheTotal() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        for index in 0 ..< 5 {
            let track = Track(
                url: URL(fileURLWithPath: "/tmp/genre-\(index).flac"),
                title: "Jazz \(4 - index)",
                artist: "Artist",
                audioFormat: "FLAC"
            )
            track.genre = "Jazz"
            context.insert(track)
        }
        let other = Track(
            url: URL(fileURLWithPath: "/tmp/genre-other.flac"),
            title: "Acid Jazz",
            artist: "Artist",
            audioFormat: "FLAC"
        )
        other.genre = "Acid Jazz"
        context.insert(other)
        try context.save()

        let repository = SwiftDataLibraryRepository(container: container)
        let first = try await repository.tracks(inGenre: "Jazz", page: 0, pageSize: 2, sort: .titleAscending)
        let second = try await repository.tracks(inGenre: "Jazz", page: 1, pageSize: 2, sort: .titleAscending)
        let last = try await repository.tracks(inGenre: "Jazz", page: 2, pageSize: 2, sort: .titleAscending)

        XCTAssertEqual(first.items.map(\.title), ["Jazz 0", "Jazz 1"])
        XCTAssertEqual(first.totalCount, 5)
        XCTAssertTrue(first.hasMore)
        XCTAssertEqual(second.items.map(\.title), ["Jazz 2", "Jazz 3"])
        XCTAssertEqual(last.items.map(\.title), ["Jazz 4"])
        XCTAssertFalse(last.hasMore)
    }

    /// Three albums by two artists: album k holds tracks k and k + 3, each played
    /// as many times as its index, and artist j makes the albums k with k % 2 == j.
    private func makeTotalsLibrary() throws -> SwiftDataLibraryRepository {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let artists = (0 ..< 2).map { Artist(name: "Echo Artist \($0)") }
        let albums = (0 ..< 3).map { Album(title: "Echo Album \($0)", albumArtist: artists[$0 % 2].name) }
        artists.forEach(context.insert)
        for (index, album) in albums.enumerated() {
            album.artistRelation = artists[index % 2]
            context.insert(album)
        }
        for index in 0 ..< 6 {
            let album = albums[index % 3]
            let track = Track(
                url: URL(fileURLWithPath: "/tmp/totals-\(index).flac"), title: "Echo Track \(index)",
                artist: album.albumArtist, album: album.title, audioFormat: "FLAC", duration: 60
            )
            track.playCount = index
            track.albumRelation = album
            track.artistRelation = album.artistRelation
            context.insert(track)
        }
        try context.save()
        return SwiftDataLibraryRepository(container: container)
    }

    /// Search and a filtered Library list page through the same albums and
    /// artists. Only the Library pages carry track, play and duration totals;
    /// both keep album counts.
    func testSearchPagesLeaveOutTotalsThatFilteredLibraryPagesKeep() async throws {
        let repository = try makeTotalsLibrary()
        let configuration = LibraryPaginationConfiguration(pageSize: 1, prefetchThreshold: 1)
        let library = LibraryViewModel(repository: repository, configuration: configuration)
        let search = LibraryViewModel(repository: repository, configuration: configuration)
        await library.refreshInBackground(section: .albums, query: "Echo", libraryRevision: 0)
        await library.refreshInBackground(section: .artists, query: "Echo", libraryRevision: 0)
        await search.search("Echo")
        for _ in 0 ..< 2 {
            for model in [library, search] {
                await model.loadNextPageIfNeeded(section: .albums, currentItemIndex: .max, query: "Echo")
                await model.loadNextPageIfNeeded(section: .artists, currentItemIndex: .max, query: "Echo")
            }
        }

        XCTAssertTrue(library.sectionErrors.isEmpty)
        XCTAssertTrue(search.sectionErrors.isEmpty)
        XCTAssertEqual(library.albums.map(\.title), ["Echo Album 0", "Echo Album 1", "Echo Album 2"])
        XCTAssertEqual(library.artists.map(\.name), ["Echo Artist 0", "Echo Artist 1"])
        XCTAssertEqual(search.albums.map(\.id), library.albums.map(\.id))
        XCTAssertEqual(search.artists.map(\.id), library.artists.map(\.id))
        XCTAssertEqual(library.albums.map(\.trackCount), [2, 2, 2])
        XCTAssertEqual(library.albums.map(\.playCount), [3, 5, 7])
        XCTAssertEqual(library.albums.map(\.totalDuration), [120, 120, 120])
        XCTAssertEqual(library.artists.map(\.trackCount), [4, 2])
        XCTAssertEqual(library.artists.map(\.playCount), [10, 5])
        XCTAssertEqual(library.artists.map(\.albumCount), [2, 1])
        XCTAssertEqual(search.albums.map(\.trackCount), [0, 0, 0])
        XCTAssertEqual(search.albums.map(\.playCount), [0, 0, 0])
        XCTAssertEqual(search.albums.map(\.totalDuration), [nil, nil, nil])
        XCTAssertEqual(search.artists.map(\.trackCount), [0, 0])
        XCTAssertEqual(search.artists.map(\.playCount), [0, 0])
        XCTAssertEqual(search.artists.map(\.albumCount), [2, 1])
    }

    /// A retried first or next page asks for what its list asked for: Search
    /// leaves the totals out, the Library keeps them.
    func testRetriedPagesKeepWhetherTheirListLoadsTotals() async throws {
        let base = try makeTotalsLibrary()
        for searches in [true, false] {
            let repository = TotalsRecordingRepository(base: base)
            let model = LibraryViewModel(repository: repository, configuration: .init(pageSize: 1, prefetchThreshold: 1))
            await repository.failNextAlbumPage()
            if searches {
                await model.search("Echo")
            } else {
                await model.refreshInBackground(section: .albums, query: "Echo", libraryRevision: 0)
            }
            XCTAssertNotNil(model.error(for: .albums))
            await model.retry(section: .albums)
            await repository.failNextAlbumPage()
            await model.loadNextPageIfNeeded(section: .albums, currentItemIndex: .max, query: "Echo")
            XCTAssertNotNil(model.error(for: .albums))
            await model.retry(section: .albums)

            XCTAssertNil(model.error(for: .albums))
            XCTAssertEqual(model.albums.map(\.title), ["Echo Album 0", "Echo Album 1"])
            XCTAssertEqual(model.albums.map(\.trackCount), searches ? [0, 0] : [2, 2])
            let requests = await repository.albumRequestsIncludingTotals
            XCTAssertEqual(requests, Array(repeating: !searches, count: 4), searches ? "Search" : "Library")
        }
    }
}

/// Forwards to a real repository, records whether each album page asked for
/// totals, and fails the next album page when told to.
private actor TotalsRecordingRepository: LibraryRepository {
    struct Failure: Error {}

    private let base: SwiftDataLibraryRepository
    private var failsNextAlbumPage = false
    private(set) var albumRequestsIncludingTotals: [Bool] = []

    init(base: SwiftDataLibraryRepository) {
        self.base = base
    }

    func failNextAlbumPage() {
        failsNextAlbumPage = true
    }

    func albums(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption, includingTotals: Bool) async throws -> Page<AlbumEntity> {
        albumRequestsIncludingTotals.append(includingTotals)
        if failsNextAlbumPage {
            failsNextAlbumPage = false
            throw Failure()
        }
        return try await base.albums(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort, includingTotals: includingTotals)
    }

    func albums(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<AlbumEntity> {
        try await albums(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort, includingTotals: true)
    }

    func artists(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption, includingTotals: Bool) async throws -> Page<ArtistEntity> {
        try await base.artists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort, includingTotals: includingTotals)
    }

    func artists(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<ArtistEntity> {
        try await base.artists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func tracks(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<TrackEntity> {
        try await base.tracks(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func playlists(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<PlaylistEntity> {
        try await base.playlists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func tracks(inAlbum albumId: UUID) async throws -> [TrackEntity] { try await base.tracks(inAlbum: albumId) }
    func album(id: UUID) async throws -> AlbumEntity? { try await base.album(id: id) }
    func artist(id: UUID) async throws -> ArtistEntity? { try await base.artist(id: id) }
    func albums(by artist: String) async throws -> [AlbumEntity] { try await base.albums(by: artist) }
    func tracks(by artist: String) async throws -> [TrackEntity] { try await base.tracks(by: artist) }
    func recentAdditions(limit: Int) async throws -> [TrackEntity] { try await base.recentAdditions(limit: limit) }
    func libraryStatistics() async throws -> LibraryStatisticsEntity { try await base.libraryStatistics() }
    func uniqueGenres() async throws -> [String] { try await base.uniqueGenres() }
    func track(id: UUID) async throws -> TrackEntity? { try await base.track(id: id) }
    func lyrics(forTrack id: UUID) async throws -> String? { try await base.lyrics(forTrack: id) }
    func tracks(inGenre genre: String, page: Int, pageSize: Int, sort: LibrarySortOption) async throws -> Page<TrackEntity> {
        try await base.tracks(inGenre: genre, page: page, pageSize: pageSize, sort: sort)
    }
    func allTracks(searchQuery: String?, sort: LibrarySortOption) async throws -> [TrackEntity] {
        try await base.allTracks(searchQuery: searchQuery, sort: sort)
    }
}
