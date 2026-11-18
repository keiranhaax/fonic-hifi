//
//  DataManager+Maintenance.swift
//  Fonic HiFi
//
//  Created by Droid on 10/07/25.
//

import Foundation

@MainActor
public extension DataManager {
    internal static let albumArtistBackfillDefaultsKey = "library.albumArtistMetadataBackfill.v1.completed"
    internal static let albumArtistBackfillAttemptsKey = "library.albumArtistMetadataBackfill.v1.incompleteAttempts"
    internal static let emptyCollectionSweepDefaultsKey = "library.emptyAlbumArtistSweep.v1.completed"
    internal static let emptyCollectionSweepAttemptsKey = "library.emptyAlbumArtistSweep.v1.incompleteAttempts"

    func cleanupMissingFiles() async throws -> Int {
        do {
            let summary = try await trackDataActor.checkMissingFiles()
            logger.info("Cleanup completed: removed \(summary.removedCount, privacy: .public) missing files")
            let sweptCollections = await sweepEmptyAlbumsAndArtistsIfNeeded()
            // Every launch runs this check; a revision bump reloads every list,
            // so bump only when a record or collection actually changed.
            if summary.changedCount > 0 || sweptCollections {
                invalidateLibrary()
            }
            return summary.removedCount
        } catch is CancellationError {
            // Batches saved before cancellation may already have changed records.
            invalidateLibrary()
            throw CancellationError()
        } catch {
            invalidateLibrary()
            logger.error("Failed to cleanup missing files: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.cleanupFailed(error)
        }
    }

    /// Once per install: deletes albums and artists that earlier versions left
    /// without tracks. Later removals prune in their own transaction.
    /// - Returns: Whether anything was deleted.
    @discardableResult
    func sweepEmptyAlbumsAndArtistsIfNeeded() async -> Bool {
        let ledger = OneTimeRepairLedger(
            completionKey: Self.emptyCollectionSweepDefaultsKey,
            attemptsKey: Self.emptyCollectionSweepAttemptsKey
        )
        guard mutationPolicy == .normal, !ledger.isComplete else {
            return false
        }
        do {
            let pruned = try await trackDataActor.sweepEmptyAlbumsAndArtists()
            ledger.markComplete()
            logger.info(
                "Empty album and artist sweep removed albums=\(pruned.albumIDs.count, privacy: .public) artists=\(pruned.artistIDs.count, privacy: .public)"
            )
            return !pruned.isEmpty
        } catch is CancellationError {
            logger.notice("Empty album and artist sweep cancelled; it will run again later")
            return true
        } catch {
            _ = ledger.recordIncompleteAttempt()
            logger.error("Empty album and artist sweep failed: \(error.localizedDescription, privacy: .private)")
            return true
        }
    }

    func backfillAlbumArtistRelationshipsIfNeeded(
        metadataExtractor overrideExtractor: (any MetadataExtracting)? = nil
    ) async {
        let ledger = OneTimeRepairLedger(
            completionKey: Self.albumArtistBackfillDefaultsKey,
            attemptsKey: Self.albumArtistBackfillAttemptsKey
        )
        // A recovery launch has only an empty in-memory store; scanning it
        // must not mark the real library repaired.
        guard mutationPolicy == .normal, !ledger.isComplete else {
            return
        }

        let batchSize = 100
        let extractor = overrideExtractor ?? metadataExtractor
        var scannedCount = 0
        var failedTrackCount = 0
        var changedLibrary = false
        defer {
            if changedLibrary {
                invalidateLibrary()
            }
        }

        do {
            // One linear scan for the IDs, then a cursor through them, instead
            // of restarting the table scan for every batch.
            let candidateIDs = try await trackDataActor.albumArtistRepairCandidateIDs()
            for start in stride(from: 0, to: candidateIDs.count, by: batchSize) {
                try Task.checkCancellation()
                let pageIDs = Array(candidateIDs[start ..< min(start + batchSize, candidateIDs.count)])
                let page = try await trackDataActor.albumArtistRepairCandidates(for: pageIDs)
                var updates: [AlbumArtistRepairUpdate] = []
                updates.reserveCapacity(page.count)
                for candidate in page {
                    scannedCount += 1
                    do {
                        try Task.checkCancellation()
                        let metadata = try await extractor.extractTrackMetadata(from: candidate.url)
                        guard let albumArtist = metadata.albumArtist,
                              !albumArtist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            continue
                        }
                        updates.append(
                            AlbumArtistRepairUpdate(
                                trackID: candidate.trackID,
                                albumArtist: albumArtist,
                                album: metadata.album,
                                artist: metadata.artist,
                                genre: metadata.genre,
                                year: metadata.year,
                                artwork: metadata.artwork
                            )
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        failedTrackCount += 1
                        logger.warning("Album-artist metadata repair skipped a track: \(error.localizedDescription, privacy: .private)")
                    }
                }

                if !updates.isEmpty {
                    let result = try await trackDataActor.repairAlbumArtists(updates, batchSize: batchSize)
                    if result.updatedTracks > 0 || result.createdAlbums > 0 || result.createdArtists > 0 {
                        changedLibrary = true
                    }
                }
            }

            guard failedTrackCount == 0 else {
                if ledger.recordIncompleteAttempt() {
                    logger.notice(
                        """
                        Album-artist metadata repair stopped retrying after its last allowed incomplete scan \
                        failed=\(failedTrackCount, privacy: .public)
                        """
                    )
                } else {
                    logger.notice("Album-artist metadata repair remains pending after an incomplete scan")
                }
                return
            }

            ledger.markComplete()
            logger.info(
                """
                Album-artist metadata repair complete
                scanned=\(scannedCount, privacy: .public)
                failed=\(failedTrackCount, privacy: .public)
                """
            )
        } catch is CancellationError {
            logger.notice("Album-artist metadata repair cancelled; it will retry later")
        } catch {
            _ = ledger.recordIncompleteAttempt()
            logger.error("Album-artist metadata repair failed: \(error.localizedDescription, privacy: .private)")
        }
    }
}

/// Bookkeeping for a one-time library repair. It is done once a complete
/// pass succeeds, or after `maximumIncompleteAttempts` passes that could not
/// finish, so one unreadable file cannot make it rescan the library on every
/// launch. Cancelled passes do not count.
struct OneTimeRepairLedger {
    static let maximumIncompleteAttempts = 3

    let completionKey: String
    let attemptsKey: String

    var isComplete: Bool {
        UserDefaults.standard.bool(forKey: completionKey)
    }

    func markComplete() {
        UserDefaults.standard.set(true, forKey: completionKey)
        UserDefaults.standard.removeObject(forKey: attemptsKey)
    }

    /// Records a pass that could not finish. Returns `true` when this was the
    /// last allowed attempt and the repair is now marked complete.
    func recordIncompleteAttempt() -> Bool {
        let attempts = UserDefaults.standard.integer(forKey: attemptsKey) + 1
        guard attempts < Self.maximumIncompleteAttempts else {
            markComplete()
            return true
        }
        UserDefaults.standard.set(attempts, forKey: attemptsKey)
        return false
    }
}
