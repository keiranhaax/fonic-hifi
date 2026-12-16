@testable import Fonic_HiFi
import XCTest

final class SearchResultsTests: XCTestCase {
    private func results(_ title: String) -> SearchResults {
        SearchResults(tracks: [TrackEntity(track: Track(
            url: URL(fileURLWithPath: "/tmp/\(title).flac"),
            title: title,
            artist: "Artist",
            audioFormat: "FLAC"
        ))])
    }

    /// P-SRH-01: each visible section retains the query that produced its rows.
    @MainActor
    func testResultQueryFollowsTheDisplayedGeneration() async {
        let sections: [LibraryViewModel.Section] = [.tracks, .artists, .albums, .playlists]
        await forAll({ rng in
            (Int.random(in: 0 ... 15, using: &rng), Bool.random(using: &rng), Bool.random(using: &rng))
        }) { input in
            let (mask, empty, loading) = input
            let held = HeldSearchResults(
                queries: Dictionary(uniqueKeysWithValues: sections.map { ($0, "previous") }),
                results: self.results("Previous"), isHeld: true
            )
            var live: [LibraryViewModel.Section: String] = [:]
            for index in sections.indices where mask & (1 << index) != 0 { live[sections[index]] = "query \(index)" }
            let shown = HeldSearchResults.displayed(
                live: empty ? SearchResults() : self.results("Current"), liveQueries: live, held: held, isSearching: loading
            )
            for section in sections {
                let expected = empty && loading ? "previous" : live[section]
                try require(shown.query(for: section) == expected, "incorrect source query for \(section)")
            }
        }
    }

    func testPreviousResultsStayWhileTheNextSearchRuns() {
        let previous = HeldSearchResults(queries: [.tracks: "be"], results: results("Beat"), isHeld: true)

        let shown = HeldSearchResults.displayed(live: SearchResults(), liveQueries: [:], held: previous, isSearching: true)

        XCTAssertEqual(shown, previous, "Typing must not blank the list behind a spinner")
    }

    func testNewResultsReplaceTheHeldOnesWhenTheyCommit() {
        let previous = HeldSearchResults(queries: [.tracks: "be"], results: results("Beat"), isHeld: true)
        let live = results("Beatles")

        let shown = HeldSearchResults.displayed(
            live: live, liveQueries: [.tracks: "bea"], held: previous, isSearching: false
        )

        XCTAssertEqual(shown, HeldSearchResults(queries: [.tracks: "bea"], results: live, isHeld: false))
    }

    func testEachSectionRecordsTheQueryThatLoadedItsRows() {
        // Tracks committed for "bea" while albums still show what "be" found.
        let live = SearchResults(tracks: results("Beatles").tracks, albums: [])
        let shown = HeldSearchResults.displayed(
            live: live, liveQueries: [.tracks: "bea", .albums: "be"], held: nil, isSearching: true
        )

        XCTAssertEqual(shown.query(for: .tracks), "bea")
        XCTAssertEqual(shown.query(for: .albums), "be", "A row must be recorded under the query that loaded it")
        XCTAssertNil(shown.query(for: .playlists))
    }

    func testFinishedSearchWithNoResultsDoesNotShowStaleOnes() {
        let previous = HeldSearchResults(queries: [.tracks: "be"], results: results("Beat"), isHeld: true)

        let shown = HeldSearchResults.displayed(
            live: SearchResults(), liveQueries: [.tracks: "bez"], held: previous, isSearching: false
        )

        XCTAssertTrue(shown.results.isEmpty)
        XCTAssertFalse(shown.isHeld)
    }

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
