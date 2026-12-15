import Foundation

/// The visual size tier assigned to a mosaic item.
enum MosaicTier: Int, CaseIterable, Comparable, Sendable {
    case small = 1
    case medium = 2
    case large = 3

    static func < (lhs: MosaicTier, rhs: MosaicTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A tile in a `MosaicBand`.
///
/// `originalIndex` is deliberately carried through the layout model. The
/// library view model paginates by the index in its source array, so the
/// mosaic must never lose that identity while packing tiles into bands.
struct MosaicTile<Item: Identifiable>: Identifiable {
    let item: Item
    let originalIndex: Int
    let tier: MosaicTier
    let columnSpan: Int
    let rowSpan: Int

    var id: Int { originalIndex }
}

/// A horizontally laid-out mosaic band.
///
/// A band either contains a single featured tile (`featuredTile`) and the
/// small tiles that fit beside it, or a plain row of small tiles. The
/// `rowSpan` value is the number of base rows occupied by the band and sets
/// the band's height in the artwork view.
struct MosaicBand<Item: Identifiable>: Identifiable {
    let id: Int
    let rowSpan: Int
    let columnCount: Int
    let tiles: [MosaicTile<Item>]
    let featuredTile: MosaicTile<Item>?

    var originalIndices: [Int] {
        tiles.map(\.originalIndex)
    }

    var smallTiles: [MosaicTile<Item>] {
        tiles.filter { $0.id != featuredTile?.id }
    }
}

/// The column counts the artwork mosaic offers.
enum LibraryMosaicColumns {
    static let range = 2 ... 6

    static func clamped(_ count: Int) -> Int {
        min(range.upperBound, max(range.lowerBound, count))
    }
}

enum LibraryMosaicLayout {
    /// Fewer items than this stay a uniform grid. A featured tile in a small
    /// collection leaves most of its band empty, and two featured covers of
    /// very different sizes read as a broken layout.
    static let minimumItemsForFeaturing = 12

    /// Builds deterministic, order-preserving bands for a set of items.
    ///
    /// A medium or large item starts a featured band. Its span is bounded by
    /// `columns - 1`, leaving at least one column for the small tiles that
    /// follow it. Only consecutive small tiles are consumed by that band;
    /// another featured item starts the next band, which keeps ordering and
    /// tier decisions stable as pages are appended.
    static func bands<Item: Identifiable>(
        items: [Item],
        tier: (Item) -> MosaicTier,
        columns requestedColumns: Int
    ) -> [MosaicBand<Item>] {
        bands(items: items, tiers: items.map(tier), columns: requestedColumns)
    }

    /// The same banding with one tier per item, by position.
    static func bands<Item: Identifiable>(
        items: [Item],
        tiers: [MosaicTier],
        columns requestedColumns: Int
    ) -> [MosaicBand<Item>] {
        let columns = max(2, min(6, requestedColumns))
        guard !items.isEmpty else { return [] }
        let tier = { (index: Int) in tiers.indices.contains(index) ? tiers[index] : .small }

        var result: [MosaicBand<Item>] = []
        var index = 0

        while index < items.count {
            let currentTier = tier(index)

            if currentTier >= .medium {
                let featureSpan = max(1, min(currentTier.rawValue, columns - 1))
                let rowSpan = max(1, currentTier.rawValue)
                let sideColumnCount = max(1, columns - featureSpan)
                let sideCapacity = sideColumnCount * rowSpan
                let feature = MosaicTile(
                    item: items[index],
                    originalIndex: index,
                    tier: currentTier,
                    columnSpan: featureSpan,
                    rowSpan: rowSpan
                )
                var tiles = [feature]
                index += 1

                while index < items.count, tiles.count - 1 < sideCapacity {
                    let nextTier = tier(index)
                    guard nextTier == .small else { break }
                    tiles.append(
                        MosaicTile(
                            item: items[index],
                            originalIndex: index,
                            tier: .small,
                            columnSpan: 1,
                            rowSpan: 1
                        )
                    )
                    index += 1
                }

                result.append(
                    MosaicBand(
                        id: feature.originalIndex,
                        rowSpan: rowSpan,
                        columnCount: columns,
                        tiles: tiles,
                        featuredTile: feature
                    )
                )
            } else {
                let startIndex = index
                var tiles: [MosaicTile<Item>] = []
                while index < items.count, tiles.count < columns {
                    let nextTier = tier(index)
                    guard nextTier == .small else { break }
                    tiles.append(
                        MosaicTile(
                            item: items[index],
                            originalIndex: index,
                            tier: .small,
                            columnSpan: 1,
                            rowSpan: 1
                        )
                    )
                    index += 1
                }

                // The loop can only reach this branch with a small item, but
                // keep progress explicit if a future tier is introduced.
                if tiles.isEmpty {
                    let fallbackTier = tier(index)
                    tiles.append(
                        MosaicTile(
                            item: items[index],
                            originalIndex: index,
                            tier: fallbackTier,
                            columnSpan: 1,
                            rowSpan: 1
                        )
                    )
                    index += 1
                }

                result.append(
                    MosaicBand(
                        id: startIndex,
                        rowSpan: 1,
                        columnCount: columns,
                        tiles: tiles,
                        featuredTile: nil
                    )
                )
            }
        }

        return result
    }

    /// Assigns tiers from raw play counts using deterministic percentile
    /// ranks. A library with no plays deliberately remains a uniform grid.
    static func percentileTiers<Item>(
        items: [Item],
        playCount: (Item) -> Int
    ) -> [MosaicTier] {
        let counts = items.map { max(0, playCount($0)) }
        let thresholds = TierThresholds(counts: counts)
        return counts.map { thresholds?.tier(for: $0) ?? .small }
    }

    /// Tiers that stay put once an item has been placed: items in `placed`
    /// keep their tier, and only new items, such as a page appended while the
    /// listener scrolls, are ranked against the counts now loaded.
    static func stableTiers<Item: Identifiable>(
        items: [Item],
        placed: [Item.ID: MosaicTier],
        playCount: (Item) -> Int
    ) -> [MosaicTier] {
        let thresholds = TierThresholds(counts: items.map { max(0, playCount($0)) })
        return items.map { item in
            placed[item.id] ?? thresholds?.tier(for: max(0, playCount(item))) ?? .small
        }
    }

    /// Medium and large thresholds from the 75th and 95th percentiles of the
    /// played items only, so unplayed items never reach a featured tier
    /// however few items have plays. Each tier also holds at most its share
    /// of the loaded items (25 percent medium or larger, 5 percent large);
    /// when equal counts would push a tier past that share, its threshold
    /// moves up to the next higher count, so items played equally often
    /// always share a size and a library of single plays stays a uniform grid.
    private struct TierThresholds {
        let medium: Int?
        let large: Int?

        init?(counts: [Int]) {
            let played = counts.filter { $0 > 0 }.sorted()
            guard !played.isEmpty else { return nil }
            let total = counts.count
            func capped(_ percentile: Double, share: Double) -> Int? {
                let cap = Int((Double(total) * share).rounded(.up))
                var threshold = LibraryMosaicLayout.percentileThreshold(played, percentile: percentile)
                while played.count - (played.firstIndex { $0 >= threshold } ?? played.count) > cap {
                    guard let higher = played.first(where: { $0 > threshold }) else { return nil }
                    threshold = higher
                }
                return threshold
            }
            medium = capped(0.75, share: 0.25)
            large = capped(0.95, share: 0.05)
        }

        func tier(for count: Int) -> MosaicTier {
            if let large, count >= large {
                .large
            } else if let medium, count >= medium {
                .medium
            } else {
                .small
            }
        }
    }

    fileprivate static func percentileThreshold(_ sorted: [Int], percentile: Double) -> Int {
        guard let last = sorted.indices.last else { return 0 }
        let rank = Int((Double(last) * percentile).rounded(.up))
        return sorted[min(last, max(0, rank))]
    }
}

/// Memoizes one mosaic's layout. Tiers are assigned once per item and kept
/// while pages append or a refresh reloads the same items, and bands are
/// rebuilt only when the items or the column count change, so a pinch does
/// not re-rank and re-pack everything loaded on each frame.
///
/// Owned by one mosaic view identity; a new query or sort gives the view a
/// new identity and with it a fresh cache.
@MainActor
final class MosaicLayoutCache<Item: Identifiable & Equatable> {
    private var items: [Item] = []
    private var tiers: [MosaicTier] = []
    private var placedTiers: [Item.ID: MosaicTier] = [:]
    private var bandsByColumns: [Int: [MosaicBand<Item>]] = [:]

    func bands(for newItems: [Item], columns: Int, playCount: (Item) -> Int) -> [MosaicBand<Item>] {
        if newItems != items {
            if newItems.count < LibraryMosaicLayout.minimumItemsForFeaturing {
                // Not recorded as placed, so the items can still be featured
                // once the collection grows past the minimum.
                tiers = Array(repeating: .small, count: newItems.count)
            } else {
                tiers = LibraryMosaicLayout.stableTiers(items: newItems, placed: placedTiers, playCount: playCount)
                for (item, tier) in zip(newItems, tiers) where placedTiers[item.id] == nil {
                    placedTiers[item.id] = tier
                }
            }
            items = newItems
            bandsByColumns = [:]
        }
        if let cached = bandsByColumns[columns] {
            return cached
        }
        let built = LibraryMosaicLayout.bands(items: newItems, tiers: tiers, columns: columns)
        bandsByColumns[columns] = built
        return built
    }
}
