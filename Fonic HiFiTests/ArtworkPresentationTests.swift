@testable import Fonic_HiFi
import UIKit
import XCTest

@MainActor
final class ArtworkPresentationTests: XCTestCase {
    private func makeCover(side: CGFloat = 500) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let data = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
            .jpegData(withCompressionQuality: 0.8) { context in
                UIColor.systemTeal.setFill()
                context.fill(context.format.bounds)
            }
        return try XCTUnwrap(data.isEmpty ? nil : data)
    }

    private func pixelWidth(_ presentation: ArtworkPresentation) throws -> CGFloat {
        let image = try XCTUnwrap(presentation.artwork?.image)
        return image.size.width * image.scale
    }

    func testAlbumPreviewIsScopedToWindowAlbumAndArtworkRevision() throws {
        let previews = AlbumArtworkPreviews()
        let album = UUID()
        let image = try XCTUnwrap(UIImage(data: makeCover(side: 120)))
        previews.update(image, for: album, revision: 1)
        XCTAssertTrue(previews.image(for: album, revision: 1) === image)
        XCTAssertNil(AlbumArtworkPreviews().image(for: album, revision: 1))
        XCTAssertNil(previews.image(for: UUID(), revision: 1))
        XCTAssertNil(previews.image(for: album, revision: 2))

        previews.update(nil, for: album, revision: 1)
        XCTAssertNil(previews.image(for: album, revision: 1))
    }

    func testThumbnailSizeFillsTheShorterSideAndKeepsAspectRatio() {
        XCTAssertEqual(ArtworkPresentation.thumbnailSize(for: CGSize(width: 500, height: 500), pixelLength: 168), CGSize(width: 168, height: 168))
        XCTAssertEqual(ArtworkPresentation.thumbnailSize(for: CGSize(width: 500, height: 300), pixelLength: 150), CGSize(width: 250, height: 150))
        XCTAssertNil(ArtworkPresentation.thumbnailSize(for: CGSize(width: 100, height: 100), pixelLength: 168))
        XCTAssertNil(ArtworkPresentation.thumbnailSize(for: CGSize(width: 500, height: 500), pixelLength: nil))
    }

    func testRowArtworkDecodesAtTheDisplayedSizeNotTheFullCover() async throws {
        let cover = try makeCover()
        let presentation = ArtworkPresentation()

        await presentation.load(pixelLength: 168) { cover }
        XCTAssertLessThanOrEqual(try pixelWidth(presentation), 170, "A 56-point row at 3x needs 168 pixels, not 500")

        // A larger tile of the same cover decodes again, sharper.
        await presentation.load(pixelLength: 400) { cover }
        let sharper = try XCTUnwrap(presentation.artwork)
        XCTAssertGreaterThanOrEqual(try pixelWidth(presentation), 399)

        // A smaller one keeps the sharper image without decoding.
        await presentation.load(pixelLength: 100) { cover }
        XCTAssertEqual(presentation.artwork?.id, sharper.id)

        await presentation.load { cover }
        XCTAssertEqual(try pixelWidth(presentation), 500, "No pixel length decodes the full cover")
    }
}
