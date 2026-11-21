@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class DerivedValueCacheTests: XCTestCase {
    func testValueIsComputedOncePerKey() {
        let cache = DerivedValueCache<String, [Int]>()
        var computations = 0
        let compute: () -> [Int] = {
            computations += 1
            return [3, 1, 2].sorted()
        }

        XCTAssertEqual(cache.value(for: "a", compute: compute), [1, 2, 3])
        XCTAssertEqual(cache.value(for: "a", compute: compute), [1, 2, 3])
        XCTAssertEqual(computations, 1, "Repeated body passes reuse the value")

        _ = cache.value(for: "b", compute: compute)
        _ = cache.value(for: "a", compute: compute)
        XCTAssertEqual(computations, 3, "A changed key recomputes")
    }

    func testTrackListSortNoticesAnEditThatReordersTheSameTracks() {
        let first = Track(url: URL(fileURLWithPath: "/fixture/a.flac"), title: "Alpha", artist: "Zed", album: "A", audioFormat: "FLAC")
        let second = Track(url: URL(fileURLWithPath: "/fixture/b.flac"), title: "Bravo", artist: "Amy", album: "B", audioFormat: "FLAC")
        let tracks = [first, second]

        XCTAssertEqual(TrackListView.sorted(tracks, by: .title).map(\.title), ["Alpha", "Bravo"])
        XCTAssertEqual(TrackListView.sorted(tracks, by: .artist).map(\.title), ["Bravo", "Alpha"])

        let before = tracks.map { TrackListView.sortValue(of: $0, by: .title) }
        first.title = "Zulu"
        XCTAssertNotEqual(tracks.map { TrackListView.sortValue(of: $0, by: .title) }, before)
    }
}
