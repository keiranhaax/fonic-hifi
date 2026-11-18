//
//  MetadataExtractionService.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import AVFoundation
import Foundation
import OSLog

/// Service for extracting metadata from audio files into Sendable data structures
public protocol MetadataExtracting: Sendable {
    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata
    /// Reads tags from `url`, usually a staged copy, and takes any value that
    /// falls back to the file system (such as an untagged title) from `source`.
    /// A `detectedFormat` the caller already validated is used instead of
    /// detecting the format again.
    func extractTrackMetadata(
        from url: URL,
        source: ImportedFileSource,
        detectedFormat: AudioFileInfo?
    ) async throws -> TrackMetadata
    func extractMetadata(from urls: [URL], maxConcurrentTasks: Int) async throws -> [TrackMetadata]
}

/// The file a person chose to import. The pipeline reads a staged copy with a
/// generated name, so file-name fallbacks must come from this source instead.
public struct ImportedFileSource: Sendable, Equatable {
    public let url: URL
    /// Folders from the folder the person picked down to the file's parent,
    /// starting with the picked folder; empty for a file picked on its own.
    public let folderNames: [String]

    public init(url: URL, folderNames: [String] = []) {
        self.url = url
        self.folderNames = folderNames
    }
}

/// Values an untagged file falls back to, from its own name and the folders
/// it was picked in: "Artist/Album/CD 2/01 Title.flac" gives artist, album,
/// disc 2, track 1 and the title "Title". Tags always win over these.
struct UntaggedFileNaming: Equatable {
    let title: String
    let trackNumber: Int?
    let discNumber: Int?
    let artist: String?
    let album: String?

    init(source: ImportedFileSource) {
        let parsed = Self.parseFileName(source.url.deletingPathExtension().lastPathComponent)
        var folders = source.folderNames
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var folderDisc: Int?
        if let last = folders.last, let disc = Self.discNumber(fromFolderName: last) {
            folderDisc = disc
            folders.removeLast()
        }
        title = parsed.title
        trackNumber = parsed.track
        discNumber = parsed.disc ?? folderDisc
        album = folders.last
        artist = folders.count >= 2 ? folders[folders.count - 2] : nil
    }

    /// Splits a leading track number from a file name. Only unambiguous forms
    /// count: a zero-padded number ("01 Title"), a number followed by a
    /// separator ("1. Title", "12 - Title", "3_Title"), or disc and track
    /// ("1-03 Title"). "99 Luftballons" and "2001" stay whole.
    static func parseFileName(_ name: String) -> (title: String, track: Int?, disc: Int?) {
        let whole = (name, Int?.none, Int?.none)
        if let match = name.wholeMatch(of: /(\d{1,2})-(\d{2,3})[\s._-]+(.*\S.*)/) {
            return (String(match.3).trimmingCharacters(in: .whitespaces), Int(match.2), Int(match.1))
        }
        if let match = name.wholeMatch(of: /(0\d{1,2})[\s._-]+(.*\S.*)/) {
            return (String(match.2).trimmingCharacters(in: .whitespaces), Int(match.1), nil)
        }
        if let match = name.wholeMatch(of: /(\d{1,3})\s*[._-]\s*(.*\S.*)/) {
            return (String(match.2).trimmingCharacters(in: .whitespaces), Int(match.1), nil)
        }
        return whole
    }

    /// "CD 2", "Disc2", "disk 02": a folder that only names a disc of the album.
    static func discNumber(fromFolderName name: String) -> Int? {
        guard let match = name.wholeMatch(of: /(?i)(?:cd|disc|disk)\s*(\d{1,2})/) else { return nil }
        return Int(match.1)
    }
}

/// Sendable metadata values captured in one pass from an AVAsset.
/// Keeping the snapshot value-only makes metadata loading injectable in tests
/// without sharing AVFoundation objects across concurrency domains.
struct MetadataItemSnapshot: Sendable {
    let commonKey: String?
    let identifier: String?
    let key: String?
    let stringValue: String?
    let dataValue: Data?
    /// The description of an ID3 user text (TXXX) or comment (COMM) frame,
    /// which carries the field name, for example `REPLAYGAIN_TRACK_GAIN`.
    let info: String?

    init(
        commonKey: String?,
        identifier: String?,
        key: String?,
        stringValue: String?,
        dataValue: Data?,
        info: String? = nil
    ) {
        self.commonKey = commonKey
        self.identifier = identifier
        self.key = key
        self.stringValue = stringValue
        self.dataValue = dataValue
        self.info = info
    }
}

