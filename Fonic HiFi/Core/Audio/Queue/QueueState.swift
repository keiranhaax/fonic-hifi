//
//  QueueState.swift
//  Fonic HiFi
//
//  Created by Claude on 5/27/25.
//

import Foundation
import OSLog

/// Immutable snapshot of the audio queue state
public struct QueueState: Sendable, Equatable {
    // MARK: - Properties

    /// All tracks in the queue
    public let tracks: [AudioTrack]

    /// Canonical queue order before shuffle is applied
    public let originalTracks: [AudioTrack]?

    /// Current playing index
    public let currentIndex: Int?

    /// Current track being played
    public let currentTrack: AudioTrack?

    /// Shuffle mode setting
    public let shuffleMode: QueueShuffleMode

    /// Repeat mode setting
    public let repeatMode: QueueRepeatMode

    /// Whether there is a next track available
    public let hasNext: Bool

    /// Whether there is a previous track available
    public let hasPrevious: Bool

    /// Playback history
    public let history: [AudioTrack]

    /// Current shuffle sequence (if shuffled)
    public let shuffleSequence: [Int]?

    /// Timestamp when this state was created
    public let timestamp: Date

    /// Last playback position in seconds (for resume functionality)
    public let lastPlaybackPosition: TimeInterval

    // MARK: - Computed Properties

    /// Whether the queue is empty
    public var isEmpty: Bool {
        tracks.isEmpty
    }

    /// Number of tracks in the queue
    public var count: Int {
        tracks.count
    }

    /// Whether shuffle is currently active
    public var isShuffled: Bool {
        shuffleMode.isActive
    }

    /// Whether repeat is currently active
    public var isRepeating: Bool {
        repeatMode.isInfinite
    }

    /// Remaining tracks in queue after current
    public var remainingTracks: [AudioTrack] {
        guard let currentIndex else { return tracks }
        guard currentIndex < tracks.count - 1 else { return [] }
        return Array(tracks[(currentIndex + 1)...])
    }

    /// Number of remaining tracks
    public var remainingCount: Int {
        remainingTracks.count
    }

    /// Total duration of all tracks in queue
    public var totalDuration: TimeInterval {
        tracks.reduce(0) { $0 + $1.duration }
    }

    /// Duration of remaining tracks (including current if playing)
    public var remainingDuration: TimeInterval {
        guard let currentIndex else { return totalDuration }
        let remaining = tracks[currentIndex...]
        return remaining.reduce(0) { $0 + $1.duration }
    }

    /// Position in queue (1-based for display)
    public var position: Int? {
        guard let currentIndex else { return nil }
        return currentIndex + 1
    }

    /// Progress through queue (0.0 to 1.0)
    public var progress: Double {
        guard !tracks.isEmpty, let currentIndex else { return 0.0 }
        return Double(currentIndex) / Double(tracks.count)
    }

    // MARK: - Initialization

    public init(
        tracks: [AudioTrack] = [],
        originalTracks: [AudioTrack]? = nil,
        currentIndex: Int? = nil,
        shuffleMode: QueueShuffleMode = .off,
        repeatMode: QueueRepeatMode = .none,
        hasNext: Bool = false,
        hasPrevious: Bool = false,
        history: [AudioTrack] = [],
        shuffleSequence: [Int]? = nil,
        timestamp: Date = Date(),
        lastPlaybackPosition: TimeInterval = 0,
    ) {
        self.tracks = tracks
        self.originalTracks = originalTracks
        self.currentIndex = currentIndex
        currentTrack = currentIndex.flatMap { index in
            index >= 0 && index < tracks.count ? tracks[index] : nil
        }
        self.shuffleMode = shuffleMode
        self.repeatMode = repeatMode
        self.hasNext = hasNext
        self.hasPrevious = hasPrevious
        self.history = history
        self.shuffleSequence = shuffleSequence
        self.timestamp = timestamp
        self.lastPlaybackPosition = lastPlaybackPosition
    }

    // MARK: - Track Access

    /// Get track at specific index safely
    /// - Parameter index: Index to retrieve
    /// - Returns: Track at index, nil if invalid
    public func track(at index: Int) -> AudioTrack? {
        guard index >= 0, index < tracks.count else { return nil }
        return tracks[index]
    }

