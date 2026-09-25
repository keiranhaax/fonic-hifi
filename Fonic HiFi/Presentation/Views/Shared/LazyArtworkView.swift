//
//  LazyArtworkView.swift
//  Fonic HiFi
//
//  Lazy-loading artwork component that fetches artwork on-demand via ArtworkService.
//  Supports multiple lookup modes: by track ID, album ID, or album title/artist.
//

import SwiftUI

/// Lazy-loading artwork view that fetches from ArtworkService on demand.
/// Shows placeholder while loading, then transitions to actual artwork.
@MainActor
struct LazyArtworkView: View {
    // MARK: - Lookup Keys

    private let trackId: UUID?
    private let albumId: UUID?
    private let albumTitle: String?
    private let albumArtist: String?
    private let artistId: UUID?

    // MARK: - Appearance

    let size: CGFloat
    var cornerRadius: CGFloat = 8
    var placeholderIcon: String = "music.note"
    var contentMode: ContentMode = .fill

    // MARK: - Environment & State

    @Environment(\.artworkService) private var artworkService
    @Environment(\.artworkRevision) private var artworkRevision
    @StateObject private var presentation = ArtworkPresentation()

    // MARK: - Convenience Initializers

    /// Initialize with a track ID for lazy loading
    init(trackId: UUID, size: CGFloat, cornerRadius: CGFloat = 8, placeholderIcon: String = "music.note") {
        self.artistId = nil
        self.trackId = trackId
        self.albumId = nil
        self.albumTitle = nil
        self.albumArtist = nil
        self.size = size
        self.cornerRadius = cornerRadius
        self.placeholderIcon = placeholderIcon
    }

    /// Initialize with an album ID for lazy loading
    init(albumId: UUID, size: CGFloat, cornerRadius: CGFloat = 8, placeholderIcon: String = "square.stack") {
        self.artistId = nil
        self.trackId = nil
        self.albumId = albumId
        self.albumTitle = nil
        self.albumArtist = nil
        self.size = size
        self.cornerRadius = cornerRadius
        self.placeholderIcon = placeholderIcon
    }

    /// Initialize with album title and artist for lazy loading (useful for SwiftData models)
    init(albumTitle: String, albumArtist: String, size: CGFloat, cornerRadius: CGFloat = 8, placeholderIcon: String = "square.stack") {
        self.artistId = nil
        self.trackId = nil
        self.albumId = nil
        self.albumTitle = albumTitle
        self.albumArtist = albumArtist
        self.size = size
        self.cornerRadius = cornerRadius
        self.placeholderIcon = placeholderIcon
    }

    /// Initialize with a Track model (uses track.id for lookup)
    init(track: Track, size: CGFloat, cornerRadius: CGFloat = 8, contentMode: ContentMode = .fill) {
        self.artistId = nil
        self.trackId = track.id
        self.albumId = nil
        self.albumTitle = nil
        self.albumArtist = nil
        self.size = size
        self.cornerRadius = cornerRadius
        self.placeholderIcon = "music.note"
        self.contentMode = contentMode
    }

    /// Initialize with an Album model (uses album.id for lookup)
    init(album: Album, size: CGFloat, cornerRadius: CGFloat = 8) {
        self.artistId = nil
        self.trackId = nil
        self.albumId = album.id
        self.albumTitle = nil
        self.albumArtist = nil
        self.size = size
        self.cornerRadius = cornerRadius
        self.placeholderIcon = "square.stack"
    }

    init(artistId: UUID, size: CGFloat, cornerRadius: CGFloat = 40) {
        self.artistId = artistId
        trackId = nil
        albumId = nil
        albumTitle = nil
        albumArtist = nil
        self.size = size
        self.cornerRadius = cornerRadius
        placeholderIcon = "person.fill"
    }

    // MARK: - Body

    var body: some View {
        artworkContent
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .task(id: taskIdentifier + ":\(artworkRevision)") {
                await loadArtwork()
            }
    }

    // MARK: - Task Identifier

    private var taskIdentifier: String {
        if let artistId { return "artist:\(artistId)" }
        if let trackId { return "track:\(trackId)" }
        if let albumId { return "album:\(albumId)" }
        if let title = albumTitle, let artist = albumArtist { return "name:\(title):\(artist)" }
        return "none"
    }

    // MARK: - Content Views

    @ViewBuilder
    private var artworkContent: some View {
        if let image = presentation.artwork?.image {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: contentMode)
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.gray.opacity(0.3))
            .overlay {
                if size.isFinite, size > 0 {
                    Image(systemName: placeholderIcon)
                        .font(.system(size: max(1, min(size * 0.4, 40))))
                        .foregroundStyle(.secondary)
                }
            }
    }

    // MARK: - Loading

    private func loadArtwork() async {
        await presentation.load {
            guard let service = artworkService else { return nil }
            if let artistId { return await service.artistArtwork(for: artistId) }
            if let trackId {
                return await service.artwork(for: trackId)
            }
            if let albumId {
                return await service.albumArtwork(for: albumId)
            }
            if let title = albumTitle, let artist = albumArtist {
                return await service.albumArtwork(title: title, artist: artist)
            }
            return nil
        }
    }
}

// MARK: - Previews

#Preview("Track Artwork") {
    LazyArtworkView(trackId: UUID(), size: 60)
        .padding()
}

#Preview("Album Artwork") {
    LazyArtworkView(albumId: UUID(), size: 150)
        .padding()
}

#Preview("Album by Name") {
    LazyArtworkView(albumTitle: "Test Album", albumArtist: "Test Artist", size: 120)
        .padding()
}