struct MetadataAssetSnapshot: Sendable {
    let duration: TimeInterval
    let metadata: [MetadataItemSnapshot]
    let commonMetadata: [MetadataItemSnapshot]
}

enum MetadataDateFormatting {
    static func iso8601(_ date: Date) -> String {
        date.formatted(.iso8601)
    }
}

protocol MetadataAssetLoading: Sendable {
    func load(from url: URL) async throws -> MetadataAssetSnapshot
}

private struct AVAssetMetadataLoader: MetadataAssetLoading {
    func load(from url: URL) async throws -> MetadataAssetSnapshot {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let metadata = try await asset.load(.metadata)
        let commonMetadata = try await asset.load(.commonMetadata)

        return MetadataAssetSnapshot(
            duration: duration.seconds,
            metadata: await Self.snapshots(for: metadata),
            commonMetadata: await Self.snapshots(for: commonMetadata),
        )
    }

    private static func snapshots(for items: [AVMetadataItem]) async -> [MetadataItemSnapshot] {
        var snapshots: [MetadataItemSnapshot] = []
        snapshots.reserveCapacity(items.count)

        for item in items {
            let commonKey = item.commonKey?.rawValue
            let identifier = item.identifier?.rawValue
            let key = (item.key as? String) ?? (item.key as? NSString).map(String.init)
            let info = NativeTagKeys.isDescribedFrame(identifier) ? await Self.loadInfo(from: item) : nil
            let lowerKeys = [key, identifier, info]
                .compactMap { $0?.lowercased() }
            let needsStringValue = commonKey != nil ||
                lowerKeys.contains { $0.contains("replaygain") } ||
                Self.isAlbumArtistIdentifier(identifier) ||
                Self.isRawAlbumArtistKey(key) ||
                NativeTagKeys.field(identifier: identifier, key: key) != nil
            let needsDataValue = commonKey == AVMetadataKey.commonKeyArtwork.rawValue ||
                identifier == AVMetadataIdentifier.iTunesMetadataTrackNumber.rawValue ||
                identifier == AVMetadataIdentifier.iTunesMetadataDiscNumber.rawValue

            let stringValue = needsStringValue ? await Self.loadStringValue(from: item) : nil
            let dataValue = needsDataValue ? await Self.loadDataValue(from: item) : nil
            snapshots.append(MetadataItemSnapshot(
                commonKey: commonKey,
                identifier: identifier,
                key: key,
                stringValue: stringValue,
                dataValue: dataValue,
                info: info,
            ))
        }

        return snapshots
    }

    private static func loadInfo(from item: AVMetadataItem) async -> String? {
        guard let attributes = try? await item.load(.extraAttributes) else { return nil }
        return attributes[.info] as? String
    }

    private static func isAlbumArtistIdentifier(_ identifier: String?) -> Bool {
        guard let identifier else { return false }
        return identifier == AVMetadataIdentifier.id3MetadataBand.rawValue ||
            identifier == AVMetadataIdentifier.iTunesMetadataAlbumArtist.rawValue
    }

    private static func isRawAlbumArtistKey(_ key: String?) -> Bool {
        // Vorbis comments expose this as the literal ALBUMARTIST field. There
        // is no public AVFoundation identifier for the FLAC/Vorbis spelling.
        key?.caseInsensitiveCompare("ALBUMARTIST") == .orderedSame
    }

    private static func loadStringValue(from item: AVMetadataItem) async -> String? {
        guard let value = try? await item.load(.value) else { return nil }
        if let string = value as? String { return string }
        if let string = value as? NSString { return String(string) }
        if let number = value as? NSNumber { return number.stringValue }
        if let date = value as? Date { return MetadataDateFormatting.iso8601(date) }
        return nil
    }

    private static func loadDataValue(from item: AVMetadataItem) async -> Data? {
        try? await item.load(.dataValue)
    }
}

extension MetadataExtracting {
    /// Extractors without file-name fallbacks read the file they are given.
    func extractTrackMetadata(
        from url: URL,
        source _: ImportedFileSource,
        detectedFormat _: AudioFileInfo?
    ) async throws -> TrackMetadata {
        try await extractTrackMetadata(from: url)
    }

