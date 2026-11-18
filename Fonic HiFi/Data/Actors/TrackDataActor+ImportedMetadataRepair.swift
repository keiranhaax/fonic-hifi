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
    /// and a title someone edited is left alone.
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
                guard let title = ImportStagingName.sourceName(fromStagedName: track.title) else { continue }
                track.title = title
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

/// One-time repairs for tracks imported before the pipeline read these values
/// correctly. Started from the deferred startup list; each step records its own
/// completion so a finished step never runs again. File reads and library
/// writes run off the main actor; only the bookkeeping runs here.
@MainActor
struct ImportedMetadataRepair {
    static let stagedTitlesCompletedKey = "library.importedMetadataRepair.stagedTitles.v1.completed"

    private let trackDataActor: TrackDataActor
    private let defaults: UserDefaults
    private let logger = Log.logger(.dataTrackActor)

    init(trackDataActor: TrackDataActor, defaults: UserDefaults = .standard) {
        self.trackDataActor = trackDataActor
        self.defaults = defaults
    }

    /// Runs the steps that have not completed yet. Returns `true` when library
    /// rows changed, so the caller can refresh library views.
    func runIfNeeded() async -> Bool {
        await repairStagedTitlesIfNeeded()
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
}
