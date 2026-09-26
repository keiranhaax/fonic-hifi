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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HomeSectionHeader(title: title)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(albums) { album in
                        ExpandableAlbumCard(
                            album: album,
                            onTap: { onAlbumTap(album) }
                        )
                    }
                }
                .padding(.horizontal)
            }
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