    func extractTrackMetadata(from url: URL, source: ImportedFileSource) async throws -> TrackMetadata {
        try await extractTrackMetadata(from: url, source: source, detectedFormat: nil)
    }

    /// Extract metadata with default concurrency based on CPU cores
    func extractMetadata(from urls: [URL]) async throws -> [TrackMetadata] {
        try await extractMetadata(from: urls, maxConcurrentTasks: max(4, ProcessInfo.processInfo.activeProcessorCount))
    }
}

/// Service for extracting metadata from audio files into Sendable data structures
public final class MetadataExtractionService: ObservableObject, Sendable {
    private let logger = Log.logger(.dataMetadataExtraction)

    // MARK: - Properties

    /// Audio format detection service
    private let formatDetectionService: any FormatDetectionService
    private let metadataLoader: any MetadataAssetLoading

    // MARK: - Initialization

    public convenience init(formatDetectionService: any FormatDetectionService) {
        self.init(
            formatDetectionService: formatDetectionService,
            metadataLoader: AVAssetMetadataLoader(),
        )
    }

    init(
        formatDetectionService: any FormatDetectionService,
        metadataLoader: any MetadataAssetLoading,
    ) {
        self.formatDetectionService = formatDetectionService
        self.metadataLoader = metadataLoader
    }

    // MARK: - Public Methods