    /// Find the index of a queue entry
    /// - Parameter track: Entry to find
    /// - Returns: Index of the entry, nil if not found
    public func index(of track: AudioTrack) -> Int? {
        tracks.firstIndex { $0.entryID == track.entryID }
    }

    /// Get tracks in shuffle order (if shuffled)
    public var shuffledTracks: [AudioTrack] {
        guard let shuffleSequence else { return tracks }
        return shuffleSequence.compactMap { index in
            track(at: index)
        }
    }

    /// Whether an explicit Next has an entry to move to. `hasNext` follows
    /// natural completion, which stays on the track under repeat-one; an
    /// explicit skip escapes repeat-one, so on the last track it has nowhere
    /// to go and would end playback instead.
    public var hasManualNext: Bool {
        repeatMode.manualNavigationMode.nextIndex(from: currentIndex, queueCount: tracks.count) != nil
    }

    /// Get the next track that would play
    public var nextTrack: AudioTrack? {
        guard hasNext else { return nil }
        let nextIndex = repeatMode.nextIndex(
            from: currentIndex,
            queueCount: tracks.count,
        )
        return nextIndex.flatMap { track(at: $0) }
    }

    /// Get the previous track that would play
    public var previousTrack: AudioTrack? {
        guard hasPrevious else { return nil }
        let previousIndex = repeatMode.previousIndex(
            from: currentIndex,
            queueCount: tracks.count,
        )
        return previousIndex.flatMap { track(at: $0) }
    }

    // MARK: - Queue Information

    /// Get formatted string for queue position
    public var positionText: String {
        guard let position else { return "-- of \(count)" }
        return "\(position) of \(count)"
    }

    /// Get formatted string for remaining tracks
    public var remainingText: String {
        let remaining = remainingCount
        if remaining == 0 {
            return "Last track"
        } else if remaining == 1 {
            return "1 track remaining"
        } else {
            return "\(remaining) tracks remaining"
        }
    }

    /// Get formatted string for total duration
    public var durationText: String {
        formatDuration(totalDuration)
    }

    /// Get formatted string for remaining duration
    public var remainingDurationText: String {
        formatDuration(remainingDuration)
    }

    // MARK: - Helper Methods

    private func formatDuration(_ duration: TimeInterval) -> String {
        let hours = Int(duration) / 3600
        let minutes = Int(duration) % 3600 / 60
        let seconds = Int(duration) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }

    // MARK: - Equatable

    public static func == (lhs: QueueState, rhs: QueueState) -> Bool {
        lhs.tracks.map(\.entryID) == rhs.tracks.map(\.entryID) &&
            lhs.originalTracks?.map(\.entryID) == rhs.originalTracks?.map(\.entryID) &&
            lhs.currentIndex == rhs.currentIndex &&
            lhs.shuffleMode == rhs.shuffleMode &&
            lhs.repeatMode == rhs.repeatMode &&
            lhs.hasNext == rhs.hasNext &&
            lhs.hasPrevious == rhs.hasPrevious &&
            lhs.history.map(\.id) == rhs.history.map(\.id) &&
            lhs.shuffleSequence == rhs.shuffleSequence &&
            abs(lhs.lastPlaybackPosition - rhs.lastPlaybackPosition) < 0.001
    }
}

// MARK: - Persistence

/// The queue is stored as three UserDefaults records:
/// - body, under the key older versions stored the whole queue in: entries,
///   the canonical order as indices into them, the modes, and the selection
///   and position as of the body write;
/// - history, bounded by the history size;
/// - cursor: the selection and playback position, a few bytes.
///
/// The body grows with the queue and is written only when it changed, so
/// navigation and position saves write the cursor (and history) alone.
/// Payloads from before the split decode from the body key.
extension QueueState {
    private static let logger = Log.logger(.audioQueueState)
    static let bodyPersistenceKey = "com.fonichifi.queue.state"
    static let historyPersistenceKey = "com.fonichifi.queue.history"
    static let cursorPersistenceKey = "com.fonichifi.queue.cursor"

