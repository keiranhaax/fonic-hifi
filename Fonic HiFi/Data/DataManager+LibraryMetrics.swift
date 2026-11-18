//
//  DataManager+LibraryMetrics.swift
//  Fonic HiFi
//
//  Created by Droid on 10/07/25.
//

import Foundation
import SwiftData

// MARK: - Library Metrics & Pagination

@MainActor
public extension DataManager {
    /// Resolve only the selected search result for the existing model-backed detail views.
    func track(id: UUID) throws -> Track? {
        var descriptor = FetchDescriptor<Track>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try mainContext.fetch(descriptor).first
    }

    func album(id: UUID) throws -> Album? {
        var descriptor = FetchDescriptor<Album>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try mainContext.fetch(descriptor).first
    }

    func artist(id: UUID) throws -> Artist? {
        var descriptor = FetchDescriptor<Artist>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try mainContext.fetch(descriptor).first
    }

    func playlist(id: UUID) throws -> Playlist? {
        var descriptor = FetchDescriptor<Playlist>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try mainContext.fetch(descriptor).first
    }

    func getLibraryStatistics() async throws -> LibraryStatistics {
        do {
            return try await makeLibraryRepository().libraryStatistics()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Failed to get library statistics: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.fetchFailed(error)
        }
    }

    /// Every track as a Sendable entity, newest first, for Shuffle All. The
    /// fetch runs off the main actor on the repository; turn entities into
    /// playable tracks with `asTrackRepresentation()`.
    func libraryTracksForPlayback() async throws -> [TrackEntity] {
        do {
            return try await swiftDataLibraryRepository.allTracksForPlayback()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Failed to load tracks for playback: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.fetchFailed(error)
        }
    }
}

// MARK: - Supporting Types

public typealias LibraryStatistics = LibraryStatisticsEntity

public extension LibraryStatisticsEntity {
    var formattedTotalDuration: String {
        let hours = Int(totalDuration) / 3600
        let minutes = (Int(totalDuration) % 3600) / 60

        if hours > 0 {
            return String(format: "%dh %dm", hours, minutes)
        } else {
            return String(format: "%dm", minutes)
        }
    }

    var formattedTotalFileSize: String {
        totalFileSize.formatted(
            .byteCount(style: .file, allowedUnits: .gb.union(.tb))
        )
    }

    var losslessPercentage: Double {
        guard trackCount > 0 else { return 0 }
        return Double(losslessTrackCount) / Double(trackCount) * 100
    }

    var hiResPercentage: Double {
        guard trackCount > 0 else { return 0 }
        return Double(hiResTrackCount) / Double(trackCount) * 100
    }
}
