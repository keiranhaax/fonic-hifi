//
//  TrackDataActor+ImportedMetadataRepair.swift
//  Fonic HiFi
//

import Foundation
import OSLog
import SwiftData

extension TrackDataActor {
    /// Restores titles that an earlier import took from its staged copy's name
    /// (`.staging-<UUID>-<name>`) when a file had no title tag. Only titles that
    /// still have that exact form change, so running it again changes nothing
    /// and a title someone edited is left alone. The name is read the way new
    /// imports read it, so "01 Song" gives the title "Song" and fills an empty
    /// track number.
    func repairStagedImportTitles(batchSize: Int = 100) throws -> Int {
        try requireMutationAllowed()
        let prefix = ImportStagingName.prefix
        let descriptor = FetchDescriptor<Track>(
            predicate: #Predicate<Track> { track in
                track.title.starts(with: prefix)
            }
        )

        let tracks: [Track]
        do {
            tracks = try modelContext.fetch(descriptor)
        } catch {
            throw TrackDataError.fetchFailed(error)
        }

        let effectiveBatchSize = max(1, batchSize)
        var repairedCount = 0
        var pendingCount = 0
        do {
            for track in tracks {
                try Task.checkCancellation()
                guard let name = ImportStagingName.sourceName(fromStagedName: track.title) else { continue }
                let parsed = UntaggedFileNaming.parseFileName(name)
                track.title = parsed.title
                if track.trackNumber == nil, let number = parsed.track { track.trackNumber = number }
                if track.discNumber == nil, let disc = parsed.disc { track.discNumber = disc }
                repairedCount += 1
                pendingCount += 1
                if pendingCount >= effectiveBatchSize {
                    try modelContext.save()
                    pendingCount = 0
                }
            }
            if modelContext.hasChanges {
                try modelContext.save()
            }
        } catch {
            modelContext.rollback()
            throw error
        }
        return repairedCount
    }
}

/// A track's place in the embedded-tag backfill: oldest import first, with the
/// identifier breaking ties so the order is total and a stored position is exact.
struct ImportedTagBackfillPosition: Codable, Sendable, Comparable {
    let dateAdded: Date
    let trackID: UUID

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.dateAdded, lhs.trackID.uuidString) < (rhs.dateAdded, rhs.trackID.uuidString)
    }
}

struct ImportedTagBackfillCandidate: Sendable {
    let trackID: UUID
    let url: URL
}

struct ImportedTagBackfillUpdate: Sendable {
    let trackID: UUID
    let tags: EmbeddedTagValues
}

/// The library side of the embedded-tag backfill. `TrackDataActor` is the
/// app's store; the seam lets tests make a write fail.
protocol ImportedTagBackfillStore: Sendable {
    func importedTagBackfillPositions() async throws -> [ImportedTagBackfillPosition]
    func importedTagBackfillCandidates(ids: [UUID]) async throws -> [ImportedTagBackfillCandidate]
    func applyImportedTagBackfill(_ updates: [ImportedTagBackfillUpdate]) async throws -> Int
    func metadataEnrichmentTargets() async throws -> [MetadataEnrichmentTarget]
}

extension TrackDataActor: ImportedTagBackfillStore {}

