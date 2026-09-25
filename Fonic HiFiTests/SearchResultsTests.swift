@testable import Fonic_HiFi
import XCTest

final class SearchResultsTests: XCTestCase {
    func testEmptyResultsReportNoContent() {
        let results = SearchResults()

        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(results.totalCount, 0)
        XCTAssertFalse(results.hasTrackResults)
        XCTAssertFalse(results.hasAlbumResults)
        XCTAssertFalse(results.hasArtistResults)
        XCTAssertFalse(results.hasPlaylistResults)
    }

    func testResultsExposeCountsPerCategory() {
        let track = Track(
            url: URL(fileURLWithPath: "/tmp/track.flac"),
            title: "Song",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 180,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 2,
            isLossless: true
        )
        let album = Album(title: "Album", albumArtist: "Artist")
        let artist = Artist(name: "Artist")
        let playlist = Playlist(name: "Favorites")

        let results = SearchResults(
            tracks: [TrackEntity(track: track)],
            albums: [AlbumEntity(id: album.id, title: album.title, albumArtist: album.albumArtist,
                                 trackCount: 0, artworkSha: nil, year: nil, dateAdded: album.dateAdded)],
            artists: [ArtistEntity(id: artist.id, name: artist.name, sortName: artist.sortName,
                                   albumCount: 0, trackCount: 0)],
            playlists: [PlaylistEntity(playlist: playlist)]
        )

        XCTAssertFalse(results.isEmpty)
        XCTAssertEqual(results.totalCount, 4)
        XCTAssertTrue(results.hasTrackResults)
        XCTAssertTrue(results.hasAlbumResults)
        XCTAssertTrue(results.hasArtistResults)
        XCTAssertTrue(results.hasPlaylistResults)
    }
}