    /// Extract metadata from an audio file into a Sendable struct
    /// - Parameter url: URL of the audio file
    /// - Returns: TrackMetadata with extracted information
    /// - Throws: MetadataExtractionError if extraction fails
    public func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        try await extractTrackMetadata(from: url, source: ImportedFileSource(url: url), detectedFormat: nil)
    }

    /// Extract metadata from `url`, taking file-name fallbacks from `source`.
    public func extractTrackMetadata(
        from url: URL,
        source: ImportedFileSource,
        detectedFormat: AudioFileInfo?
    ) async throws -> TrackMetadata {
        // Start security-scoped access if needed (returns false for app container files)
        let startedAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if startedAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MetadataExtractionError.fileNotFound(url)
        }

        // Create AVAsset for format fallback. Metadata properties are loaded by
        // the value-only loader below so each property is requested once.
        let asset = AVURLAsset(url: url)

        let metadataSnapshot = try await metadataLoader.load(from: url)
        let durationInSeconds = metadataSnapshot.duration
        guard durationInSeconds.isFinite, durationInSeconds > 0 else {
            throw MetadataExtractionError.invalidFormat(url)
        }

        // Extract audio format information
        let audioFormat = try await extractAudioFormat(from: asset, url: url, detectedFormat: detectedFormat)

        // Parse metadata items
        let allMetadata = metadataSnapshot.commonMetadata + metadataSnapshot.metadata
        let metadataValues = parseMetadata(metadata: allMetadata)

        // Extract replay gain from all metadata (includes ID3v2 TXXX frames)
        let replayGain = extractReplayGain(from: allMetadata)
        let artwork = extractArtwork(from: metadataSnapshot.commonMetadata)

        guard audioFormat.sampleRate.isFinite, audioFormat.sampleRate > 0,
              audioFormat.bitrate >= 0, audioFormat.channels > 0,
              audioFormat.bitDepth > 0
        else {
            throw MetadataExtractionError.invalidFormat(url)
        }

        // Missing tags fall back to the source's file and folder names.
        let naming = UntaggedFileNaming(source: source)
        let trackMetadata = TrackMetadata(
            url: url,
            title: metadataValues.title ?? naming.title,
            artist: metadataValues.artist ?? naming.artist ?? "Unknown Artist",
            album: metadataValues.album ?? naming.album ?? "Unknown Album",
            albumArtist: metadataValues.albumArtist,
            genre: metadataValues.genre,
            year: metadataValues.year,
            trackNumber: metadataValues.trackNumber ?? naming.trackNumber,
            totalTracks: metadataValues.trackCount,
            discNumber: metadataValues.discNumber ?? naming.discNumber,
            totalDiscs: metadataValues.discCount,
            composer: metadataValues.composer,
            conductor: metadataValues.conductor,
            audioFormat: audioFormat.format,
            duration: durationInSeconds,
            sampleRate: audioFormat.sampleRate,
            bitDepth: audioFormat.bitDepth,
            bitrate: audioFormat.bitrate,
            channels: audioFormat.channels,
            isLossless: audioFormat.isLossless,
            artwork: artwork,
            lyrics: metadataValues.lyrics,
            comment: metadataValues.comment,
            replayGainTrack: replayGain.track,
            replayGainAlbum: replayGain.album,
        )

        return trackMetadata
    }

    /// Extract metadata from multiple files with bounded concurrency
    /// - Parameters:
    ///   - urls: Array of file URLs
    ///   - maxConcurrentTasks: Maximum concurrent extractions (scales with CPU cores)
    /// - Returns: Array of TrackMetadata
    public func extractMetadata(
        from urls: [URL],
        maxConcurrentTasks: Int = max(4, ProcessInfo.processInfo.activeProcessorCount)
    ) async throws -> [TrackMetadata] {
        try await withThrowingTaskGroup(of: TrackMetadata?.self) { group in
            var trackMetadata: [TrackMetadata] = []
            var iterator = urls.makeIterator()
            let concurrency = max(1, maxConcurrentTasks)

            // Launch initial batch
            for _ in 0..<concurrency {
                guard let url = iterator.next() else { break }
                group.addTask { [self] in
                    do {
                        return try await self.extractTrackMetadata(from: url)
                    } catch {
                        let filename = url.lastPathComponent
                        let details = error.localizedDescription
                        self.logger.error(
                            """
                            Failed to extract metadata from \(filename, privacy: .private(mask: .hash)):
                            \(details, privacy: .private)
                            """
                        )
                        return nil
                    }
                }
            }

            // Process results and launch more as slots free up
            for try await metadata in group {
                if let metadata {
                    trackMetadata.append(metadata)
                }

                // Launch next task if available
                if let url = iterator.next() {
                    group.addTask { [self] in
                        do {
                            return try await self.extractTrackMetadata(from: url)
                        } catch {
                            let filename = url.lastPathComponent
                            let details = error.localizedDescription
                            self.logger.error(
                                """
                                Failed to extract metadata from \(filename, privacy: .private(mask: .hash)):
                                \(details, privacy: .private)
                                """
                            )
                            return nil
                        }
                    }
                }
            }

            return trackMetadata
        }
    }

    // MARK: - Private Methods

    private func extractAudioFormat(
        from asset: AVAsset,
        url: URL,
        detectedFormat known: AudioFileInfo?
    ) async throws -> AudioFormatInfo {
        // Use the caller's validated result, then our format detection service.
        do {
            let detectedFormat = if let known { known } else { try await formatDetectionService.detectFormat(at: url) }
            return AudioFormatInfo(
                format: detectedFormat.format.rawValue,
                sampleRate: Double(detectedFormat.sampleRate),
                bitDepth: Int(detectedFormat.bitDepth),
                bitrate: Int(detectedFormat.bitrate ?? 0),
                channels: Int(detectedFormat.channels),
                isLossless: detectedFormat.isLossless,
            )
        } catch {
            logger.warning(
                "Format detection failed for \(url.lastPathComponent, privacy: .private(mask: .hash)); using AVAsset fallback: \(error.localizedDescription, privacy: .private)"
            )
        }

        // Fallback to AVAsset track information
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let firstTrack = audioTracks.first else {
            throw MetadataExtractionError.noAudioTrack(url)
        }

        let formatDescriptions = try await firstTrack.load(.formatDescriptions)
        guard let formatDescription = formatDescriptions.first else {
            throw MetadataExtractionError.invalidFormat(url)
        }

        let audioStreamBasicDescription = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)

        let sampleRate = audioStreamBasicDescription?.pointee.mSampleRate ?? 44100.0
        let channels = audioStreamBasicDescription?.pointee.mChannelsPerFrame ?? 2
        let bitsPerChannel = audioStreamBasicDescription?.pointee.mBitsPerChannel ?? 16

        // Estimate bitrate
        let estimatedBitrate = try await firstTrack.load(.estimatedDataRate)

        // Determine format from file extension
        let fileExtension = url.pathExtension.lowercased()
        let format = AudioFormatType.from(fileExtension: fileExtension)

        return AudioFormatInfo(
            format: format.rawValue,
            sampleRate: sampleRate,
            bitDepth: Int(bitsPerChannel),
            bitrate: Int(estimatedBitrate),
            channels: Int(channels),
            isLossless: format.isLossless,
        )
    }

    private func parseMetadata(metadata: [MetadataItemSnapshot]) -> MetadataValues {
        var values = MetadataValues()
        struct AlbumArtistCandidate {
            let value: String
            let rank: Int
        }

        var albumArtistCandidates: [AlbumArtistCandidate] = []
        var fields = CollectedTagFields()

        for item in metadata {
            guard let value = normalizedMetadataString(item.stringValue) else { continue }

            // Prefer typed, container-native values over raw fallback keys. The
            // two typed identifiers are normally emitted by different
            // containers; a stable tie rank keeps injected/mixed snapshots
            // deterministic even when AVFoundation changes item ordering.
            if item.identifier == AVMetadataIdentifier.iTunesMetadataAlbumArtist.rawValue {
                albumArtistCandidates.append(AlbumArtistCandidate(value: value, rank: 10))
                continue
            }

            if item.identifier == AVMetadataIdentifier.id3MetadataBand.rawValue {
                albumArtistCandidates.append(AlbumArtistCandidate(value: value, rank: 20))
                continue
            }

            if item.key?.caseInsensitiveCompare("ALBUMARTIST") == .orderedSame {
                albumArtistCandidates.append(AlbumArtistCandidate(value: value, rank: 30))
                continue
            }

            // ID3 frames, iTunes atoms and Vorbis fields that AVFoundation
            // exposes without a common key.
            if let field = NativeTagKeys.field(identifier: item.identifier, key: item.key) {
                guard !NativeTagKeys.isPlayerNote(item) else { continue }
                fields.append(value, to: field)
                continue
            }

            guard let key = item.commonKey else { continue }

            switch key {
            case "title":
                fields.append(value, to: .title)
            case "artist":
                fields.append(value, to: .artist)
            case "albumName":
                fields.append(value, to: .album)
            case "albumArtist":
                // Common/dead scalar metadata is intentionally ignored. It
                // must never override a typed or raw container-native value.
                break
            case "type": // Genre
                fields.append(value, to: .genre)
            case "creationDate":
                fields.append(value, to: .year)
            case "composer":
                fields.append(value, to: .composer)
            case "conductor":
                fields.append(value, to: .conductor)
            case "description":
                fields.append(value, to: .comment)
            default:
                break
            }
        }

        // Single-valued fields keep their first value. People and genres can
        // repeat (Vorbis comments emit one item per field), so their distinct
        // values are joined in file order instead of keeping only one.
        values.title = fields.first(.title)
        values.artist = fields.joined(.artist)
        values.album = fields.first(.album)
        values.genre = fields.joined(.genre)
        values.year = fields.values(.year).lazy.compactMap { self.extractYear(from: $0) }.first
        values.composer = fields.joined(.composer)
        values.conductor = fields.joined(.conductor)
        values.comment = fields.first(.comment)
        values.lyrics = fields.values(.lyrics).lazy.compactMap(Self.normalizedLyrics).first

        // The best-ranked album artist wins. Several values at that rank are
        // joined in file order, and duplicate entries collapse.
        if let bestRank = albumArtistCandidates.map(\.rank).min() {
            let best = albumArtistCandidates.filter { $0.rank == bestRank }.map(\.value)
            values.albumArtist = CollectedTagFields.joinedDistinct(best)
        }

        // Try to extract track/disc numbers from iTunes-style metadata
        for item in metadata {
            if let identifier = item.identifier {
                switch identifier {
                case AVMetadataIdentifier.iTunesMetadataTrackNumber.rawValue:
                    if let data = item.dataValue {
                        let tuple = parseITunesNumberTuple(data)
                        values.trackNumber = tuple.number
                        values.trackCount = tuple.total
                    }
                case AVMetadataIdentifier.iTunesMetadataDiscNumber.rawValue:
                    if let data = item.dataValue {
                        let tuple = parseITunesNumberTuple(data)
                        values.discNumber = tuple.number
                        values.discCount = tuple.total
                    }
                default:
                    break
                }
            }
        }

        // ID3 TRCK/TPOS and Vorbis TRACKNUMBER/DISCNUMBER hold "3" or "3/12";
        // Vorbis may carry the total in a separate field.
        if let text = fields.first(.trackNumber) {
            let pair = Self.parseNumberPair(text)
            values.trackNumber = values.trackNumber ?? pair.number
            values.trackCount = values.trackCount ?? pair.total
        }
        if values.trackCount == nil {
            values.trackCount = fields.first(.trackTotal).flatMap(Self.parsePositiveNumber)
        }
        if let text = fields.first(.discNumber) {
            let pair = Self.parseNumberPair(text)
            values.discNumber = values.discNumber ?? pair.number
            values.discCount = values.discCount ?? pair.total
        }
        if values.discCount == nil {
            values.discCount = fields.first(.discTotal).flatMap(Self.parsePositiveNumber)
        }

        return values
    }

    /// Parses "3", "03" or "3/12" into a positive number and optional total.
    static func parseNumberPair(_ text: String) -> (number: Int?, total: Int?) {
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let number = parts.first.flatMap { parsePositiveNumber(String($0)) }
        let total = parts.count > 1 ? parsePositiveNumber(String(parts[1])) : nil
        return (number, total)
    }

    static func parsePositiveNumber(_ text: String) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)),
              (1 ... 9_999).contains(value)
        else {
            return nil
        }
        return value
    }

    /// Lyrics keep their inner line breaks with a single line-ending style.
    /// An oversized value is treated as missing rather than stored.
    static func normalizedLyrics(_ value: String) -> String? {
        let lyrics = value
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lyrics.isEmpty, lyrics.utf8.count <= 262_144 else { return nil }
        return lyrics
    }

    private func normalizedMetadataString(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }

    private func extractArtwork(from metadata: [MetadataItemSnapshot]) -> Data? {
        for item in metadata {
            guard item.commonKey == AVMetadataKey.commonKeyArtwork.rawValue,
                  let data = item.dataValue
            else { continue }

            // Compress before returning (thread-safe CoreGraphics)
            return ArtworkCompressor.compress(data)
        }

        return nil
    }

    private func extractYear(from dateString: String) -> Int? {
        // Try to extract year from various date formats
        let yearRegex = try? NSRegularExpression(pattern: "\\b(19|20)\\d{2}\\b")
        let range = NSRange(location: 0, length: dateString.utf16.count)

        if let match = yearRegex?.firstMatch(in: dateString, options: [], range: range),
           let matchRange = Range(match.range, in: dateString) {
            let yearString = String(dateString[matchRange])
            return Int(yearString)
        }

        return nil
    }

    func parseITunesNumberTuple(_ data: Data) -> (number: Int?, total: Int?) {
        (
            number: bigEndianUInt16(in: data, at: 2),
            total: bigEndianUInt16(in: data, at: 4)
        )
    }

    private func loadValue(from item: AVMetadataItem) async -> Any? {
        do {
            return try await item.load(.value)
        } catch {
            return nil
        }
    }

    private func bigEndianUInt16(in data: Data, at offset: Int) -> Int? {
        guard offset >= 0, data.count >= offset + MemoryLayout<UInt16>.size else {
            return nil
        }

        let rawValue = data.withUnsafeBytes { bytes in
            bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
        }
        let value = UInt16(bigEndian: rawValue)
        return value == 0 ? nil : Int(value)
    }

    /// Parses replay gain value from tag string (e.g., "-6.5 dB" -> -6.5)
    public func parseReplayGainValue(_ string: String?) -> Float? {
        guard let string = string else { return nil }

        // Remove "dB" suffix and whitespace
        let cleaned = string
            .replacingOccurrences(of: "dB", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespaces)

        return Float(cleaned)
    }

    /// Extract replay gain tags from all metadata (ID3v2 TXXX, Vorbis comments, etc.)
    func extractReplayGain(from metadata: [AVMetadataItem]) async throws -> (track: Float?, album: Float?) {
        var trackGain: Float?
        var albumGain: Float?

        for item in metadata {
            let key = (item.key as? String) ?? (item.key as? NSString).map(String.init)
            let identifier = item.identifier?.rawValue
            let candidates = [key, identifier].compactMap { $0?.lowercased() }
            guard candidates.contains(where: { $0.contains("replaygain") }) else { continue }
            guard let value = await loadValue(from: item) as? String else { continue }

            if candidates.contains(where: { $0.contains("replaygain_track_gain") }) {
                trackGain = parseReplayGainValue(value)
            } else if candidates.contains(where: { $0.contains("replaygain_album_gain") }) {
                albumGain = parseReplayGainValue(value)
            }
        }

        return (trackGain, albumGain)
    }

    private func extractReplayGain(from metadata: [MetadataItemSnapshot]) -> (track: Float?, album: Float?) {
        var trackGain: Float?
        var albumGain: Float?

        for item in metadata {
            // ID3 stores ReplayGain in TXXX frames, named by the frame's description.
            let candidates = [item.key, item.identifier, item.info].compactMap { $0?.lowercased() }
            guard let value = item.stringValue else { continue }
            if candidates.contains(where: { $0.contains("replaygain_track_gain") }) {
                trackGain = parseReplayGainValue(value)
            } else if candidates.contains(where: { $0.contains("replaygain_album_gain") }) {
                albumGain = parseReplayGainValue(value)
            }
        }

        return (trackGain, albumGain)
    }
}

