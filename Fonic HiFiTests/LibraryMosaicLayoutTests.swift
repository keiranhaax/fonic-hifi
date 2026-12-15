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

    func testUnplayedItemsStaySmallWhenFewItemsHavePlays() {
        // 2 of 20 played: the old all-item percentiles were 0, so every tile became featured.
        let items = (0 ..< 20).map { Item(id: $0, playCount: $0 == 4 ? 3 : ($0 == 11 ? 10 : 0)) }
        let tiers = LibraryMosaicLayout.percentileTiers(items: items, playCount: \.playCount)

        XCTAssertEqual(tiers.enumerated().filter { $0.element != .small }.map(\.offset), [11])
        XCTAssertEqual(tiers[11], .large)
        XCTAssertTrue(zip(items, tiers).filter { $0.0.playCount == 0 }.allSatisfy { $0.1 == .small })
    }

    func testOnePlayedItemInManyIsTheOnlyFeaturedTile() {
        // Under 5 percent played used to make every tile large.
        let items = (0 ..< 40).map { Item(id: $0, playCount: $0 == 7 ? 2 : 0) }
        let tiers = LibraryMosaicLayout.percentileTiers(items: items, playCount: \.playCount)

        XCTAssertEqual(tiers.enumerated().filter { $0.element != .small }.map(\.offset), [7])
    }

    func testTiedCountsCannotFeatureMoreThanTheirShare() {
        // Half the library played once: a quarter of the tiles is the most a tier may take.
        let items = (0 ..< 60).map { Item(id: $0, playCount: $0 < 30 ? 1 : 0) }
        let tiers = LibraryMosaicLayout.percentileTiers(items: items, playCount: \.playCount)

        XCTAssertEqual(tiers, Array(repeating: .small, count: items.count))
    }

    func testItemsPlayedEquallyOftenStayOneSize() {
        let items = (0 ..< 12).map { Item(id: $0, playCount: 1) }
        let tiers = LibraryMosaicLayout.percentileTiers(items: items, playCount: \.playCount)

        XCTAssertEqual(tiers, Array(repeating: .small, count: items.count))
    }

    func testPlacedTiersSurviveAppendedPagesWithHigherCounts() {
        let firstPage = (0 ..< 8).map { Item(id: $0, playCount: $0 + 1) }
        let firstTiers = LibraryMosaicLayout.percentileTiers(items: firstPage, playCount: \.playCount)
        let placed = Dictionary(uniqueKeysWithValues: zip(firstPage.map(\.id), firstTiers))
        let secondPage = (8 ..< 16).map { Item(id: $0, playCount: 100 + $0) }

        let tiers = LibraryMosaicLayout.stableTiers(items: firstPage + secondPage, placed: placed, playCount: \.playCount)

        XCTAssertEqual(Array(tiers.prefix(8)), firstTiers, "Tiles already placed keep their size as pages load")
        XCTAssertEqual(tiers.last, .large)
    }

    @MainActor
    func testLayoutCacheKeepsTiersAndReusesBandsUntilItemsOrColumnsChange() {
        let cache = MosaicLayoutCache<Item>()
        var rankings = 0
        let count: (Item) -> Int = { item in
            rankings += 1
            return item.playCount
        }
        let firstPage = (0 ..< 8).map { Item(id: $0, playCount: $0 + 1) }
        let first = cache.bands(for: firstPage, columns: 4, playCount: count)
        let firstTiers = first.flatMap(\.tiles).map(\.tier)

        rankings = 0
        _ = cache.bands(for: firstPage, columns: 4, playCount: count)
        _ = cache.bands(for: firstPage, columns: 3, playCount: count)
        XCTAssertEqual(rankings, 0, "A pinch or a repeated pass does not re-rank the items")

        let appended = firstPage + (8 ..< 16).map { Item(id: $0, playCount: 500) }
        let grown = cache.bands(for: appended, columns: 4, playCount: count)
        XCTAssertEqual(Array(grown.flatMap(\.tiles).map(\.tier).prefix(8)), firstTiers)
        XCTAssertEqual(grown.flatMap(\.originalIndices), Array(appended.indices))
    }

    @MainActor
    func testLayoutCacheKeepsSmallCollectionsUniform() {
        let cache = MosaicLayoutCache<Item>()
        let few = [Item(id: 0, playCount: 100), Item(id: 1, playCount: 1)]
        let bands = cache.bands(for: few, columns: 4, playCount: \.playCount)

        XCTAssertTrue(bands.allSatisfy { $0.featuredTile == nil }, "Two items never become one huge tile and one small one")
        XCTAssertEqual(bands.flatMap(\.originalIndices), [0, 1])

        let many = (0 ..< LibraryMosaicLayout.minimumItemsForFeaturing).map { Item(id: $0, playCount: $0 == 3 ? 50 : 0) }
        let grown = cache.bands(for: many, columns: 4, playCount: \.playCount)
        XCTAssertEqual(grown.compactMap(\.featuredTile).map(\.item.id), [3], "Past the minimum, play counts feature tiles again")
    }

    func testSingleItemInputIsRetained() {
        let item = Item(id: 42, playCount: 10)
        let bands = LibraryMosaicLayout.bands(items: [item], tier: { _ in .large }, columns: 6)

        XCTAssertEqual(bands.count, 1)
        XCTAssertEqual(bands[0].originalIndices, [0])
        XCTAssertEqual(bands[0].featuredTile?.item.id, item.id)
    }

    func testLargeFeatureBandSpansThreeRowsBeforeSmallTiles() {
        let items = (0..<5).map { Item(id: $0, playCount: 0) }
        let bands = LibraryMosaicLayout.bands(
            items: items,
            tier: { $0.id == 0 ? .large : .small },
            columns: 4
        )

        XCTAssertEqual(bands.map(\.rowSpan), [3, 1])
    }
}
