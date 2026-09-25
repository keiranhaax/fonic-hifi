//
//  DataManager+Maintenance.swift
//  Fonic HiFi
//
//  Created by Droid on 10/07/25.
//

import Foundation

@MainActor
public extension DataManager {
    private static let albumArtistBackfillDefaultsKey = "library.albumArtistMetadataBackfill.v1.completed"

    func cleanupMissingFiles() async throws -> Int {
        // Quarantine/path repairs and batches saved before cancellation also affect consumers.
        defer { invalidateLibrary() }
        do {
            let removedCount = try await trackDataActor.cleanupMissingFiles()
            logger.info("Cleanup completed: removed \(removedCount, privacy: .public) missing files")
            return removedCount
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Failed to cleanup missing files: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.cleanupFailed(error)
        }
    }

    func backfillAlbumArtistRelationshipsIfNeeded(
        metadataExtractor overrideExtractor: (any MetadataExtracting)? = nil
    ) async {
        guard !UserDefaults.standard.bool(forKey: Self.albumArtistBackfillDefaultsKey) else {
            return
        }

        let batchSize = 100
        let extractor = overrideExtractor ?? metadataExtractor
        var seenTrackIDs = Set<UUID>()
        var failedTrackCount = 0
        var changedLibrary = false

        do {
            while !Task.isCancelled {
                let page = try await trackDataActor.albumArtistRepairCandidates(
                    limit: batchSize,
                    offset: 0,
                    excluding: seenTrackIDs
                )
                if page.isEmpty { break }
                let isFinalPage = page.count < batchSize
                var updates: [AlbumArtistRepairUpdate] = []
                updates.reserveCapacity(page.count)
                for candidate in page {
                    guard seenTrackIDs.insert(candidate.trackID).inserted else { continue }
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
                if isFinalPage { break }
            }

            guard !Task.isCancelled, failedTrackCount == 0 else {
                logger.notice("Album-artist metadata repair remains pending after an incomplete scan")
                return
            }

            if changedLibrary {
                invalidateLibrary()
            }
            UserDefaults.standard.set(true, forKey: Self.albumArtistBackfillDefaultsKey)
            logger.info(
                """
                Album-artist metadata repair complete
                scanned=\(seenTrackIDs.count, privacy: .public)
                failed=\(failedTrackCount, privacy: .public)
                """
            )
        } catch is CancellationError {
            logger.notice("Album-artist metadata repair cancelled; it will retry later")
        } catch {
            logger.error("Album-artist metadata repair failed: \(error.localizedDescription, privacy: .private)")
        }
    }
}