// MARK: - Supporting Types

/// Tag values a library repair can fill in for a track that is already
/// imported. Every value comes from the file's own tags; none are fallbacks.
public struct EmbeddedTagValues: Sendable, Equatable {
    public var lyrics: String?
    public var trackNumber: Int?
    public var totalTracks: Int?
    public var discNumber: Int?
    public var totalDiscs: Int?
    public var genre: String?
    public var year: Int?
    public var composer: String?
    public var conductor: String?
    public var comment: String?
    public var replayGainTrack: Float?
    public var replayGainAlbum: Float?

    public init(
        lyrics: String? = nil,
        trackNumber: Int? = nil,
        totalTracks: Int? = nil,
        discNumber: Int? = nil,
        totalDiscs: Int? = nil,
        genre: String? = nil,
        year: Int? = nil,
        composer: String? = nil,
        conductor: String? = nil,
        comment: String? = nil,
        replayGainTrack: Float? = nil,
        replayGainAlbum: Float? = nil
    ) {
        self.lyrics = lyrics
        self.trackNumber = trackNumber
        self.totalTracks = totalTracks
        self.discNumber = discNumber
        self.totalDiscs = totalDiscs
        self.genre = genre
        self.year = year
        self.composer = composer
        self.conductor = conductor
        self.comment = comment
        self.replayGainTrack = replayGainTrack
        self.replayGainAlbum = replayGainAlbum
    }

