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
    }

    @Published private(set) var artwork: Artwork?
    private var requestID = UUID()

    func load(_ fetch: () async -> Data?) async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        requestID = request
        let data = await fetch()
        guard !Task.isCancelled, request == requestID else { return }
        guard data != artwork?.data else { return }

        guard let data, let image = UIImage(data: data) else {
            artwork = nil
            return
        }
        let preparedImage = await image.byPreparingForDisplay() ?? image
        guard !Task.isCancelled, request == requestID else { return }
        artwork = Artwork(image: preparedImage, data: data)
    }
}
