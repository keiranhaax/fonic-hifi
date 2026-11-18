//
//  TrackProtocol.swift
//  Fonic HiFi
//
//  Created by Keiran on 5/27/25.
//  Updated by Claude on 5/28/25.
//

import Foundation

/// Track interface for audio engine compatibility
/// This provides a compatible interface for the existing audio engine code
/// while the full SwiftData Track model is defined in Data/Models/Track.swift
public protocol TrackProtocol: Identifiable {
    var id: UUID { get }
    var title: String { get }
    var artist: String { get }
    var album: String { get }
    var url: URL { get }
    var duration: TimeInterval { get }
    var audioFormat: String { get }
    var replayGainTrack: Float? { get set }
    var replayGainAlbum: Float? { get set }
    var isFavorite: Bool { get }
    var isAvailable: Bool { get }
}

public extension TrackProtocol {
    var isFavorite: Bool { false }
    var isAvailable: Bool { true }
}

/// Legacy Track struct for backward compatibility
/// Use the SwiftData Track model for new code
public struct LegacyTrack: TrackProtocol, Codable, Sendable {
    /// The library track this entry plays.
    public let id: UUID
    /// Identity of this queue entry. A track queued twice has two entries
    /// with the same `id`, so navigation, selection, and list identity use
    /// `entryID` to tell them apart. Every new value mints one, and entries
    /// stored before entries had their own identity decode with a fresh one.
    public private(set) var entryID: UUID
    public let title: String
    public let artist: String
    public let album: String
    public private(set) var url: URL
    public let duration: TimeInterval
    public let audioFormat: String
    public var replayGainTrack: Float?
    public var replayGainAlbum: Float?
    public var isFavorite: Bool
    public var isAvailable: Bool
    /// Album position when the library knows it, so consecutive album tracks
    /// stay gapless under smart transitions. Absent in older stored queues.
    public var trackNumber: Int?
    public var discNumber: Int?
    /// Source format from the library, so a track reached through the queue
    /// reports what it is rather than a default. Absent in older stored
    /// queues and in entries built without library metadata.
    public var sampleRate: Double?
    public var bitDepth: Int?
    public var channels: Int?
    public var isLossless: Bool?

    private enum CodingKeys: String, CodingKey {
        case id
        case entryID
        case title
        case artist
        case album
        case url
        case duration
        case audioFormat
        case replayGainTrack
        case replayGainAlbum
        case isFavorite
        case isAvailable
        case trackNumber
        case discNumber
        case sampleRate
        case bitDepth
        case channels
        case isLossless
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        entryID = try container.decodeIfPresent(UUID.self, forKey: .entryID) ?? UUID()
        title = try container.decode(String.self, forKey: .title)
        artist = try container.decode(String.self, forKey: .artist)
        album = try container.decode(String.self, forKey: .album)
        url = try container.decode(URL.self, forKey: .url)
        duration = try container.decode(TimeInterval.self, forKey: .duration)
        audioFormat = try container.decode(String.self, forKey: .audioFormat)
        replayGainTrack = try container.decodeIfPresent(Float.self, forKey: .replayGainTrack)
        replayGainAlbum = try container.decodeIfPresent(Float.self, forKey: .replayGainAlbum)
        isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        isAvailable = try container.decodeIfPresent(Bool.self, forKey: .isAvailable) ?? true
        trackNumber = try container.decodeIfPresent(Int.self, forKey: .trackNumber)
        discNumber = try container.decodeIfPresent(Int.self, forKey: .discNumber)
        sampleRate = try container.decodeIfPresent(Double.self, forKey: .sampleRate)
        bitDepth = try container.decodeIfPresent(Int.self, forKey: .bitDepth)
        channels = try container.decodeIfPresent(Int.self, forKey: .channels)
        isLossless = try container.decodeIfPresent(Bool.self, forKey: .isLossless)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(entryID, forKey: .entryID)
        try container.encode(title, forKey: .title)
        try container.encode(artist, forKey: .artist)
        try container.encode(album, forKey: .album)
        try container.encode(url, forKey: .url)
        try container.encode(duration, forKey: .duration)
        try container.encode(audioFormat, forKey: .audioFormat)
        try container.encodeIfPresent(replayGainTrack, forKey: .replayGainTrack)
        try container.encodeIfPresent(replayGainAlbum, forKey: .replayGainAlbum)
        try container.encode(isFavorite, forKey: .isFavorite)
        try container.encode(isAvailable, forKey: .isAvailable)
        try container.encodeIfPresent(trackNumber, forKey: .trackNumber)
        try container.encodeIfPresent(discNumber, forKey: .discNumber)
        try container.encodeIfPresent(sampleRate, forKey: .sampleRate)
        try container.encodeIfPresent(bitDepth, forKey: .bitDepth)
        try container.encodeIfPresent(channels, forKey: .channels)
        try container.encodeIfPresent(isLossless, forKey: .isLossless)
    }

    /// Legacy format property for existing code
    public var format: AudioFormat {
        AudioFormat(rawValue: audioFormat) ?? .unknown
    }

    /// The same entry playing the file at `url`, for example after the app
    /// container moved. Every other field, including `entryID`, is kept.
    public func replacingURL(_ url: URL) -> LegacyTrack {
        var entry = self
        entry.url = url
        return entry
    }

    /// The same track as a separate queue entry.
    func asNewEntry() -> LegacyTrack {
        var entry = self
        entry.entryID = UUID()
        return entry
    }

    public init(
        id: UUID = UUID(),
        title: String,
        artist: String = "Unknown Artist",
        album: String = "Unknown Album",
        url: URL,
        duration: TimeInterval,
        format: AudioFormat,
    ) {
        self.id = id
        entryID = UUID()
        self.title = title
        self.artist = artist
        self.album = album
        self.url = url
        self.duration = duration
        audioFormat = format.rawValue
        replayGainTrack = nil
        replayGainAlbum = nil
        isFavorite = false
        isAvailable = true
        trackNumber = nil
        discNumber = nil
        sampleRate = nil
        bitDepth = nil
        channels = nil
        isLossless = nil
    }

    public init(
        id: UUID = UUID(),
        title: String,
        artist: String = "Unknown Artist",
        album: String = "Unknown Album",
        url: URL,
        duration: TimeInterval,
        audioFormat: String,
    ) {
        self.id = id
        entryID = UUID()
        self.title = title
        self.artist = artist
        self.album = album
        self.url = url
        self.duration = duration
        self.audioFormat = audioFormat
        replayGainTrack = nil
        replayGainAlbum = nil
        isFavorite = false
        isAvailable = true
        trackNumber = nil
        discNumber = nil
        sampleRate = nil
        bitDepth = nil
        channels = nil
        isLossless = nil
    }
}

/// Convenience typealias for existing code
public typealias AudioTrack = LegacyTrack
