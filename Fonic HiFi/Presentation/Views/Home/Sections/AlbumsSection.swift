//
//  AlbumsSection.swift
//  Fonic HiFi
//
//  Horizontal scrolling albums carousel
//

import SwiftUI

@MainActor
struct AlbumsSection: View {
    let title: LocalizedStringKey
    let albums: [Album]
    let onAlbumTap: (Album) -> Void
    @State private var shelfWidth: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            HomeSectionHeader(title: title)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Spacing.large) {
                    ForEach(albums) { album in
                        ExpandableAlbumCard(
                            album: album,
                            availableWidth: shelfWidth,
                            onTap: { onAlbumTap(album) }
                        )
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.large)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
        }
    }
}

#Preview {
    AlbumsSection(
        title: "Albums",
        albums: [],
        onAlbumTap: { _ in }
    )
}
