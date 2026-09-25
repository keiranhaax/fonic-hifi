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
/// `rowSpan` value is the number of base rows occupied by the band and is
/// used by the artwork view to calculate cumulative scroll boundaries.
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

enum LibraryMosaicLayout {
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
        let columns = max(2, min(6, requestedColumns))
        guard !items.isEmpty else { return [] }

        var result: [MosaicBand<Item>] = []
        var index = 0

        while index < items.count {
            let currentTier = tier(items[index])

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
                    let nextTier = tier(items[index])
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
                    let nextTier = tier(items[index])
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
                    let fallbackTier = tier(items[index])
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
        guard !items.isEmpty else { return [] }
        let counts = items.map { max(0, playCount($0)) }
        guard counts.contains(where: { $0 > 0 }) else {
            return Array(repeating: .small, count: items.count)
        }

        let sorted = counts.sorted()
        let mediumThreshold = percentileThreshold(sorted, percentile: 0.75)
        let largeThreshold = percentileThreshold(sorted, percentile: 0.95)

        return counts.map { count in
            if count >= largeThreshold {
                .large
            } else if count >= mediumThreshold {
                .medium
            } else {
                .small
            }
        }
    }

    /// Returns the y-origin of every band, including the inter-band gutter in
    /// each subsequent offset. These prefix sums let scroll feedback trigger
    /// exactly when a variable-height band boundary crosses the viewport.
    static func cumulativeBandOffsets<Item: Identifiable>(
        bands: [MosaicBand<Item>],
        cellLength: CGFloat,
        gutter: CGFloat
    ) -> [CGFloat] {
        var offset: CGFloat = 0
        return bands.map { band in
            defer {
                offset += cellLength * CGFloat(max(1, band.rowSpan))
                    + gutter * CGFloat(max(0, band.rowSpan - 1))
                    + gutter
            }
            return offset
        }
    }

    private static func percentileThreshold(_ sorted: [Int], percentile: Double) -> Int {
        guard let last = sorted.indices.last else { return 0 }
        let rank = Int((Double(last) * percentile).rounded(.up))
        return sorted[min(last, max(0, rank))]
    }
}
