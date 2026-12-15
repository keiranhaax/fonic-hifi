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
    let albumZoomNamespace: Namespace.ID
    let onTap: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The card grows with the text size so names stay readable.
    @ScaledMetric(relativeTo: .subheadline) private var scaledWidth: CGFloat = 140

    /// Capped to the shelf less its side padding (16 each side).
    private var cardWidth: CGFloat {
        HomeCardMetrics.cappedWidth(scaled: scaledWidth, available: availableWidth, inset: 32)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
                LazyArtworkView(album: album, size: cardWidth, cornerRadius: DesignTokens.CornerRadius.medium)
                    .scrollTransition(reduceMotion ? .identity : .interactive, axis: .horizontal) { cover, phase in
                        cover.scaleEffect(phase.isIdentity ? 1 : 0.96)
                    }
                    .matchedTransitionSource(id: album.id, in: albumZoomNamespace)

                VStack(alignment: .leading, spacing: 2) {
                    Text(album.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)

                    Text(album.albumArtist)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                }
                .frame(minHeight: 34, alignment: .topLeading)
            }
            // The cover and its text are the card, like the track shelves;
            // no filled container around them.
            .frame(width: cardWidth, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlaybackPressStyle(pressedScale: 0.97))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Open album \(album.title) by \(album.albumArtist)")
    }
}

#Preview {
    @Previewable @Namespace var namespace
    ExpandableAlbumCard(
        album: Album(title: "Sample Album", albumArtist: "Sample Artist"),
        albumZoomNamespace: namespace,
        onTap: {}
    )
}
