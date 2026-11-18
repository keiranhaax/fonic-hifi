//
//  Album.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import Foundation
import SwiftData

/// Album model representing a collection of tracks released together
@Model
public final class Album {
    // MARK: - Identity

    /// Unique identifier for the album
    public var id: UUID

    /// Album title
    public var title: String

    /// Sort title (for alphabetical ordering)
    public var sortTitle: String

    /// Album artist (may be different from individual track artists)
    public var albumArtist: String

    /// Sort artist name
    public var sortArtist: String

    // MARK: - Release Information

    /// Release year
    public var year: Int?

    /// Specific release date
    public var releaseDate: Date?

    /// Original release date (for reissues)
    public var originalReleaseDate: Date?

    /// Record label
    public var label: String?

    /// Catalog number
    public var catalogNumber: String?

    /// Barcode/UPC
    public var barcode: String?

    /// Country of release
    public var releaseCountry: String?

    /// Release type (album, EP, single, compilation, etc.)
    public var releaseType: AlbumType

    // MARK: - Musical Information

    /// Primary genre
    public var primaryGenre: String?

    /// All genres associated with this album
    public var genres: [String]

    /// Album producer(s)
    public var producer: String?

    /// Recording studio
    public var studio: String?

    /// Copyright information
    public var copyright: String?

    /// Album notes or description
    public var notes: String?

    // MARK: - Physical Information

    /// Total number of discs
    public var totalDiscs: Int

    /// Total number of tracks across all discs
    public var totalTracks: Int

    /// Whether this is a compilation album
    public var isCompilation: Bool

    /// Whether this is a soundtrack
    public var isSoundtrack: Bool

    // MARK: - Artwork

    /// Album artwork
    public var artwork: Data?

    /// URL to album artwork (if stored externally)
    public var artworkUrl: URL?

    /// Whether artwork is embedded in track files
    public var hasEmbeddedArtwork: Bool

    // MARK: - Technical Information

    /// Primary audio format of tracks on this album
    public var primaryAudioFormat: String?

    /// Whether the album contains lossless tracks
    public var hasLosslessTracks: Bool

    /// Whether the album contains hi-res tracks
    public var hasHiResTracks: Bool

    /// Whether the album supports gapless playback
    public var supportsGapless: Bool

    // MARK: - Relationships

    /// Tracks belonging to this album
    @Relationship(deleteRule: .nullify, inverse: \Track.albumRelation)
    public var tracks: [Track] = []

    /// Primary artist relationship
    @Relationship(deleteRule: .nullify, inverse: \Artist.albums)
    public var artistRelation: Artist?

    // MARK: - User Data

    /// User rating (1-5 stars)
    public var rating: Int?

    /// Whether the album is marked as favorite
    public var isFavorite: Bool

    /// Number of times the album has been played (complete plays)
    public var playCount: Int

    /// Date last played
    public var lastPlayed: Date?

    /// User-defined tags
    public var userTags: [String]

    /// Date added to library
    public var dateAdded: Date

    // MARK: - Computed Properties

    /// Total duration of all tracks on the album
    public var totalDuration: TimeInterval {
        tracks.reduce(0) { $0 + $1.duration }
    }

    /// Total file size of the album
    public var totalFileSize: Int64 {
        tracks.reduce(0) { $0 + $1.fileSize }
    }

    /// Number of tracks currently in the library for this album
    public var trackCount: Int {
        tracks.count
    }

    /// Whether the album is complete (all tracks present)
    public var isComplete: Bool {
        trackCount == totalTracks
    }

    /// Quality description based on audio formats
    public var qualityDescription: String {
        if hasHiResTracks {
            "Hi-Res"
        } else if hasLosslessTracks {
            "Lossless"
        } else {
            "Lossy"
        }
    }

    /// Formatted total duration
    public var formattedDuration: String {
        let hours = Int(totalDuration) / 3600
        let minutes = (Int(totalDuration) % 3600) / 60

        if hours > 0 {
            return String(format: "%dh %dm", hours, minutes)
        } else {
            return String(format: "%dm", minutes)
        }
    }

    /// First letter for section indexing
    public var firstLetter: String {
        let effectiveTitle = sortTitle.isEmpty ? title : sortTitle
        return String(effectiveTitle.prefix(1).uppercased())
    }

    // MARK: - Initialization

    public init(
        title: String,
        albumArtist: String,
        year: Int? = nil,
        releaseType: AlbumType = .album,
        totalDiscs: Int = 1,
        totalTracks: Int = 0,
    ) {
        id = UUID()
        self.title = title
        sortTitle = title
        self.albumArtist = albumArtist
        sortArtist = albumArtist
        self.year = year
        self.releaseType = releaseType
        self.totalDiscs = totalDiscs
        self.totalTracks = totalTracks
        isCompilation = false
        isSoundtrack = false
        hasLosslessTracks = false
        hasHiResTracks = false
        supportsGapless = false
        hasEmbeddedArtwork = false
        isFavorite = false
        playCount = 0
        userTags = []
        genres = []
        dateAdded = Date()
    }
}

// MARK: - Album Types

public enum AlbumType: String, CaseIterable, Codable {
    case album = "Album"
    case ep = "EP"
    case single = "Single"
    case compilation = "Compilation"
    case soundtrack = "Soundtrack"
    case liveAlbum = "Live Album"
    case remix = "Remix"
    case bootleg = "Bootleg"
    case unknown = "Unknown"

    public var shortDescription: String {
        switch self {
        case .album: "LP"
        case .ep: "EP"
        case .single: "Single"
        case .compilation: "Comp"
        case .soundtrack: "OST"
        case .liveAlbum: "Live"
        case .remix: "Remix"
        case .bootleg: "Boot"
        case .unknown: "Unknown"
        }
    }
}

// MARK: - Hashable Conformance

extension Album: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    public static func == (lhs: Album, rhs: Album) -> Bool {
        lhs.id == rhs.id
    }
}
