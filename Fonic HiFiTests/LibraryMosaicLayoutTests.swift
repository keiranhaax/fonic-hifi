import XCTest

@testable import Fonic_HiFi

final class LibraryMosaicLayoutTests: XCTestCase {
    private struct Item: Identifiable, Equatable {
        let id: Int
        let playCount: Int
    }

    func testBandsPreserveOrderAndCarryOriginalIndices() {
        let items = (0..<14).map { Item(id: $0, playCount: $0 == 0 ? 100 : 0) }
        let tiers = Dictionary(uniqueKeysWithValues: items.indices.map { index in
            (index, index == 0 ? MosaicTier.large : MosaicTier.small)
        })

        let bands = LibraryMosaicLayout.bands(
            items: items,
            tier: { tiers[$0.id, default: .small] },
            columns: 4
        )

        XCTAssertEqual(bands.flatMap(\.originalIndices), Array(items.indices))
        XCTAssertEqual(Set(bands.flatMap(\.originalIndices)).count, items.count)
        XCTAssertEqual(bands.flatMap { $0.tiles.map(\.item.id) }, items.map(\.id))
    }

    func testFeaturedSpansAreClampedToLeaveAColumnForSmallTiles() {
        let items = (0..<5).map { Item(id: $0, playCount: $0 == 0 ? 100 : 0) }
        let bands = LibraryMosaicLayout.bands(
            items: items,
            tier: { $0.id == 0 ? .large : .small },
            columns: 2
        )

        XCTAssertEqual(bands.first?.featuredTile?.columnSpan, 1)
        XCTAssertTrue(bands.allSatisfy { band in
            band.tiles.allSatisfy { tile in
                tile.columnSpan <= band.columnCount && tile.rowSpan <= band.rowSpan
            }
        })
    }

    func testAllSmallItemsProduceUniformRows() {
        let items = (0..<7).map { Item(id: $0, playCount: 0) }
        let bands = LibraryMosaicLayout.bands(
            items: items,
            tier: { _ in .small },
            columns: 3
        )

        XCTAssertEqual(bands.map(\.rowSpan), [1, 1, 1])
        XCTAssertTrue(bands.allSatisfy { $0.featuredTile == nil })
        XCTAssertTrue(bands.flatMap(\.tiles).allSatisfy { $0.columnSpan == 1 && $0.rowSpan == 1 })
    }

    func testZeroPlayCountsAlwaysMapToSmallTier() {
        let items = (0..<8).map { Item(id: $0, playCount: 0) }
        let tiers = LibraryMosaicLayout.percentileTiers(items: items, playCount: \.playCount)

        XCTAssertEqual(tiers, Array(repeating: .small, count: items.count))
    }

    func testPercentileTiersPlaceHighestCountsInLargestTier() {
        let items = [
            Item(id: 0, playCount: 0),
            Item(id: 1, playCount: 1),
            Item(id: 2, playCount: 2),
            Item(id: 3, playCount: 5),
            Item(id: 4, playCount: 10),
            Item(id: 5, playCount: 25),
            Item(id: 6, playCount: 50),
            Item(id: 7, playCount: 100),
        ]

        let tiers = LibraryMosaicLayout.percentileTiers(items: items, playCount: \.playCount)

        XCTAssertEqual(tiers.last, .large)
        XCTAssertGreaterThanOrEqual(tiers[tiers.count - 2].rawValue, MosaicTier.medium.rawValue)
        XCTAssertEqual(tiers.count, items.count)
    }

    func testSingleItemInputIsRetained() {
        let item = Item(id: 42, playCount: 10)
        let bands = LibraryMosaicLayout.bands(items: [item], tier: { _ in .large }, columns: 6)

        XCTAssertEqual(bands.count, 1)
        XCTAssertEqual(bands[0].originalIndices, [0])
        XCTAssertEqual(bands[0].featuredTile?.item.id, item.id)
    }

    func testCumulativeOffsetsIncludeVariableBandHeightsAndGutters() {
        let items = (0..<5).map { Item(id: $0, playCount: 0) }
        let bands = LibraryMosaicLayout.bands(
            items: items,
            tier: { $0.id == 0 ? .large : .small },
            columns: 4
        )

        let offsets = LibraryMosaicLayout.cumulativeBandOffsets(
            bands: bands,
            cellLength: 10,
            gutter: 2
        )

        XCTAssertEqual(bands.map(\.rowSpan), [3, 1])
        XCTAssertEqual(offsets.count, 2)
        XCTAssertEqual(offsets[0], 0, accuracy: 0.001)
        XCTAssertEqual(offsets[1], 36, accuracy: 0.001)
    }
}
