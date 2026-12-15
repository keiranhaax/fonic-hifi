import SwiftUI
import UIKit

/// Keeps the displayed cover stable while a replacement loads. ArtworkService
/// remains the owner of fetching and caching library data.
@MainActor
final class ArtworkPresentation: ObservableObject {
    struct Artwork: Identifiable {
        let id = UUID()
        let image: UIImage
        fileprivate let data: Data
        /// The shorter side the image was decoded for, in pixels; `nil` when
        /// it was decoded at full size.
        fileprivate let decodedPixelLength: CGFloat?
    }

    @Published private(set) var artwork: Artwork?
    private var requestID = UUID()

    /// Loads and decodes a cover.
    ///
    /// - Parameter pixelLength: The displayed length of the image's shorter
    ///   side in pixels. A larger cover is decoded as a thumbnail of that
    ///   size rather than in full, so a 56-point row does not hold a 500-pixel
    ///   bitmap; `nil` decodes the full image.
    func load(pixelLength: CGFloat? = nil, _ fetch: () async -> Data?) async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        requestID = request
        let data = await fetch()
        guard !Task.isCancelled, request == requestID else { return }
        if let artwork, data == artwork.data, Self.covers(artwork.decodedPixelLength, pixelLength) {
            return
        }

        guard let data, let image = UIImage(data: data) else {
            artwork = nil
            return
        }
        let target = Self.thumbnailSize(for: image.size, pixelLength: pixelLength)
        let preparedImage = if let target {
            await image.byPreparingThumbnail(ofSize: target) ?? image
        } else {
            await image.byPreparingForDisplay() ?? image
        }
        guard !Task.isCancelled, request == requestID else { return }
        artwork = Artwork(image: preparedImage, data: data, decodedPixelLength: target == nil ? nil : pixelLength)
    }

    /// Shows a cover another presentation already loaded and decoded for the
    /// same request, so a view that appears for it starts with that cover
    /// instead of loading it again. A current cover with the same data, or a
    /// candidate decoded smaller than `pixelLength`, leaves it unchanged.
    func adopt(_ candidate: Artwork, pixelLength: CGFloat? = nil) {
        guard Self.covers(candidate.decodedPixelLength, pixelLength) else { return }
        if let artwork, artwork.data == candidate.data, Self.covers(artwork.decodedPixelLength, pixelLength) {
            return
        }
        artwork = candidate
    }

    /// The thumbnail size that fills `pixelLength` on the shorter side while
    /// keeping the aspect ratio, or `nil` when the image is not larger than
    /// that and decodes in full.
    static func thumbnailSize(for imageSize: CGSize, pixelLength: CGFloat?) -> CGSize? {
        guard let pixelLength, pixelLength.isFinite, pixelLength > 0 else { return nil }
        let shorterSide = min(imageSize.width, imageSize.height)
        guard shorterSide > pixelLength else { return nil }
        let scale = pixelLength / shorterSide
        return CGSize(
            width: (imageSize.width * scale).rounded(.up),
            height: (imageSize.height * scale).rounded(.up)
        )
    }

    /// Whether an image decoded for `decoded` pixels is sharp enough for `requested`.
    private static func covers(_ decoded: CGFloat?, _ requested: CGFloat?) -> Bool {
        guard let decoded else { return true }
        guard let requested else { return false }
        return decoded >= requested
    }
}

/// A window's recently displayed album thumbnails bridge the first frame of
/// a new layout or detail page. Full-size artwork still loads independently.
@MainActor
final class AlbumArtworkPreviews {
    private let images = NSCache<NSString, UIImage>()

    init() {
        images.totalCostLimit = 12 * 1024 * 1024
        images.countLimit = 48
    }

    func image(for album: UUID, revision: UInt64) -> UIImage? {
        images.object(forKey: "\(album):\(revision)" as NSString)
    }

    func update(_ image: UIImage?, for album: UUID, revision: UInt64) {
        let key = "\(album):\(revision)" as NSString
        guard let image, let bitmap = image.cgImage else {
            images.removeObject(forKey: key)
            return
        }
        let cost = bitmap.bytesPerRow * bitmap.height
        guard cost <= images.totalCostLimit else { return }
        images.setObject(image, forKey: key, cost: cost)
    }
}

extension EnvironmentValues {
    @Entry var albumArtworkPreviews: AlbumArtworkPreviews?
}
