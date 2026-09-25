import Foundation
import SwiftData

/// Provenance is saved in the same transaction as the fields it describes.
/// Existing library values without provenance are never treated as disposable downloads.
@Model
final class MetadataEnrichmentState {
    var key: String
    var providerIDs: [String: String] = [:]
    var writtenValues: [String: String] = [:]
    var sources: [String: String] = [:]
    var sourceURLs: [String: String] = [:]
    var rejectedIDs: [String] = []
    var acceptedAt: Date?

    init(key: String) { self.key = key }
}
