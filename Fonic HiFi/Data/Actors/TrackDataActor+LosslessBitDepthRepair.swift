//
//  TrackDataActor+LosslessBitDepthRepair.swift
//  Fonic HiFi
//

import Foundation
import SwiftData

struct LosslessBitDepthRepairCandidate: Sendable {
    let trackID: UUID
    let url: URL
}

struct LosslessBitDepthRepairUpdate: Sendable {
    let trackID: UUID
    let bitDepth: Int
}

extension TrackDataActor {
    /// IDs of the FLAC and ALAC tracks, oldest first. The repair pages
    /// through this snapshot instead of rescanning the table for every batch;
    /// only the scanned columns load, on a throwaway context.
    func losslessBitDepthRepairCandidateIDs() throws -> [UUID] {
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        var descriptor = FetchDescriptor<Track>(sortBy: [SortDescriptor(\Track.dateAdded, order: .forward)])
        descriptor.propertiesToFetch = [\Track.id, \Track.audioFormat, \Track.url, \Track.dateAdded]
        var ids: [UUID] = []
        do {
            try context.enumerate(descriptor, batchSize: 500) { track in
                try Task.checkCancellation()
                if isLosslessBitDepthRepairCandidate(track) {
                    ids.append(track.id)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TrackDataError.fetchFailed(error)
        }
        return ids
    }

    /// Repair candidates for one page of IDs, in the given order, with each
    /// URL resolved against the current container.
    func losslessBitDepthRepairCandidates(for trackIDs: [UUID]) throws -> [LosslessBitDepthRepairCandidate] {
        try repairCandidateLocations(for: trackIDs).map { LosslessBitDepthRepairCandidate(trackID: $0.id, url: $0.url) }
    }

    func repairLosslessBitDepths(_ updates: [LosslessBitDepthRepairUpdate]) throws -> Int {
        try requireMutationAllowed()
        var updatedTracks = 0

        // A cancellation or fetch failure after some updates must not leave
        // them pending for a later, unrelated save to commit.
        try modelContext.rollingBackOnError {
            for update in updates {
                try Task.checkCancellation()
                guard (1 ... 32).contains(update.bitDepth),
                      let track = try getTrack(by: update.trackID),
                      isLosslessBitDepthRepairCandidate(track),
                      track.bitDepth != update.bitDepth else {
                    continue
                }

                track.bitDepth = update.bitDepth
                updatedTracks += 1
            }
        }

        if modelContext.hasChanges {
            do {
                try modelContext.saveOrRollback()
            } catch {
                throw TrackDataError.saveFailed(error)
            }
        }

        return updatedTracks
    }

    private func isLosslessBitDepthRepairCandidate(_ track: Track) -> Bool {
        let normalizedFormat = track.audioFormat
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if normalizedFormat == AudioFormat.flac.rawValue ||
            normalizedFormat == AudioFormat.alac.rawValue ||
            normalizedFormat == AudioFormat.flac.displayName.lowercased() ||
            normalizedFormat == AudioFormat.alac.displayName.lowercased() {
            return true
        }

        return track.url.pathExtension.lowercased() == AudioFormat.flac.fileExtension
    }
}