extension TrackDataActor {
    /// Every track in backfill order. Only identifiers and dates are loaded,
    /// from a context that is discarded afterward.
    func importedTagBackfillPositions() throws -> [ImportedTagBackfillPosition] {
        try requireMutationAllowed()
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        var descriptor = FetchDescriptor<Track>()
        descriptor.propertiesToFetch = [\Track.id, \Track.dateAdded]
        var positions: [ImportedTagBackfillPosition] = []
        do {
            try context.enumerate(descriptor, batchSize: 500) { track in
                try Task.checkCancellation()
                positions.append(ImportedTagBackfillPosition(dateAdded: track.dateAdded, trackID: track.id))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TrackDataError.fetchFailed(error)
        }
        return positions.sorted()
    }

    /// The tracks among `ids` that still have an empty field a tag could fill,
    /// with their managed file located in the current container.
    func importedTagBackfillCandidates(ids: [UUID]) throws -> [ImportedTagBackfillCandidate] {
        guard !ids.isEmpty else { return [] }
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        var descriptor = FetchDescriptor<Track>(predicate: #Predicate { ids.contains($0.id) })
        descriptor.propertiesToFetch = [
            \Track.id, \Track.url, \Track.lyrics, \Track.trackNumber, \Track.totalTracks,
            \Track.discNumber, \Track.totalDiscs, \Track.genre, \Track.year, \Track.composer,
            \Track.conductor, \Track.comments, \Track.replayGainTrack, \Track.replayGainAlbum,
        ]
        let tracks: [Track]
        do {
            tracks = try context.fetch(descriptor)
        } catch {
            throw TrackDataError.fetchFailed(error)
        }
        return tracks.compactMap { track in
            guard Self.hasEmptyTagField(track) else { return nil }
            return ImportedTagBackfillCandidate(
                trackID: track.id,
                url: ManagedMediaURLResolver.resolveAvailableURL(track.url) ?? track.url
            )
        }
    }

    /// Fills only fields that are still empty, so edits, enrichment and values
    /// set since the candidates were listed all stay. Returns the tracks changed.
    func applyImportedTagBackfill(_ updates: [ImportedTagBackfillUpdate]) throws -> Int {
        try requireMutationAllowed()
        guard !updates.isEmpty else { return 0 }
        let ids = updates.map(\.trackID)
        let tagsByID = Dictionary(updates.map { ($0.trackID, $0.tags) }, uniquingKeysWith: { first, _ in first })
        let tracks: [Track]
        do {
            tracks = try modelContext.fetch(FetchDescriptor<Track>(predicate: #Predicate { ids.contains($0.id) }))
        } catch {
            throw TrackDataError.fetchFailed(error)
        }

        var changedCount = 0
        do {
            for track in tracks {
                try Task.checkCancellation()
                guard let tags = tagsByID[track.id], Self.fillEmptyTagFields(of: track, from: tags) else { continue }
                changedCount += 1
            }
            if modelContext.hasChanges {
                try modelContext.save()
            }
        } catch {
            modelContext.rollback()
            if error is CancellationError { throw error }
            throw TrackDataError.saveFailed(error)
        }
        return changedCount
    }

    private static func hasEmptyTagField(_ track: Track) -> Bool {
        isBlank(track.lyrics) || track.trackNumber == nil || track.totalTracks == nil ||
            track.discNumber == nil || track.totalDiscs == nil || isBlank(track.genre) ||
            track.year == nil || isBlank(track.composer) || isBlank(track.conductor) ||
            isBlank(track.comments) || track.replayGainTrack == nil || track.replayGainAlbum == nil
    }

    private static func fillEmptyTagFields(of track: Track, from tags: EmbeddedTagValues) -> Bool {
        var changed = false
        func fillText(_ keyPath: ReferenceWritableKeyPath<Track, String?>, _ value: String?) {
            guard let value, isBlank(track[keyPath: keyPath]) else { return }
            track[keyPath: keyPath] = value
            changed = true
        }
        func fill<Value>(_ keyPath: ReferenceWritableKeyPath<Track, Value?>, _ value: Value?) {
            guard let value, track[keyPath: keyPath] == nil else { return }
            track[keyPath: keyPath] = value
            changed = true
        }

        fillText(\.lyrics, tags.lyrics)
        fill(\.trackNumber, tags.trackNumber)
        fill(\.totalTracks, tags.totalTracks)
        fill(\.discNumber, tags.discNumber)
        fill(\.totalDiscs, tags.totalDiscs)
        fillText(\.genre, tags.genre)
        fill(\.year, tags.year)
        fillText(\.composer, tags.composer)
        fillText(\.conductor, tags.conductor)
        fillText(\.comments, tags.comment)
        fill(\.replayGainTrack, tags.replayGainTrack)
        fill(\.replayGainAlbum, tags.replayGainAlbum)
        return changed
    }

    private static func isBlank(_ value: String?) -> Bool {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
    }
}

/// Album lookup targets and which album holds each song, built once per
/// backfill pass so each batch touches only its own albums.
struct AlbumLookupSchedules {
    var albums: [MetadataEnrichmentTarget]
    let albumIndexBySong: [UUID: Int]

    init(targets: [MetadataEnrichmentTarget]) {
        albums = targets.filter { $0.kind == .album }
        var index: [UUID: Int] = [:]
        for (albumIndex, album) in albums.enumerated() {
            for song in album.songs {
                index[song.id] = albumIndex
            }
        }
        albumIndexBySong = index
    }
}

/// One-time repairs for tracks imported before the pipeline read these values
/// correctly. Started from the deferred startup list; each step records its own
/// completion so a finished step never runs again. File reads and library
/// writes run off the main actor; only the bookkeeping runs here.
@MainActor
struct ImportedMetadataRepair {
    static let stagedTitlesCompletedKey = "library.importedMetadataRepair.stagedTitles.v1.completed"
    static let embeddedTagsCompletedKey = "library.importedMetadataRepair.embeddedTags.v1.completed"
    static let embeddedTagsPositionKey = "library.importedMetadataRepair.embeddedTags.v1.position"
    static let embeddedTagsAttemptsKey = "library.importedMetadataRepair.embeddedTags.v1.incompleteAttempts"
    static let embeddedTagsRetryKey = "library.importedMetadataRepair.embeddedTags.v1.retryTrackIDs"
    /// Tracks the current pass could not read, kept across a cancelled launch.
    static let embeddedTagsUnreadableKey = "library.importedMetadataRepair.embeddedTags.v1.unreadableTrackIDs"
    /// Matches the other one-time library repairs.
    static let maximumIncompleteAttempts = 3
    private static let maximumStoredRetryTrackIDs = 1_000

    private let trackDataActor: TrackDataActor
    private let tagReader: any EmbeddedTagReading
    private let defaults: UserDefaults
    private let batchSize: Int
    private let checkpointCarrier: (any EnrichmentCheckpointCarrying)?
    private let backfillStore: any ImportedTagBackfillStore
    private let logger = Log.logger(.dataTrackActor)

    /// `checkpointCarrier` keeps online lookups from treating albums whose
    /// song numbers the backfill filled as changed, which would otherwise
    /// make every such album due for a new lookup at once.
    init(
        trackDataActor: TrackDataActor,
        tagReader: any EmbeddedTagReading = MetadataExtractionService(
            formatDetectionService: AudioFormatDetectionManager.shared
        ),
        checkpointCarrier: (any EnrichmentCheckpointCarrying)? = nil,
        defaults: UserDefaults = .standard,
        batchSize: Int = 50,
        backfillStore: (any ImportedTagBackfillStore)? = nil
    ) {
        self.trackDataActor = trackDataActor
        self.tagReader = tagReader
        self.checkpointCarrier = checkpointCarrier
        self.defaults = defaults
        self.batchSize = max(1, batchSize)
        self.backfillStore = backfillStore ?? trackDataActor
    }

    /// Runs the steps that have not completed yet. Returns `true` when library
    /// rows changed, so the caller can refresh library views.
    func runIfNeeded() async -> Bool {
        let titlesChanged = await repairStagedTitlesIfNeeded()
        guard !Task.isCancelled else { return titlesChanged }
        let tagsChanged = await backfillEmbeddedTagsIfNeeded()
        return titlesChanged || tagsChanged
    }

    private func repairStagedTitlesIfNeeded() async -> Bool {
        guard !defaults.bool(forKey: Self.stagedTitlesCompletedKey) else { return false }
        do {
            let repairedCount = try await trackDataActor.repairStagedImportTitles()
            try Task.checkCancellation()
            defaults.set(true, forKey: Self.stagedTitlesCompletedKey)
            logger.info("Staged import title repair complete repaired=\(repairedCount, privacy: .public)")
            return repairedCount > 0
        } catch is CancellationError {
            logger.notice("Staged import title repair cancelled; it will retry later")
            return false
        } catch DataMutationError.readOnly {
            // Recovery mode must not record completion against a fallback store.
            return false
        } catch {
            logger.error("Staged import title repair failed: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// Fills lyrics, track and disc numbers, ReplayGain and the other tag fields
    /// earlier imports did not read, from each track's managed file. Only empty
    /// fields change. The position is saved after every batch, so a later
    /// launch resumes where an interrupted run stopped. A pass that could not
    /// read some files is retried for just those tracks on later launches, at
    /// most `maximumIncompleteAttempts` times in all, and then counts as done.
    private func backfillEmbeddedTagsIfNeeded() async -> Bool {
        guard !defaults.bool(forKey: Self.embeddedTagsCompletedKey) else { return false }
        var changedCount = 0
        var scannedCount = 0
        var lookupSchedules: AlbumLookupSchedules?

        func process(_ ids: [UUID]) async throws {
            let candidates = try await backfillStore.importedTagBackfillCandidates(ids: ids)
            var updates: [ImportedTagBackfillUpdate] = []
            var unreadableTrackIDs: [UUID] = []
            for candidate in candidates {
                try Task.checkCancellation()
                do {
                    let tags = try await tagReader.extractEmbeddedTags(from: candidate.url)
                    if !tags.isEmpty {
                        updates.append(ImportedTagBackfillUpdate(trackID: candidate.trackID, tags: tags))
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    unreadableTrackIDs.append(candidate.trackID)
                }
            }
            if !updates.isEmpty {
                await carryLookupSchedules(for: updates, schedules: &lookupSchedules)
            }
            changedCount += try await backfillStore.applyImportedTagBackfill(updates)
            scannedCount += ids.count
            recordUnreadable(unreadableTrackIDs)
        }

        do {
            // The carry only matters while lookups are on and something is
            // scheduled; otherwise the pass never builds lookup targets.
            if let checkpointCarrier, await checkpointCarrier.needsCheckpointCarry(),
               let targets = try? await backfillStore.metadataEnrichmentTargets() {
                lookupSchedules = AlbumLookupSchedules(targets: targets)
            }
            if let retryIDs = storedRetryTrackIDs() {
                for start in stride(from: 0, to: retryIDs.count, by: batchSize) {
                    try Task.checkCancellation()
                    try await process(Array(retryIDs[start ..< min(start + batchSize, retryIDs.count)]))
                }
            } else {
                let resumePosition = storedBackfillPosition()
                let positions = try await backfillStore.importedTagBackfillPositions().filter { position in
                    resumePosition.map { position > $0 } ?? true
                }
                var start = positions.startIndex
                while start < positions.endIndex {
                    try Task.checkCancellation()
                    let end = min(start + batchSize, positions.endIndex)
                    let batch = positions[start ..< end]
                    try await process(batch.map(\.trackID))
                    if let last = batch.last {
                        storeBackfillPosition(last)
                    }
                    start = end
                }
            }
            let unreadableTrackIDs = storedTrackIDs(forKey: Self.embeddedTagsUnreadableKey) ?? []
            finishBackfillPass(unreadableTrackIDs: unreadableTrackIDs)
            logger.info(
                """
                Embedded tag backfill pass finished scanned=\(scannedCount, privacy: .public) \
                updated=\(changedCount, privacy: .public) unreadable=\(unreadableTrackIDs.count, privacy: .public)
                """
            )
        } catch is CancellationError {
            logger.notice("Embedded tag backfill paused; a later launch resumes it")
        } catch DataMutationError.readOnly {
            return false
        } catch {
            logger.error("Embedded tag backfill failed: \(error.localizedDescription, privacy: .private)")
            // A pass that could not finish counts toward the same limit, and
            // the next launch resumes from the saved position.
            recordIncompleteAttempt()
        }
        return changedCount > 0
    }

    /// Before a batch is written, re-signs the lookup checkpoints of albums
    /// that only gain song numbers, using the signature they will have. The
    /// old signature stays accepted until the write lands, so neither a
    /// relaunch mid-pass nor an enrichment run started meanwhile finds those
    /// albums due.
    /// Only the albums holding this batch's tracks are re-signed.
    private func carryLookupSchedules(
        for updates: [ImportedTagBackfillUpdate],
        schedules: inout AlbumLookupSchedules?
    ) async {
        guard let checkpointCarrier, var current = schedules else { return }
        let tags = Dictionary(updates.map { ($0.trackID, $0.tags) }, uniquingKeysWith: { first, _ in first })
        let affected = Array(Set(tags.keys.compactMap { current.albumIndexBySong[$0] })).sorted()
        guard !affected.isEmpty else { return }
        let previous = affected.map { current.albums[$0] }
        let upcoming = previous.map { $0.fillingSongNumbers(from: tags) }
        if zip(previous, upcoming).contains(where: { $0.signature != $1.signature }) {
            await checkpointCarrier.carryCheckpoints(from: previous, to: upcoming)
        }
        for (album, index) in zip(upcoming, affected) {
            current.albums[index] = album
        }
        schedules = current
    }

    /// A clean pass completes the backfill. A pass with unreadable files is an
    /// incomplete attempt: the next launch retries only those tracks, and after
    /// the last allowed attempt the backfill completes anyway, so files that can
    /// never be read do not keep it running on every launch.
    private func finishBackfillPass(unreadableTrackIDs: [UUID]) {
        defaults.removeObject(forKey: Self.embeddedTagsPositionKey)
        defaults.removeObject(forKey: Self.embeddedTagsUnreadableKey)
        guard !unreadableTrackIDs.isEmpty, recordIncompleteAttempt() else {
            completeBackfill()
            return
        }
        if unreadableTrackIDs.count <= Self.maximumStoredRetryTrackIDs {
            defaults.set(unreadableTrackIDs.map(\.uuidString), forKey: Self.embeddedTagsRetryKey)
        } else {
            // Too many to list; the next attempt scans the whole library again.
            defaults.removeObject(forKey: Self.embeddedTagsRetryKey)
        }
    }

    /// Counts one incomplete attempt. Returns `false` when that was the last
    /// allowed attempt, in which case the backfill is now complete.
    @discardableResult
    private func recordIncompleteAttempt() -> Bool {
        let attempts = defaults.integer(forKey: Self.embeddedTagsAttemptsKey) + 1
        guard attempts < Self.maximumIncompleteAttempts else {
            completeBackfill()
            return false
        }
        defaults.set(attempts, forKey: Self.embeddedTagsAttemptsKey)
        return true
    }

    private func completeBackfill() {
        defaults.set(true, forKey: Self.embeddedTagsCompletedKey)
        for key in [
            Self.embeddedTagsAttemptsKey, Self.embeddedTagsRetryKey, Self.embeddedTagsUnreadableKey,
            Self.embeddedTagsPositionKey,
        ] {
            defaults.removeObject(forKey: key)
        }
    }

    /// Keeps the current pass's unreadable tracks across a cancelled launch,
    /// capped one past the retry list's limit so an overflow stays detectable.
    private func recordUnreadable(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        var stored = storedTrackIDs(forKey: Self.embeddedTagsUnreadableKey) ?? []
        for id in ids where !stored.contains(id) && stored.count <= Self.maximumStoredRetryTrackIDs {
            stored.append(id)
        }
        defaults.set(stored.map(\.uuidString), forKey: Self.embeddedTagsUnreadableKey)
    }

    private func storedRetryTrackIDs() -> [UUID]? {
        storedTrackIDs(forKey: Self.embeddedTagsRetryKey)
    }

    private func storedTrackIDs(forKey key: String) -> [UUID]? {
        defaults.stringArray(forKey: key).map { $0.compactMap(UUID.init(uuidString:)) }
    }

    private func storedBackfillPosition() -> ImportedTagBackfillPosition? {
        guard let data = defaults.data(forKey: Self.embeddedTagsPositionKey) else { return nil }
        return try? JSONDecoder().decode(ImportedTagBackfillPosition.self, from: data)
    }

    private func storeBackfillPosition(_ position: ImportedTagBackfillPosition) {
        guard let data = try? JSONEncoder().encode(position) else { return }
        defaults.set(data, forKey: Self.embeddedTagsPositionKey)
    }
}