    public var isEmpty: Bool {
        self == EmbeddedTagValues()
    }
}

/// Reads embedded tags from a file already in the library.
protocol EmbeddedTagReading: Sendable {
    func extractEmbeddedTags(from url: URL) async throws -> EmbeddedTagValues
}

extension MetadataExtractionService: EmbeddedTagReading {
    /// Reads only the embedded tags, without format detection or artwork work.
    func extractEmbeddedTags(from url: URL) async throws -> EmbeddedTagValues {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MetadataExtractionError.fileNotFound(url)
        }
        let snapshot = try await metadataLoader.load(from: url)
        let allMetadata = snapshot.commonMetadata + snapshot.metadata
        let values = parseMetadata(metadata: allMetadata)
        let replayGain = extractReplayGain(from: allMetadata)
        return EmbeddedTagValues(
            lyrics: values.lyrics,
            trackNumber: values.trackNumber,
            totalTracks: values.trackCount,
            discNumber: values.discNumber,
            totalDiscs: values.discCount,
            genre: values.genre,
            year: values.year,
            composer: values.composer,
            conductor: values.conductor,
            comment: values.comment,
            replayGainTrack: replayGain.track.flatMap { $0.isFinite ? $0 : nil },
            replayGainAlbum: replayGain.album.flatMap { $0.isFinite ? $0 : nil }
        )
    }
}