    /// Writes every record to the supplied defaults store.
    func save(to defaults: UserDefaults = .standard) throws {
        try save(to: defaults, parts: .all)
    }

    /// Writes the named records. Everything is encoded before anything is
    /// stored, so a failed encode leaves the stored records as they were.
    func save(to defaults: UserDefaults, parts: QueuePersistenceParts) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var records: [(key: String, data: Data)] = []
        if parts.contains(.history) {
            records.append((Self.historyPersistenceKey, try encoder.encode(history)))
        }
        if parts.contains(.body) {
            records.append((Self.bodyPersistenceKey, try encoder.encode(PersistedQueueBody(state: self))))
        }
        if parts.contains(.cursor) {
            records.append((Self.cursorPersistenceKey, try encoder.encode(PersistedQueueCursor(state: self))))
        }
        for record in records {
            defaults.set(record.data, forKey: record.key)
        }
    }

    /// Loads the stored queue from the supplied defaults store.
    /// - Returns: Saved queue state, or nil if not found or invalid
    static func load(from defaults: UserDefaults = .standard) -> QueueState? {
        guard let bodyData = defaults.data(forKey: bodyPersistenceKey) else {
            return nil
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let body: PersistedQueueBody
        do {
            body = try decoder.decode(PersistedQueueBody.self, from: bodyData)
        } catch {
            logger.error(
                "Failed to decode queue state: \(error.localizedDescription, privacy: .private)",
            )
            return nil
        }

        let tracks = body.tracks
        var currentIndex = body.currentIndex.flatMap { tracks.indices.contains($0) ? $0 : nil }
        var lastPlaybackPosition = body.lastPlaybackPosition
        if let cursorData = defaults.data(forKey: cursorPersistenceKey),
           let cursor = try? decoder.decode(PersistedQueueCursor.self, from: cursorData),
           let selection = cursor.selection(in: tracks) {
            currentIndex = selection.currentIndex
            lastPlaybackPosition = selection.lastPlaybackPosition
        }
        let history = defaults.data(forKey: historyPersistenceKey)
            .flatMap { try? decoder.decode([AudioTrack].self, from: $0) }
            ?? body.legacyHistory
            ?? []

        return QueueState(
            tracks: tracks,
            originalTracks: body.canonicalEntries(),
            currentIndex: currentIndex,
            shuffleMode: body.shuffleMode,
            repeatMode: body.repeatMode,
            history: history,
            timestamp: body.timestamp,
            lastPlaybackPosition: lastPlaybackPosition
        )
    }

    /// Clear saved queue state
    static func clear(from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: bodyPersistenceKey)
        defaults.removeObject(forKey: historyPersistenceKey)
        defaults.removeObject(forKey: cursorPersistenceKey)
    }

    /// The restorable part of a stored queue: entries whose file is missing
    /// are dropped and managed media is rebased into the current container.
    /// This is the only place the queue checks files; saves do not.
    func validatedForRestore(
        fileManager: FileManager = .default,
        documentsDirectory: URL? = nil
    ) -> QueueState {
        // Imported media lives below Documents/Music. Resolve that stable suffix
        // against the current container before deciding that a track is missing.
        let validTracks = tracks.compactMap { track in
            track.resolvingManagedURL(
                fileManager: fileManager,
                documentsDirectory: documentsDirectory
            )
        }
        // The canonical order holds the same entries, so it reuses their
        // resolution instead of checking each file again.
        let validTracksByEntryID = Dictionary(
            validTracks.map { ($0.entryID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let validOriginalTracks = originalTracks?.compactMap { validTracksByEntryID[$0.entryID] }

        // Adjust current index if needed
        let validCurrentIndex: Int? = if let currentTrack,
                                         let newIndex = validTracks.firstIndex(where: { $0.entryID == currentTrack.entryID }) {
            newIndex
        } else {
            nil
        }

        // Adjust shuffle sequence if needed
        let validShuffleSequence: [Int]? = if let shuffleSequence {
            shuffleSequence.filter { $0 < validTracks.count }
        } else {
            nil
        }

        let hasNext = { () -> Bool in
            guard let index = validCurrentIndex else { return false }
            return index < validTracks.count - 1
        }()

        let hasPrevious = { () -> Bool in
            guard let index = validCurrentIndex else { return false }
            return index > 0
        }()

        return QueueState(
            tracks: validTracks,
            originalTracks: validOriginalTracks,
            currentIndex: validCurrentIndex,
            shuffleMode: shuffleMode,
            repeatMode: repeatMode,
            hasNext: hasNext,
            hasPrevious: hasPrevious,
            history: history.compactMap { track in
                track.resolvingManagedURL(
                    fileManager: fileManager,
                    documentsDirectory: documentsDirectory
                )
            },
            shuffleSequence: validShuffleSequence,
            timestamp: Date(),
            lastPlaybackPosition: lastPlaybackPosition
        )
    }
}

/// The body record. It also reads payloads stored before the queue was split
/// into records, which held the canonical order as full records
/// (`originalTracks`), the history, and keys that are now ignored
/// (`hasNext`, `hasPrevious`, `shuffleSequence`).
private struct PersistedQueueBody: Codable {
    let tracks: [AudioTrack]
    /// The canonical order as indices into `tracks`; absent while it equals
    /// `tracks`, which it does whenever shuffle is off.
    let canonicalOrder: [Int]?
    let shuffleMode: QueueShuffleMode
    let repeatMode: QueueRepeatMode
    let currentIndex: Int?
    let lastPlaybackPosition: TimeInterval
    let timestamp: Date
    let legacyOriginalTracks: [AudioTrack]?
    let legacyHistory: [AudioTrack]?

    private enum CodingKeys: String, CodingKey {
        case tracks
        case canonicalOrder
        case shuffleMode
        case repeatMode
        case currentIndex
        case lastPlaybackPosition
        case timestamp
        case legacyOriginalTracks = "originalTracks"
        case legacyHistory = "history"
    }

    init(state: QueueState) {
        tracks = state.tracks
        canonicalOrder = Self.canonicalOrder(of: state.originalTracks, in: state.tracks)
        shuffleMode = state.shuffleMode
        repeatMode = state.repeatMode
        currentIndex = state.currentIndex
        lastPlaybackPosition = state.lastPlaybackPosition
        timestamp = state.timestamp
        legacyOriginalTracks = nil
        legacyHistory = nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tracks = try container.decode([AudioTrack].self, forKey: .tracks)
        canonicalOrder = try container.decodeIfPresent([Int].self, forKey: .canonicalOrder)
        shuffleMode = try container.decodeIfPresent(QueueShuffleMode.self, forKey: .shuffleMode) ?? .off
        repeatMode = try container.decodeIfPresent(QueueRepeatMode.self, forKey: .repeatMode) ?? .none
        currentIndex = try container.decodeIfPresent(Int.self, forKey: .currentIndex)
        lastPlaybackPosition = try container.decodeIfPresent(TimeInterval.self, forKey: .lastPlaybackPosition) ?? 0
        timestamp = try container.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        legacyOriginalTracks = try container.decodeIfPresent([AudioTrack].self, forKey: .legacyOriginalTracks)
        legacyHistory = try container.decodeIfPresent([AudioTrack].self, forKey: .legacyHistory)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tracks, forKey: .tracks)
        try container.encodeIfPresent(canonicalOrder, forKey: .canonicalOrder)
        try container.encode(shuffleMode, forKey: .shuffleMode)
        try container.encode(repeatMode, forKey: .repeatMode)
        try container.encodeIfPresent(currentIndex, forKey: .currentIndex)
        try container.encode(lastPlaybackPosition, forKey: .lastPlaybackPosition)
        try container.encode(timestamp, forKey: .timestamp)
    }

    /// The canonical order as entries of `tracks`, or nil when it is the
    /// traversal order.
    func canonicalEntries() -> [AudioTrack]? {
        if let canonicalOrder {
            let records = canonicalOrder.compactMap { tracks.indices.contains($0) ? tracks[$0] : nil }
            return Self.canonicalEntries(records, of: tracks)
        }
        return legacyOriginalTracks.map { Self.canonicalEntries($0, of: tracks) }
    }

    private static func canonicalOrder(of original: [AudioTrack]?, in tracks: [AudioTrack]) -> [Int]? {
        guard let original, original.map(\.entryID) != tracks.map(\.entryID) else { return nil }
        let traversalIndexByEntryID = Dictionary(
            tracks.enumerated().map { ($1.entryID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return original.compactMap { traversalIndexByEntryID[$0.entryID] }
    }

    /// The canonical order as entries of `tracks`. Payloads stored before
    /// entries had their own identity mint separate entry IDs for each list,
    /// so their canonical records are paired with traversal entries of the
    /// same track, in order. Traversal entries left unpaired keep their
    /// order at the end, so the canonical order holds every queued entry.
    private static func canonicalEntries(_ canonical: [AudioTrack], of tracks: [AudioTrack]) -> [AudioTrack] {
        var traversalIndicesByTrackID: [UUID: [Int]] = [:]
        for (index, track) in tracks.enumerated() {
            traversalIndicesByTrackID[track.id, default: []].append(index)
        }
        let traversalIndexByEntryID = Dictionary(
            tracks.enumerated().map { ($1.entryID, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var paired = Set<Int>()
        var nextPairing: [UUID: Int] = [:]
        var entries: [AudioTrack] = []
        entries.reserveCapacity(tracks.count)
        for record in canonical {
            if let index = traversalIndexByEntryID[record.entryID], paired.insert(index).inserted {
                entries.append(tracks[index])
                continue
            }
            guard let candidates = traversalIndicesByTrackID[record.id] else { continue }
            var position = nextPairing[record.id, default: 0]
            while position < candidates.count, paired.contains(candidates[position]) {
                position += 1
            }
            nextPairing[record.id] = position + 1
            guard position < candidates.count else { continue }
            paired.insert(candidates[position])
            entries.append(tracks[candidates[position]])
        }
        for (index, track) in tracks.enumerated() where !paired.contains(index) {
            entries.append(track)
        }
        return entries
    }
}

/// The cursor record: which entry is selected and where playback was.
private struct PersistedQueueCursor: Codable {
    let currentEntryID: UUID?
    let currentIndex: Int?
    let lastPlaybackPosition: TimeInterval

    init(state: QueueState) {
        currentEntryID = state.currentTrack?.entryID
        currentIndex = state.currentIndex
        lastPlaybackPosition = state.lastPlaybackPosition
    }

    /// The selection this cursor names in `tracks`, or nil when it names an
    /// entry the body does not hold (the two records were not written
    /// together), in which case the body's own selection applies.
    func selection(in tracks: [AudioTrack]) -> (currentIndex: Int?, lastPlaybackPosition: TimeInterval)? {
        guard let currentEntryID else {
            return (nil, lastPlaybackPosition)
        }
        if let currentIndex, tracks.indices.contains(currentIndex), tracks[currentIndex].entryID == currentEntryID {
            return (currentIndex, lastPlaybackPosition)
        }
        guard let index = tracks.firstIndex(where: { $0.entryID == currentEntryID }) else { return nil }
        return (index, lastPlaybackPosition)
    }
}

private extension LegacyTrack {
    func resolvingManagedURL(
        fileManager: FileManager,
        documentsDirectory: URL?
    ) -> LegacyTrack? {
        guard let resolvedURL = ManagedMediaURLResolver.resolveAvailableURL(
            url,
            fileManager: fileManager,
            documentsDirectory: documentsDirectory
        ) else {
            return nil
        }

        guard resolvedURL != url else { return self }
        return replacingURL(resolvedURL)
    }
}

// MARK: - Debug Description

extension QueueState: CustomDebugStringConvertible {
    public var debugDescription: String {
        let currentTrackTitle = currentTrack?.title ?? "None"
        let shuffleStatus = shuffleMode.isActive ? "On (\(shuffleMode.shortDescription))" : "Off"
        let repeatStatus = repeatMode.isInfinite ? "On (\(repeatMode.shortDescription))" : "Off"

        return """
        QueueState(
          tracks: \(count),
          current: \(currentIndex?.description ?? "nil") ("\(currentTrackTitle)"),
          shuffle: \(shuffleStatus),
          repeat: \(repeatStatus),
          hasNext: \(hasNext),
          hasPrevious: \(hasPrevious),
          history: \(history.count)
        )
        """
    }
}
