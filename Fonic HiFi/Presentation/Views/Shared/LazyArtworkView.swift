//
//  LazyArtworkView.swift
//  Fonic HiFi
//
//  Lazy-loading artwork component that fetches artwork on-demand via ArtworkService.
//  Supports lookup by track ID, album ID, or artist ID.
//

import SwiftUI

/// Lazy-loading artwork view that fetches from ArtworkService on demand.
/// Shows placeholder while loading, then transitions to actual artwork.
@MainActor
struct LazyArtworkView: View {
    // MARK: - Lookup Keys

    private let trackId: UUID?
    private let albumId: UUID?
    private let artistId: UUID?

    // MARK: - Appearance

    let size: CGFloat
    var cornerRadius: CGFloat = 8
    var placeholderIcon: String = "music.note"
    var contentMode: ContentMode = .fill

    // MARK: - Environment & State

    @Environment(\.artworkService) private var artworkService
    @Environment(\.albumArtworkPreviews) private var albumPreviews
    @Environment(\.artworkRevision) private var artworkRevision
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var presentation = ArtworkPresentation()

    // MARK: - Convenience Initializers

    /// Initialize with a track ID for lazy loading
    init(trackId: UUID, size: CGFloat, cornerRadius: CGFloat = 8, placeholderIcon: String = "music.note") {
        self.artistId = nil
        self.trackId = trackId
        self.albumId = nil
        self.size = size
        self.cornerRadius = cornerRadius
        self.placeholderIcon = placeholderIcon
    }

    /// Initialize with an album ID for lazy loading
    init(albumId: UUID, size: CGFloat, cornerRadius: CGFloat = 8, placeholderIcon: String = "square.stack") {
        self.artistId = nil
        self.trackId = nil
        self.albumId = albumId
        self.size = size
        self.cornerRadius = cornerRadius
        self.placeholderIcon = placeholderIcon
    }

    /// Initialize with a Track model (uses track.id for lookup)
    init(track: Track, size: CGFloat, cornerRadius: CGFloat = 8, contentMode: ContentMode = .fill) {
        self.artistId = nil
        self.trackId = track.id
        self.albumId = nil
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
        self.size = size
        self.cornerRadius = cornerRadius
        self.placeholderIcon = "square.stack"
    }

    init(artistId: UUID, size: CGFloat, cornerRadius: CGFloat = 40) {
        self.artistId = artistId
        trackId = nil
        albumId = nil
        self.size = size
        self.cornerRadius = cornerRadius
        placeholderIcon = "person.fill"
    }

    // MARK: - Body

    private var displayedImage: UIImage? {
        presentation.artwork?.image ?? albumId.flatMap { albumPreviews?.image(for: $0, revision: artworkRevision) }
    }

    var body: some View {
        artworkContent
            // The cover fades in over the placeholder. Only opacity changes,
            // so the frame is the same throughout; a sharper or replaced
            // cover still swaps in place, and Reduce Motion swaps at once.
            .animation(
                reduceMotion ? nil : .easeOut(duration: DesignTokens.Animation.quickFadeDuration),
                value: displayedImage != nil
            )
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            // The pixel length is part of the identity, so a tile that grows
            // (a mosaic pinch) decodes a sharper thumbnail.
            .task(id: taskIdentifier + ":\(artworkRevision):\(Int(pixelLength))") {
                await loadArtwork()
            }
    }

    // MARK: - Task Identifier

    private var taskIdentifier: String {
        if let artistId { return "artist:\(artistId)" }
        if let trackId { return "track:\(trackId)" }
        if let albumId { return "album:\(albumId)" }
        return "none"
    }

    /// The displayed size in pixels, which the cover is decoded for.
    private var pixelLength: CGFloat {
        guard size.isFinite, size > 0 else { return 0 }
        return (size * displayScale).rounded(.up)
    }

    // MARK: - Content Views

    private var artworkContent: some View {
        ZStack {
            if let image = displayedImage {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity)
            } else {
                placeholder
                    .transition(.opacity)
            }
        }
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color(uiColor: .secondarySystemFill))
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
        await presentation.load(pixelLength: pixelLength > 0 ? pixelLength : nil) {
            guard let service = artworkService else { return nil }
            if let artistId { return await service.artistArtwork(for: artistId) }
            if let trackId {
                return await service.artwork(for: trackId)
            }
            if let albumId {
                return await service.albumArtwork(for: albumId)
            }
            return nil
        }
        guard !Task.isCancelled, let albumId else { return }
        albumPreviews?.update(presentation.artwork?.image, for: albumId, revision: artworkRevision)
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
