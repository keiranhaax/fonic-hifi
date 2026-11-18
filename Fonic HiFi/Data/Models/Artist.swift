//
//  Artist.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import Foundation
import SwiftData

/// Artist model representing a musical artist or band
@Model
public final class Artist {
    // MARK: - Identity

    /// Unique identifier for the artist
    public var id: UUID

    /// Artist name
    public var name: String

    /// Sort name (for alphabetical ordering)
    public var sortName: String

    // MARK: - Metadata

    /// Artist biography or description
    public var biography: String?

    /// Primary genre associated with the artist
    public var primaryGenre: String?

    /// All genres associated with this artist
    public var genres: [String] = []

    /// Country of origin
    public var country: String?

    /// Formation year (for bands) or birth year (for solo artists)
    public var formationYear: Int?

    /// Whether the artist is currently active
    public var isActive: Bool

    /// External URLs (website, social media, etc.)
    public var externalUrls: [String: String] = [:]

    // MARK: - Artwork

    /// Artist photo or logo
    public var artwork: Data?

    /// URL to artist artwork (if stored externally)
    public var artworkUrl: URL?

    // MARK: - Relationships

    /// Albums by this artist
    @Relationship(deleteRule: .nullify)
    public var albums: [Album] = []

    /// Tracks by this artist
    @Relationship(deleteRule: .nullify, inverse: \Track.artistRelation)
    public var tracks: [Track] = []

    // MARK: - Computed Properties

    /// Number of tracks by this artist (calculated from relationships)
    public var trackCount: Int {
        tracks.count
    }

    /// Number of albums by this artist
    public var albumCount: Int {
        albums.count
    }

    /// Total duration of all tracks by this artist
    public var totalDuration: TimeInterval {
        tracks.reduce(0) { $0 + $1.duration }
    }

    /// First letter for section indexing
    public var firstLetter: String {
        let effectiveName = sortName.isEmpty ? name : sortName
        return String(effectiveName.prefix(1).uppercased())
    }

    // MARK: - Initialization

    public init(
        name: String,
        sortName: String? = nil,
        primaryGenre: String? = nil,
        country: String? = nil,
        formationYear: Int? = nil,
    ) {
        id = UUID()
        self.name = name
        self.sortName = sortName ?? name
        self.primaryGenre = primaryGenre
        self.country = country
        self.formationYear = formationYear
        isActive = true
        genres = []
        externalUrls = [:]
    }
}

// MARK: - Hashable Conformance

extension Artist: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    public static func == (lhs: Artist, rhs: Artist) -> Bool {
        lhs.id == rhs.id
    }
}
