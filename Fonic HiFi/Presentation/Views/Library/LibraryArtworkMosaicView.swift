import SwiftUI

/// A lazy, edge-to-edge artwork mosaic for one Library section.
///
/// The tile closure owns the section-specific action (play, open album,
/// artist, or playlist). This keeps playback and navigation authority in
/// `LibraryView` while this view owns only layout, pagination hooks, and
/// density interaction.
@MainActor
struct LibraryArtworkMosaicView<Item: Identifiable, TileContent: View>: View {
    private struct IndexedItem: Identifiable {
        let item: Item
        let originalIndex: Int

        var id: Int { originalIndex }
    }

    private let items: [Item]
    private let playCount: (Item) -> Int
    private let tileLabel: (Item) -> String
    private let onLoadNextPage: (Int) -> Void
    private let columnsBinding: Binding<Int>
    private let isPaginating: Bool
    private let tileContent: (Item, CGSize) -> TileContent

    private let gutter: CGFloat = 2

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var magnification: CGFloat = 1
    @State private var visibleBandIndex = 0

    init(
        items: [Item],
        columns: Binding<Int>,
        playCount: @escaping (Item) -> Int,
        tileLabel: @escaping (Item) -> String,
        onLoadNextPage: @escaping (Int) -> Void,
        isPaginating: Bool = false,
        @ViewBuilder tileContent: @escaping (Item, CGSize) -> TileContent
    ) {
        self.items = items
        self.columnsBinding = columns
        self.playCount = playCount
        self.tileLabel = tileLabel
        self.onLoadNextPage = onLoadNextPage
        self.isPaginating = isPaginating
        self.tileContent = tileContent
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = makeLayout()
            let width = max(0, geometry.size.width)
            let cellLength = cellLength(for: width, columns: layout.columns)

            ScrollView {
                LazyVStack(spacing: gutter) {
                    ForEach(layout.bands) { band in
                        bandView(band, cellLength: cellLength)
                    }

                    if isPaginating {
                        ProgressView()
                            .padding(.vertical, DesignTokens.Spacing.xLarge)
                            .accessibilityLabel("Loading more library items")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: Int.self) { scrollGeometry in
                bandIndex(
                    at: scrollGeometry.contentOffset.y,
                    bands: layout.bands,
                    cellLength: cellLength
                )
            } action: { _, newIndex in
                visibleBandIndex = newIndex
            }
        }
        .simultaneousGesture(pinchGesture)
        .animation(reduceMotion ? nil : .snappy, value: effectiveColumns)
        .sensoryFeedback(.selection, trigger: columnsBinding.wrappedValue)
        .sensoryFeedback(trigger: visibleBandIndex) { oldIndex, newIndex in
            guard oldIndex != newIndex else { return nil }
            return .impact(weight: impactWeight)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Artwork mosaic")
        .accessibilityValue("\(committedColumns) columns")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                columnsBinding.wrappedValue = min(6, committedColumns + 1)
            case .decrement:
                columnsBinding.wrappedValue = max(2, committedColumns - 1)
            @unknown default:
                break
            }
        }
    }

    private var committedColumns: Int {
        max(2, min(6, columnsBinding.wrappedValue))
    }

    private var effectiveColumns: Int {
        let proposed = CGFloat(committedColumns) / max(0.25, magnification)
        return max(2, min(6, Int(proposed.rounded())))
    }

    private var impactWeight: SensoryFeedback.Weight {
        switch committedColumns {
        case 5...:
            .light
        case 3...4:
            .medium
        default:
            .heavy
        }
    }

    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .updating($magnification) { value, state, _ in
                state = value.magnification
            }
            .onEnded { value in
                let proposed = CGFloat(committedColumns) / max(0.25, value.magnification)
                let snapped = max(2, min(6, Int(proposed.rounded())))
                guard snapped != columnsBinding.wrappedValue else { return }
                columnsBinding.wrappedValue = snapped
            }
    }

    private func makeLayout() -> (columns: Int, bands: [MosaicBand<IndexedItem>]) {
        let indexedItems = items.enumerated().map {
            IndexedItem(item: $0.element, originalIndex: $0.offset)
        }
        let tiers = LibraryMosaicLayout.percentileTiers(items: items, playCount: playCount)
        let bands = LibraryMosaicLayout.bands(
            items: indexedItems,
            tier: { tiers[$0.originalIndex] },
            columns: effectiveColumns
        )
        return (effectiveColumns, bands)
    }

    private func cellLength(for width: CGFloat, columns: Int) -> CGFloat {
        guard columns > 0 else { return width }
        return max(0, (width - gutter * CGFloat(columns - 1)) / CGFloat(columns))
    }

    @ViewBuilder
    private func bandView(
        _ band: MosaicBand<IndexedItem>,
        cellLength: CGFloat
    ) -> some View {
        if let featuredTile = band.featuredTile {
            let featureWidth = cellLength * CGFloat(featuredTile.columnSpan)
                + gutter * CGFloat(max(0, featuredTile.columnSpan - 1))
            let featureHeight = cellLength * CGFloat(featuredTile.rowSpan)
                + gutter * CGFloat(max(0, featuredTile.rowSpan - 1))
            let sideColumns = max(1, band.columnCount - featuredTile.columnSpan)
            let sideWidth = cellLength * CGFloat(sideColumns)
                + gutter * CGFloat(max(0, sideColumns - 1))

            HStack(spacing: gutter) {
                tileView(
                    featuredTile,
                    size: CGSize(width: featureWidth, height: featureHeight)
                )
                sideTiles(
                    band.smallTiles,
                    columns: sideColumns,
                    rows: band.rowSpan,
                    cellLength: cellLength
                )
                .frame(width: sideWidth, height: featureHeight)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: gutter) {
                ForEach(band.tiles) { tile in
                    tileView(tile, size: CGSize(width: cellLength, height: cellLength))
                }
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private func sideTiles(
        _ tiles: [MosaicTile<IndexedItem>],
        columns: Int,
        rows expectedRows: Int,
        cellLength: CGFloat
    ) -> some View {
        let rowChunks = tiles.chunked(into: columns)
        VStack(spacing: gutter) {
            ForEach(Array(rowChunks.enumerated()), id: \.offset) { _, row in
                HStack(spacing: gutter) {
                    ForEach(row) { tile in
                        tileView(tile, size: CGSize(width: cellLength, height: cellLength))
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            ForEach(rowChunks.count..<max(rowChunks.count, expectedRows), id: \.self) { _ in
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            }
        }
    }

    private func tileView(
        _ tile: MosaicTile<IndexedItem>,
        size: CGSize
    ) -> some View {
        tileContent(tile.item.item, size)
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(tileLabel(tile.item.item))
            .onAppear {
                onLoadNextPage(tile.originalIndex)
            }
    }

    private func bandIndex(
        at offset: CGFloat,
        bands: [MosaicBand<IndexedItem>],
        cellLength: CGFloat
    ) -> Int {
        guard !bands.isEmpty else { return 0 }

        let starts = LibraryMosaicLayout.cumulativeBandOffsets(
            bands: bands,
            cellLength: cellLength,
            gutter: gutter
        )

        let y = max(0, offset)
        var lower = 0
        var upper = starts.count - 1
        var result = 0
        while lower <= upper {
            let middle = (lower + upper) / 2
            if starts[middle] <= y {
                result = middle
                lower = middle + 1
            } else {
                upper = middle - 1
            }
        }
        return result
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0, !isEmpty else { return [] }
        return stride(from: 0, to: count, by: size).map { start in
            Array(self[start..<Swift.min(start + size, count)])
        }
    }
}
