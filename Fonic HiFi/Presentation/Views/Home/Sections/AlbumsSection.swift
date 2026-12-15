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
    let albumZoomNamespace: Namespace.ID
    let onAlbumTap: (Album) -> Void
    @State private var shelfWidth: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            HomeSectionHeader(title: title)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Spacing.large) {
                    ForEach(Array(albums.enumerated()), id: \.element.id) { index, album in
                        ExpandableAlbumCard(
                            album: album,
                            availableWidth: shelfWidth,
                            albumZoomNamespace: albumZoomNamespace,
                            onTap: { onAlbumTap(album) }
                        )
                        .id(index)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, DesignTokens.Spacing.large)
            }
            .scrollTargetBehavior(.viewAligned)
            .modifier(AlbumScrollFeedback())
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
        }
    }
}

#Preview {
    @Previewable @Namespace var namespace
    AlbumsSection(
        title: "Albums",
        albums: [],
        albumZoomNamespace: namespace,
        onAlbumTap: { _ in }
    )
}
