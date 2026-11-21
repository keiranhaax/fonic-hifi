@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class TrackEntityCollectionPlaybackTests: XCTestCase {
    private func makeEntities(_ titles: [String]) -> [TrackEntity] {
        titles.map { title in
            TrackEntity(track: Track(
                url: URL(fileURLWithPath: "/tmp/\(title).flac"),
                title: title,
                artist: "Artist",
                audioFormat: "FLAC",
                duration: 120
            ))
        }
    }

    func testTappedRowStartsTheWholeListInVisibleOrder() throws {
        let results = makeEntities(["One", "Two", "Three", "Four"])
        let artwork = Data([0x01, 0x02])

        let collection = try XCTUnwrap(TrackEntityCollectionPlayback.playableCollection(
            results,
            startIndex: 2,
            startArtwork: artwork
        ))

        XCTAssertEqual(collection.map(\.id), results.map(\.id), "Every visible row follows, not just the tapped one")
        XCTAssertEqual(collection.map(\.title), ["One", "Two", "Three", "Four"])
        XCTAssertEqual(collection[2].artwork, artwork)
        XCTAssertNil(collection[0].artwork)
    }

    func testUnavailableTappedRowAndOutOfRangeIndexStartNothing() {
        let stored = Track(
            url: URL(fileURLWithPath: "/tmp/missing.flac"),
            title: "Missing",
            artist: "Artist",
            audioFormat: "FLAC"
        )
        stored.unavailableCheckCount = 1
        stored.unavailableSince = Date()
        stored.availabilityLastCheckedAt = Date()
        let results = makeEntities(["Present"]) + [TrackEntity(track: stored)]
        XCTAssertFalse(results[1].isAvailable, "Precondition: the second row's file is missing")

        XCTAssertNil(TrackEntityCollectionPlayback.playableCollection(results, startIndex: 1))
        XCTAssertNil(TrackEntityCollectionPlayback.playableCollection(results, startIndex: 5))
        XCTAssertNotNil(TrackEntityCollectionPlayback.playableCollection(results, startIndex: 0))
    }
}