/// Fields read from container-native items that have no AVFoundation common key.
private enum NativeTagField: Hashable {
    case title, artist, album, genre, year, composer, conductor, comment, lyrics
    case trackNumber, trackTotal, discNumber, discTotal
}

private enum NativeTagKeys {
    static let identifiers: [String: NativeTagField] = [
        AVMetadataIdentifier.iTunesMetadataUserGenre.rawValue: .genre,
        AVMetadataIdentifier.iTunesMetadataComposer.rawValue: .composer,
        AVMetadataIdentifier.id3MetadataComposer.rawValue: .composer,
        AVMetadataIdentifier.iTunesMetadataConductor.rawValue: .conductor,
        AVMetadataIdentifier.id3MetadataConductor.rawValue: .conductor,
        AVMetadataIdentifier.iTunesMetadataUserComment.rawValue: .comment,
        AVMetadataIdentifier.id3MetadataComments.rawValue: .comment,
        AVMetadataIdentifier.iTunesMetadataReleaseDate.rawValue: .year,
        AVMetadataIdentifier.id3MetadataRecordingTime.rawValue: .year,
        AVMetadataIdentifier.id3MetadataYear.rawValue: .year,
        AVMetadataIdentifier.iTunesMetadataLyrics.rawValue: .lyrics,
        AVMetadataIdentifier.id3MetadataUnsynchronizedLyric.rawValue: .lyrics,
        AVMetadataIdentifier.id3MetadataTrackNumber.rawValue: .trackNumber,
        AVMetadataIdentifier.id3MetadataPartOfASet.rawValue: .discNumber,
    ]

