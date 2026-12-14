import SwiftUI

@MainActor
struct HomeTrackShelf: View {
    let title: LocalizedStringKey
    let tracks: [Track]
    let onTrackTap: (Track) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            HomeSectionHeader(title: title)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.medium) {
                    ForEach(tracks) { track in
                        Button { onTrackTap(track) } label: {
                            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
                                Color.clear
                                    .aspectRatio(1, contentMode: .fit)
                                    .background { HomeCardArtwork(track: track) }
                                    .clipShape(.rect(cornerRadius: DesignTokens.CornerRadius.medium))
                                Text(track.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                Text(track.artist)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(PlaybackPressStyle(pressedScale: 0.98))
                        .contextMenu { TrackActionsMenu(track: TrackActionTarget(track)) }
                        .accessibilityLabel("Play \(track.title) by \(track.artist)")
                        .containerRelativeFrame(.horizontal, count: dynamicTypeSize.isAccessibilitySize ? 1 : 3, spacing: DesignTokens.Spacing.medium)
                    }
                }
            }
            .contentMargins(.horizontal, DesignTokens.Spacing.large, for: .scrollContent)
            .accessibilityIdentifier("HomeRecentTrackCarousel")
        }
    }
}

/// "Made for You" tile sizes at standard text sizes.
private enum HomeCollectionTileMetrics {
    /// A third of the row on a 420-point phone, the width at the default size.
    static let baseWidth: CGFloat = 124
}

@MainActor
struct HomeCollectionsSection: View {
    let collections: [HomeCollection]
    let onPlay: ([Track]) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The base width grown with the headline, so larger text widens the
    /// tiles instead of wrapping the subtitle over the cover.
    @ScaledMetric(relativeTo: .headline) private var scaledTileWidth = HomeCollectionTileMetrics.baseWidth

    var body: some View {
        // Plain values for the layout closure below.
        let fillsRow = dynamicTypeSize.isAccessibilitySize
        let growth = tileGrowth
        let spacing = DesignTokens.Spacing.small
        let maximumWidth = DesignTokens.Grid.adaptiveMaximum

        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            HomeSectionHeader(title: "Made for You")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.small) {
                    ForEach(collections) { collection in
                        if let cover = collection.tracks.first {
                            Button { onPlay(collection.tracks) } label: {
                                collectionCard(collection, cover: cover)
                            }
                            .buttonStyle(PlaybackPressStyle(pressedScale: 0.98))
                            .accessibilityLabel(Text("Play \(Text(collection.title))"))
                            .accessibilityHint(Text(collection.subtitle))
                            // A third of the row at the default size, wider as the
                            // text grows (never past the grid maximum, never below a
                            // third); the full row at accessibility sizes.
                            .containerRelativeFrame(.horizontal) { length, _ in
                                guard !fillsRow else { return length }
                                let third = (length - 2 * spacing) / 3
                                return max(third, min(third * growth, maximumWidth))
                            }
                        }
                    }
                }
            }
            .contentMargins(.horizontal, DesignTokens.Spacing.large, for: .scrollContent)
        }
    }

    private func collectionCard(_ collection: HomeCollection, cover: Track) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
            Spacer(minLength: 48)
            // One line at standard sizes: a long name shrinks slightly rather
            // than breaking mid-word in a third-width card.
            Text(collection.title)
                .font(.headline)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .minimumScaleFactor(0.75)
            Text(collection.subtitle)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(DesignTokens.Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .bottomLeading)
        // The height grows with the width so the cover keeps its proportions,
        // and never drops below today's 132 points at smaller text sizes.
        .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? nil : 132 * max(1, tileGrowth))
        .foregroundStyle(.white)
        .background {
            HomeCardArtwork(track: cover)
            LinearGradient(stops: collectionScrimStops, startPoint: .top, endPoint: .bottom)
        }
        .clipShape(.rect(cornerRadius: DesignTokens.CornerRadius.medium))
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
    }

    private var tileGrowth: CGFloat {
        scaledTileWidth / HomeCollectionTileMetrics.baseWidth
    }

    /// The cover stays clear at the top and the scrim is at full strength
    /// before the text starts, which is never above the 48-point spacer. At
    /// accessibility sizes the text fills most of the card, so the scrim does too.
    private var collectionScrimStops: [Gradient.Stop] {
        let scrim = Color.black.opacity(0.7)
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize
        return [
            .init(color: .clear, location: isAccessibilitySize ? 0 : 0.2),
            .init(color: scrim, location: isAccessibilitySize ? 0.15 : 0.4),
            .init(color: scrim, location: 1),
        ]
    }
}
