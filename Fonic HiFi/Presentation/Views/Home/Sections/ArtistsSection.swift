//
//  ArtistsSection.swift
//  Fonic HiFi
//
//  Horizontal scrolling artist avatars section
//

import SwiftUI

@MainActor
struct ArtistsSection: View {
    let artists: [Artist]
    let onArtistTap: (Artist) -> Void
    @State private var shelfWidth: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            HomeSectionHeader(title: "Your Artists")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Spacing.large) {
                    ForEach(artists) { artist in
                        Button { onArtistTap(artist) } label: {
                            ArtistAvatarView(artist: artist, availableWidth: shelfWidth)
                        }
                        .buttonStyle(PlaybackPressStyle(pressedScale: 0.97))
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Open artist \(artist.name)")
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.large)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
        }
    }
}

private struct ArtistAvatarView: View {
    let artist: Artist
    /// The shelf's visible width; 0 until measured.
    let availableWidth: CGFloat
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The avatar and its name column grow with the text size.
    @ScaledMetric(relativeTo: .caption) private var scaledSize: CGFloat = 80

    /// Capped to the shelf less its side padding (16 each side).
    private var avatarSize: CGFloat {
        HomeCardMetrics.cappedWidth(scaled: scaledSize, available: availableWidth, inset: 32)
    }

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.small) {
            LazyArtworkView(artistId: artist.id, size: avatarSize, cornerRadius: avatarSize / 2)
                .frame(width: avatarSize, height: avatarSize)
                .clipShape(Circle())
                .overlay {
                    Circle()
                        .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                }

            // Two reserved lines fit most names and keep every cell the same height.
            Text(artist.name)
                .font(.caption)
                .multilineTextAlignment(.center)
                .lineLimit(
                    dynamicTypeSize.isAccessibilitySize ? 3 : 2,
                    reservesSpace: !dynamicTypeSize.isAccessibilitySize
                )
                .frame(width: avatarSize, alignment: .top)
        }
    }
}

#Preview {
    ArtistsSection(
        artists: [],
        onArtistTap: { _ in }
    )
}
