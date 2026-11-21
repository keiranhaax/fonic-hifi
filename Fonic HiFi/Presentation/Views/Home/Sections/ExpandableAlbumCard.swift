//
//  ExpandableAlbumCard.swift
//  Fonic HiFi
//
//  Album card for the Home albums shelf; opens the album sheet
//

import SwiftUI

@MainActor
struct ExpandableAlbumCard: View {
    let album: Album
    /// The shelf's visible width; 0 until measured.
    var availableWidth: CGFloat = 0
    let onTap: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The card grows with the text size so names stay readable.
    @ScaledMetric(relativeTo: .callout) private var scaledWidth: CGFloat = 140

    /// Shelf side padding (16 each side) and the card's own padding (8 each side).
    private var cardWidth: CGFloat {
        HomeCardMetrics.cappedWidth(scaled: scaledWidth, available: availableWidth, inset: 48)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
                LazyArtworkView(album: album, size: cardWidth, cornerRadius: DesignTokens.CornerRadius.small)

                VStack(alignment: .leading, spacing: 2) {
                    Text(album.title)
                        .font(.callout.bold())
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)

                    Text(album.albumArtist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                }
                .frame(minHeight: 34, alignment: .topLeading)
            }
            .frame(width: cardWidth, alignment: .leading)
            .padding(8)
            .contentShape(Rectangle())
            .homeCardSurface()
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Open album \(album.title) by \(album.albumArtist)")
    }
}

#Preview {
    ExpandableAlbumCard(
        album: Album(title: "Sample Album", albumArtist: "Sample Artist"),
        onTap: {}
    )
}