    /// Vorbis comment field names. AVFoundation reports each as the item key.
    static let vorbisFields: [String: NativeTagField] = [
        "GENRE": .genre,
        "COMPOSER": .composer,
        "CONDUCTOR": .conductor,
        "COMMENT": .comment,
        "YEAR": .year,
        "LYRICS": .lyrics,
        "UNSYNCEDLYRICS": .lyrics,
        "UNSYNCED LYRICS": .lyrics,
        "TRACKNUMBER": .trackNumber,
        "TRACKTOTAL": .trackTotal,
        "TOTALTRACKS": .trackTotal,
        "DISCNUMBER": .discNumber,
        "DISCTOTAL": .discTotal,
        "TOTALDISCS": .discTotal,
    ]

    static func field(identifier: String?, key: String?) -> NativeTagField? {
        if let identifier, let field = identifiers[identifier] { return field }
        guard let key else { return nil }
        return vorbisFields[key.uppercased()]
    }

    /// ID3 frames whose description names what the value means.
    static func isDescribedFrame(_ identifier: String?) -> Bool {
        identifier == AVMetadataIdentifier.id3MetadataUserText.rawValue ||
            identifier == AVMetadataIdentifier.id3MetadataComments.rawValue
    }

    /// iTunes writes player data (iTunNORM, iTunSMPB, iTunPGAP) as ID3 comments.
    static func isPlayerNote(_ item: MetadataItemSnapshot) -> Bool {
        guard item.identifier == AVMetadataIdentifier.id3MetadataComments.rawValue,
              let info = item.info
        else {
            return false
        }
        return info.lowercased().hasPrefix("itun")
    }
}

/// Values collected per field in item order, without duplicates.
private struct CollectedTagFields {
    private var storage: [NativeTagField: [String]] = [:]

    mutating func append(_ value: String, to field: NativeTagField) {
        var values = storage[field, default: []]
        guard !values.contains(value) else { return }
        values.append(value)
        storage[field] = values
    }

    func values(_ field: NativeTagField) -> [String] {
        storage[field] ?? []
    }

    func first(_ field: NativeTagField) -> String? {
        storage[field]?.first
    }

    func joined(_ field: NativeTagField) -> String? {
        Self.joinedDistinct(values(field))
    }

    static func joinedDistinct(_ values: [String]) -> String? {
        var distinct: [String] = []
        for value in values where !distinct.contains(value) {
            distinct.append(value)
        }
        return distinct.isEmpty ? nil : distinct.joined(separator: "; ")
    }
}

private struct MetadataValues {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var genre: String?
    var year: Int?
    var trackNumber: Int?
    var trackCount: Int?
    var discNumber: Int?
    var discCount: Int?
    var composer: String?
    var conductor: String?
    var lyrics: String?
    var comment: String?
}

private struct AudioFormatInfo {
    let format: String
    let sampleRate: Double
    let bitDepth: Int
    let bitrate: Int
    let channels: Int
    let isLossless: Bool
}

// MARK: - Error Types

public enum MetadataExtractionError: Error, LocalizedError {
    case fileNotFound(URL)
    case fileNotAccessible(URL)
    case noAudioTrack(URL)
    case invalidFormat(URL)
    case extractionFailed(URL, Error)

    public var errorDescription: String? {
        switch self {
        case let .fileNotFound(url):
            "File not found: \(url.lastPathComponent)"
        case let .fileNotAccessible(url):
            "Cannot access file: \(url.lastPathComponent)"
        case let .noAudioTrack(url):
            "No audio track found in: \(url.lastPathComponent)"
        case let .invalidFormat(url):
            "Invalid audio format: \(url.lastPathComponent)"
        case let .extractionFailed(url, error):
            "Failed to extract metadata from \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }
}

// MARK: - Protocol Conformance

extension MetadataExtractionService: MetadataExtracting {}
