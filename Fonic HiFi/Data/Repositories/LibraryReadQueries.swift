import Foundation
import SwiftData

extension ModelContext {
    func uniqueLibraryGenres() throws -> [String] {
        try Task.checkCancellation()
        var descriptor = FetchDescriptor<Track>()
        descriptor.propertiesToFetch = [\Track.genre]
        var genres = Set<String>()
        try enumerate(descriptor, batchSize: 500) { track in
            try Task.checkCancellation()
            if let genre = track.genre, !genre.isEmpty { genres.insert(genre) }
        }
        return genres.sorted()
    }
}
