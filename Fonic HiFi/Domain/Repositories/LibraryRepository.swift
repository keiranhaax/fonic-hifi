//
//  LibraryRepository.swift
//  Fonic HiFi
//
//  Created by Codex on 3/6/26.
//
//  Abstractions for accessing library data. The archived plan expected a
//  repository-centric domain boundary so that SwiftUI views and use cases
//  never touch SwiftData directly. These protocols establish that boundary.
//

import Foundation

public enum LibrarySection: String, CaseIterable, Hashable, Sendable {
    case tracks
    case albums
    case artists
    case playlists
}

public enum LibrarySortOption: String, CaseIterable, Hashable, Sendable {
    case titleAscending
    case artistAscending
    case recentlyAdded
    case recentlyPlayed
    case mostPlayed

    public static func options(for section: LibrarySection) -> [Self] {
        switch section {
        case .tracks:
            [.titleAscending, .artistAscending, .recentlyAdded, .recentlyPlayed, .mostPlayed]
        case .albums:
            [.titleAscending, .artistAscending, .recentlyAdded]
        case .artists:
            [.titleAscending]
        case .playlists:
            [.titleAscending, .recentlyAdded]
        }
    }

    public static func defaultOption(for section: LibrarySection) -> Self {
        switch section {
        case .tracks: .recentlyAdded
        case .albums, .artists, .playlists: .titleAscending
        }
    }
}

public struct Page<Element>: Sendable where Element: Sendable {
    public let items: [Element]
    public let hasMore: Bool
    public let nextPage: Int
    public let totalCount: Int?

    public init(items: [Element], hasMore: Bool, nextPage: Int, totalCount: Int? = nil) {
        self.items = items
        self.hasMore = hasMore
        self.nextPage = nextPage
        self.totalCount = totalCount
    }
}

public struct LibraryPaginationConfiguration: Sendable {
    public let pageSize: Int
    public let prefetchThreshold: Int

    public init(pageSize: Int = 100, prefetchThreshold: Int = 20) {
        self.pageSize = pageSize
        self.prefetchThreshold = prefetchThreshold
    }
}

public protocol LibraryRepository: Sendable {
    func tracks(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption
    ) async throws -> Page<TrackEntity>
    func albums(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption
    ) async throws -> Page<AlbumEntity>
    func artists(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption
    ) async throws -> Page<ArtistEntity>
    /// When `includingTotals` is false, repositories may omit track counts,
    /// play counts and duration. Callers must ignore those fields.
    func albums(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption,
        includingTotals: Bool
    ) async throws -> Page<AlbumEntity>
    /// When `includingTotals` is false, callers may still use album counts
    /// but must ignore track and play counts.
    func artists(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption,
        includingTotals: Bool
    ) async throws -> Page<ArtistEntity>
    func playlists(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption
    ) async throws -> Page<PlaylistEntity>

    func tracks(inAlbum albumId: UUID) async throws -> [TrackEntity]
    func album(id: UUID) async throws -> AlbumEntity?
    func artist(id: UUID) async throws -> ArtistEntity?
    func albums(by artist: String) async throws -> [AlbumEntity]
    func tracks(by artist: String) async throws -> [TrackEntity]

    func recentAdditions(limit: Int) async throws -> [TrackEntity]
    func libraryStatistics() async throws -> LibraryStatisticsEntity
    func uniqueGenres() async throws -> [String]

    /// One track read fresh from the store by its durable ID, or `nil` when
    /// the library no longer has it.
    func track(id: UUID) async throws -> TrackEntity?
    /// The track's stored lyrics. They are not part of `TrackEntity`, so list
    /// pages do not carry them.
    func lyrics(forTrack id: UUID) async throws -> String?
    /// One page of the tracks whose genre is exactly `genre`; the first page
    /// also carries the total count.
    func tracks(
        inGenre genre: String,
        page: Int,
        pageSize: Int,
        sort: LibrarySortOption
    ) async throws -> Page<TrackEntity>
    /// Every track matching `searchQuery`, in `sort` order, for playing a
    /// whole Library list rather than the pages loaded so far.
    func allTracks(searchQuery: String?, sort: LibrarySortOption) async throws -> [TrackEntity]
}

public extension LibraryRepository {
    func tracks(page: Int, pageSize: Int, searchQuery: String?) async throws -> Page<TrackEntity> {
        try await tracks(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: .recentlyAdded)
    }

    func albums(page: Int, pageSize: Int, searchQuery: String?) async throws -> Page<AlbumEntity> {
        try await albums(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: .titleAscending)
    }

    func artists(page: Int, pageSize: Int, searchQuery: String?) async throws -> Page<ArtistEntity> {
        try await artists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: .titleAscending)
    }

    /// A store without a cheaper page loads the totals anyway.
    func albums(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption, includingTotals _: Bool) async throws -> Page<AlbumEntity> {
        try await albums(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    /// A store without a cheaper page loads the totals anyway.
    func artists(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption, includingTotals _: Bool) async throws -> Page<ArtistEntity> {
        try await artists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func playlists(page: Int, pageSize: Int, searchQuery: String?) async throws -> Page<PlaylistEntity> {
        try await playlists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: .titleAscending)
    }

    /// Pages through `tracks(page:pageSize:searchQuery:sort:)`. A store that
    /// can load only the columns `TrackEntity` needs should override it.
    func allTracks(searchQuery: String?, sort: LibrarySortOption) async throws -> [TrackEntity] {
        var result: [TrackEntity] = []
        var page = 0
        while true {
            try Task.checkCancellation()
            let next = try await tracks(page: page, pageSize: 500, searchQuery: searchQuery, sort: sort)
            result.append(contentsOf: next.items)
            guard next.hasMore, !next.items.isEmpty else { return result }
            page += 1
        }
    }
}

@MainActor
public protocol LibraryRepositoryFactory {
    func makeLibraryRepository() -> LibraryRepository
}

public struct LibraryStatisticsEntity: Sendable {
    public let trackCount: Int
    public let albumCount: Int
    public let artistCount: Int
    public let playlistCount: Int
    public let totalDuration: TimeInterval
    public let totalFileSize: Int64
    public let losslessTrackCount: Int
    public let hiResTrackCount: Int

    public init(
        trackCount: Int,
        albumCount: Int,
        artistCount: Int,
        playlistCount: Int,
        totalDuration: TimeInterval,
        totalFileSize: Int64,
        losslessTrackCount: Int,
        hiResTrackCount: Int,
    ) {
        self.trackCount = trackCount
        self.albumCount = albumCount
        self.artistCount = artistCount
        self.playlistCount = playlistCount
        self.totalDuration = totalDuration
        self.totalFileSize = totalFileSize
        self.losslessTrackCount = losslessTrackCount
        self.hiResTrackCount = hiResTrackCount
    }
}
