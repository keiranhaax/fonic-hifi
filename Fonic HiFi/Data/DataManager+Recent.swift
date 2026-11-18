//
//  DataManager+Recent.swift
//  Fonic HiFi
//
//  Created by Droid on 10/07/25.
//

import Foundation
import SwiftData

@MainActor
public extension DataManager {
    func addRecentSearch(_ query: String) async throws {
        try await recentSearchesActor.addSearch(query)
    }

    func getRecentSearches(limit: Int = 10) async throws -> [RecentSearchData] {
        try await recentSearchesActor.getRecentSearches(limit: limit)
    }

    func clearRecentSearches() async throws {
        try await recentSearchesActor.clearAllSearches()
    }

    func updateSearchResultCount(query: String, count: Int) async throws {
        try await recentSearchesActor.updateResultCount(for: query, count: count)
    }

    func getRecentlyAddedTracks(limit: Int = 50) async throws -> [Track] {
        var descriptor = FetchDescriptor<Track>(
            sortBy: [SortDescriptor(\.dateAdded, order: .reverse)],
        )
        descriptor.fetchLimit = limit

        do {
            return try mainContext.fetch(descriptor)
        } catch {
            logger.error("Failed to get recently added tracks: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.fetchFailed(error)
        }
    }

    func getRecentlyPlayedTracks(limit: Int = 50) async throws -> [Track] {
        var descriptor = FetchDescriptor<Track>(
            predicate: #Predicate<Track> { track in
                track.lastPlayed != nil
            },
            sortBy: [SortDescriptor(\.lastPlayed, order: .reverse)],
        )
        descriptor.fetchLimit = limit

        do {
            return try mainContext.fetch(descriptor)
        } catch {
            logger.error("Failed to get recently played tracks: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.fetchFailed(error)
        }
    }

    func getMostListenedTracks(limit: Int = 50) async throws -> [Track] {
        var descriptor = FetchDescriptor<Track>(
            predicate: #Predicate<Track> { track in
                track.playCount > 0
            },
            sortBy: [SortDescriptor(\.playCount, order: .reverse)],
        )
        descriptor.fetchLimit = limit

        do {
            return try mainContext.fetch(descriptor)
        } catch {
            logger.error("Failed to get most listened tracks: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.fetchFailed(error)
        }
    }

    func getFavoriteAlbums(limit: Int = 50) async throws -> [Album] {
        var descriptor = FetchDescriptor<Album>(
            predicate: #Predicate<Album> { album in
                album.isFavorite == true
            },
            sortBy: [SortDescriptor(\.dateAdded, order: .reverse)],
        )
        descriptor.fetchLimit = limit

        do {
            return try mainContext.fetch(descriptor)
        } catch {
            logger.error("Failed to get favorite albums: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.fetchFailed(error)
        }
    }

    /// Hearted tracks, most recently added first, as Sendable entities for the
    /// Home Favorites card. `Track.isFavorite` is what the Now Playing heart
    /// sets; `getFavoriteAlbums` reads the separate album flag.
    func getFavoriteTracks(limit: Int = 50) async throws -> [TrackEntity] {
        guard limit > 0 else { return [] }
        return try await getFavoriteTracks(page: 0, pageSize: limit).items
    }

    /// One page of hearted tracks, for a Favorites list.
    func getFavoriteTracks(
        page: Int,
        pageSize: Int,
        sort: LibrarySortOption = .recentlyAdded
    ) async throws -> Page<TrackEntity> {
        do {
            return try await swiftDataLibraryRepository.favoriteTracks(page: page, pageSize: pageSize, sort: sort)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Failed to get favorite tracks: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.fetchFailed(error)
        }
    }

    func getAllArtists(limit: Int = 50) async throws -> [Artist] {
        var descriptor = FetchDescriptor<Artist>(
            sortBy: [SortDescriptor(\.sortName, order: .forward)]
        )
        descriptor.fetchLimit = limit

        do {
            return try mainContext.fetch(descriptor)
        } catch {
            logger.error("Failed to get artists: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.fetchFailed(error)
        }
    }

    func getUniqueGenres() async throws -> [String] {
        try Task.checkCancellation()
        if let genreCache, genreCache.revision == libraryRevision { return genreCache.values }
        let revision = libraryRevision
        do {
            let genres = try await makeLibraryRepository().uniqueGenres()
            try Task.checkCancellation()
            if revision == libraryRevision { genreCache = (revision, genres) }
            return genres
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Failed to get unique genres: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.fetchFailed(error)
        }
    }

    func getAllAlbums(limit: Int = 50) async throws -> [Album] {
        var descriptor = FetchDescriptor<Album>(
            sortBy: [SortDescriptor(\.dateAdded, order: .reverse)]
        )
        descriptor.fetchLimit = limit

        do {
            return try mainContext.fetch(descriptor)
        } catch {
            logger.error("Failed to get albums: \(error.localizedDescription, privacy: .private)")
            throw DataManagerError.fetchFailed(error)
        }
    }

    // MARK: - Listening History

    /// Get tracks with recent incomplete sessions for "Continue Listening"
    /// - Parameter limit: Maximum number of tracks to return
    /// - Returns: Array of tracks that were recently started but not completed
    func getContinueListeningTracks(limit: Int = 3) async throws -> [Track] {
        guard limit > 0 else { return [] }

        let pageSize = 50
        var offset = 0
        var seenTrackIDs = Set<UUID>()
        var incompleteSessionTrackIds: [UUID] = []

        while incompleteSessionTrackIds.count < limit {
            let sessions = try await trackDataActor.getListeningSessions(
                limit: pageSize,
                offset: offset
            )
            guard !sessions.isEmpty else { break }

            // Sessions are newest-first, so the first qualifying session seen
            // for each track defines its recency order in Continue Listening.
            for session in sessions {
                guard !session.wasCompleted,
                      session.completionPercentage > 0.1,
                      session.completionPercentage < 0.9,
                      seenTrackIDs.insert(session.trackId).inserted else {
                    continue
                }
                incompleteSessionTrackIds.append(session.trackId)
                if incompleteSessionTrackIds.count == limit { break }
            }

            guard sessions.count == pageSize else { break }
            offset += sessions.count
        }

        // Fetch the actual tracks using mainContext (already on MainActor)
        return try fetchTracks(by: incompleteSessionTrackIds)
    }

    /// Get neglected tracks for "Rediscover" section
    /// - Parameter limit: Maximum number of tracks to return
    /// - Returns: Array of tracks that user knows but hasn't played recently
    func getRediscoverTracks(limit: Int = 10) async throws -> [Track] {
        let neglectedIds = try await trackDataActor.getNeglectedTrackIds(
            daysSinceLastPlay: 30,
            minimumPlayCount: 2,
            limit: limit
        )

        // Fetch the actual tracks using mainContext (already on MainActor)
        return try fetchTracks(by: neglectedIds)
    }

    /// Fetch tracks by UUIDs using mainContext (already on MainActor)
    /// This avoids crossing actor boundaries by using the main context directly
    func fetchTracks(by ids: [UUID]) throws -> [Track] {
        guard !ids.isEmpty else { return [] }

        let descriptor = FetchDescriptor<Track>(
            predicate: #Predicate<Track> { track in
                ids.contains(track.id)
            }
        )

        let allTracks = try mainContext.fetch(descriptor)

        // Preserve order from original IDs
        var trackMap: [UUID: Track] = [:]
        for track in allTracks {
            trackMap[track.id] = track
        }

        return ids.compactMap { trackMap[$0] }
    }
}
