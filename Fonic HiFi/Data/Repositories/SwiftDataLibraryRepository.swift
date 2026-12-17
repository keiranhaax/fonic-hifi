//
//  SwiftDataLibraryRepository.swift
//  Fonic HiFi
//
//  Created by Codex on 3/6/26.
//
//  Simplified SwiftData-backed implementation of the LibraryRepository.
//  Provides basic paging and search support by bridging existing SwiftData
//  models to the domain entities.
//

import Foundation
import SwiftData
import os

public actor SwiftDataLibraryRepository: LibraryRepository {
    private let container: ModelContainer
    private var statisticsCache = LibraryStatisticsCache()
    private let invalidationGeneration = OSAllocatedUnfairLock(initialState: UInt64(0))
    private var statisticsGeneration: UInt64 = 0

    public init(container: ModelContainer) {
        self.container = container
    }

    var statisticsComputationCount: Int {
        statisticsCache.computationCount
    }

    // MARK: - LibraryRepository

    public func tracks(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption = .recentlyAdded
    ) async throws -> Page<TrackEntity> {
        let context = try makeContext()
        var descriptor = FetchDescriptor<Track>(sortBy: trackSortDescriptors(for: sort))

        if let query = normalized(searchQuery) {
            descriptor.predicate = Self.trackSearchPredicate(for: query)
        }

        let fetch = PaginatedModelFetch(
            descriptor: descriptor,
            page: page,
            pageSize: pageSize,
        )
        let result = try fetch.execute(in: context)
        let mapped = result.items.map(TrackEntity.init(track:))
        return Page(items: mapped, hasMore: result.hasMore, nextPage: page + 1)
    }

    public func albums(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption = .titleAscending
    ) async throws -> Page<AlbumEntity> {
        try await albums(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort, includingTotals: true)
    }

    public func albums(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption,
        includingTotals: Bool
    ) async throws -> Page<AlbumEntity> {
        let context = try makeContext()
        var descriptor = FetchDescriptor<Album>(sortBy: albumSortDescriptors(for: sort))

        if let query = normalized(searchQuery) {
            descriptor.predicate = Self.albumSearchPredicate(for: query)
        }

        let fetch = PaginatedModelFetch(
            descriptor: descriptor,
            page: page,
            pageSize: pageSize,
        )
        let result = try fetch.execute(in: context)
        let mapped = try albumEntities(result.items, includingTotals: includingTotals, in: context)
        return Page(items: mapped, hasMore: result.hasMore, nextPage: page + 1)
    }

    public func artists(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption = .titleAscending
    ) async throws -> Page<ArtistEntity> {
        try await artists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort, includingTotals: true)
    }

    public func artists(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption,
        includingTotals: Bool
    ) async throws -> Page<ArtistEntity> {
        let context = try makeContext()
        var descriptor = FetchDescriptor<Artist>(sortBy: artistSortDescriptors(for: sort))
        descriptor.relationshipKeyPathsForPrefetching = [\Artist.albums]

        if let query = normalized(searchQuery) {
            descriptor.predicate = Self.artistSearchPredicate(for: query)
        }

        let fetch = PaginatedModelFetch(
            descriptor: descriptor,
            page: page,
            pageSize: pageSize,
        )
        let result = try fetch.execute(in: context)
        let mapped = try artistEntities(result.items, includingTotals: includingTotals, in: context)
        return Page(items: mapped, hasMore: result.hasMore, nextPage: page + 1)
    }

    public func playlists(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort: LibrarySortOption = .titleAscending
    ) async throws -> Page<PlaylistEntity> {
        let context = try makeContext()
        var descriptor = FetchDescriptor<Playlist>(sortBy: playlistSortDescriptors(for: sort))

        if let query = normalized(searchQuery) {
            descriptor.predicate = Self.playlistSearchPredicate(for: query)
        }

        let fetch = PaginatedModelFetch(
            descriptor: descriptor,
            page: page,
            pageSize: pageSize,
        )
        let result = try fetch.execute(in: context)
        let mapped = result.items.map { PlaylistEntity(playlist: $0) }
        return Page(items: mapped, hasMore: result.hasMore, nextPage: page + 1)
    }

    public func tracks(inAlbum albumId: UUID) async throws -> [TrackEntity] {
        let context = try makeContext()
        let descriptor = FetchDescriptor<Track>(
            predicate: #Predicate<Track> { track in
                track.albumRelation?.id == albumId
            },
            sortBy: [
                SortDescriptor(\.discNumber),
                SortDescriptor(\.trackNumber),
                // Without track numbers the store's order is arbitrary; file
                // names usually carry the position, and the ID makes it stable.
                SortDescriptor(\.fileName),
                SortDescriptor(\.id),
            ]
        )
        return try context.fetch(descriptor).map(TrackEntity.init(track:))
    }

    public func album(id: UUID) async throws -> AlbumEntity? {
        try Task.checkCancellation()
        let context = try makeContext()
        var descriptor = FetchDescriptor<Album>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try albumEntities(context.fetch(descriptor), in: context).first
    }

    public func artist(id: UUID) async throws -> ArtistEntity? {
        try Task.checkCancellation()
        let context = try makeContext()
        var descriptor = FetchDescriptor<Artist>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        descriptor.relationshipKeyPathsForPrefetching = [\Artist.albums]
        return try artistEntities(context.fetch(descriptor), in: context).first
    }

    public func albums(by artist: String) async throws -> [AlbumEntity] {
        try Task.checkCancellation()
        let context = try makeContext()
        // Albums are linked to their artist row by a case- and diacritic-folded
        // match, so an album tagged "Beyonce" can belong to "Beyoncé". Match the
        // relationship as well as the tag, as the album count does.
        let descriptor = FetchDescriptor<Album>(predicate: #Predicate { album in
            album.albumArtist == artist || album.artistRelation?.name == artist
        })
        return try albumEntities(context.fetch(descriptor), in: context).sorted {
            if $0.year != $1.year { return ($0.year ?? 0) > ($1.year ?? 0) }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    public func tracks(by artist: String) async throws -> [TrackEntity] {
        let context = try makeContext()
        // The track count follows the artist relationship, which folds case and
        // diacritics, so list linked tracks as well as exact tag matches.
        let descriptor = FetchDescriptor<Track>(
            predicate: #Predicate { track in
                track.artist == artist || track.albumArtist == artist ||
                    track.artistRelation?.name == artist ||
                    track.albumRelation?.artistRelation?.name == artist
            },
            sortBy: [SortDescriptor(\.title)]
        )
        var result: [TrackEntity] = []
        try context.enumerate(descriptor, batchSize: 100) { track in
            try Task.checkCancellation()
            result.append(TrackEntity(track: track))
        }
        return result
    }

    public func recentAdditions(limit: Int) async throws -> [TrackEntity] {
        let context = try makeContext()
        var descriptor = FetchDescriptor<Track>(sortBy: [SortDescriptor(\.dateAdded, order: .reverse)])
        descriptor.fetchLimit = limit
        let tracks = try context.fetch(descriptor)
        return tracks.map(TrackEntity.init(track:))
    }

    public func libraryStatistics() async throws -> LibraryStatisticsEntity {
        try Task.checkCancellation()
        let generation = invalidationGeneration.withLock { $0 }
        if statisticsGeneration != generation {
            statisticsCache.invalidate()
            statisticsGeneration = generation
        }
        let now = Date()

        let context = try makeContext()
        let aggregate = try statisticsCache.statistics(in: context, now: now)

        let statistics = LibraryStatisticsEntity(
            trackCount: aggregate.trackCount,
            albumCount: aggregate.albumCount,
            artistCount: aggregate.artistCount,
            playlistCount: aggregate.playlistCount,
            totalDuration: aggregate.totalDuration,
            totalFileSize: aggregate.totalFileSize,
            losslessTrackCount: aggregate.losslessTrackCount,
            hiResTrackCount: aggregate.hiResTrackCount
        )
        return statistics
    }

    public func uniqueGenres() async throws -> [String] {
        try makeContext().uniqueLibraryGenres()
    }

    public func track(id: UUID) async throws -> TrackEntity? {
        let context = try makeContext()
        var descriptor = FetchDescriptor<Track>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first.map(TrackEntity.init(track:))
    }

    public func lyrics(forTrack id: UUID) async throws -> String? {
        let context = try makeContext()
        var descriptor = FetchDescriptor<Track>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        descriptor.propertiesToFetch = [\Track.lyrics]
        return try context.fetch(descriptor).first?.lyrics
    }

    public func tracks(
        inGenre genre: String,
        page: Int,
        pageSize: Int,
        sort: LibrarySortOption = .titleAscending
    ) async throws -> Page<TrackEntity> {
        let context = try makeContext()
        let descriptor = FetchDescriptor<Track>(
            predicate: #Predicate<Track> { $0.genre == genre },
            sortBy: trackSortDescriptors(for: sort)
        )
        let fetch = PaginatedModelFetch(
            descriptor: descriptor,
            page: page,
            pageSize: pageSize,
            includeTotalCount: page == 0
        )
        let result = try fetch.execute(in: context)
        return Page(
            items: result.items.map(TrackEntity.init(track:)),
            hasMore: result.hasMore,
            nextPage: page + 1,
            totalCount: result.totalCount
        )
    }

    /// Every track as a Sendable entity, newest first, for Shuffle All. Runs
    /// on this actor with only the columns `TrackEntity` reads, so the main
    /// actor never materializes the library as live models.
    public func allTracksForPlayback() async throws -> [TrackEntity] {
        let context = try makeContext()
        var descriptor = FetchDescriptor<Track>(sortBy: [SortDescriptor(\.dateAdded, order: .reverse)])
        descriptor.propertiesToFetch = Self.trackEntityProperties
        var result: [TrackEntity] = []
        try context.enumerate(descriptor, batchSize: 500) { track in
            try Task.checkCancellation()
            result.append(TrackEntity(track: track))
        }
        return result
    }

    /// Every track matching `searchQuery` in `sort` order, loading only the
    /// columns `TrackEntity` reads, so playing a whole Library list does not
    /// read every cover.
    public func allTracks(searchQuery: String?, sort: LibrarySortOption) async throws -> [TrackEntity] {
        let context = try makeContext()
        var descriptor = FetchDescriptor<Track>(sortBy: trackSortDescriptors(for: sort))
        if let query = normalized(searchQuery) {
            descriptor.predicate = Self.trackSearchPredicate(for: query)
        }
        descriptor.propertiesToFetch = Self.trackEntityProperties
        var result: [TrackEntity] = []
        try context.enumerate(descriptor, batchSize: 500) { track in
            try Task.checkCancellation()
            result.append(TrackEntity(track: track))
        }
        return result
    }

    /// Hearted tracks as Sendable entities, for the Home Favorites card and a
    /// Favorites list. Only the columns `TrackEntity` reads are loaded.
    public func favoriteTracks(
        page: Int,
        pageSize: Int,
        sort: LibrarySortOption = .recentlyAdded
    ) async throws -> Page<TrackEntity> {
        let context = try makeContext()
        var descriptor = FetchDescriptor<Track>(
            predicate: #Predicate { $0.isFavorite },
            sortBy: trackSortDescriptors(for: sort)
        )
        descriptor.propertiesToFetch = Self.trackEntityProperties
        let result = try PaginatedModelFetch(descriptor: descriptor, page: page, pageSize: pageSize)
            .execute(in: context)
        return Page(items: result.items.map(TrackEntity.init(track:)), hasMore: result.hasMore, nextPage: page + 1)
    }

    public func favoriteTrackCount() async throws -> Int {
        try makeContext().fetchCount(FetchDescriptor<Track>(predicate: #Predicate { $0.isFavorite }))
    }

    nonisolated func invalidateLibraryStatisticsCache() {
        invalidationGeneration.withLock { $0 &+= 1 }
    }

    func updateStatisticsCacheTTL(_ ttl: TimeInterval) {
        statisticsCache.updateTTL(ttl)
    }

    // MARK: - Helpers

    /// The `Track` columns `TrackEntity(track:)` reads. Artwork, lyrics and
    /// bookmarks stay unloaded.
    static var trackEntityProperties: [PartialKeyPath<Track>] {
        [
            \Track.id, \Track.title, \Track.artist, \Track.album, \Track.albumArtist,
            \Track.duration, \Track.trackNumber, \Track.discNumber, \Track.genre, \Track.year,
            \Track.audioFormat, \Track.url, \Track.fileSize, \Track.bitDepth, \Track.sampleRate,
            \Track.channels, \Track.bitrate, \Track.isLossless, \Track.dateAdded,
            \Track.replayGainTrack, \Track.replayGainAlbum, \Track.unavailableCheckCount,
            \Track.unavailableSince, \Track.availabilityLastCheckedAt, \Track.isFavorite,
            \Track.playCount, \Track.lastPlayed, \Track.composer,
        ]
    }

    private typealias TrackTotals = (count: Int, plays: Int, duration: TimeInterval)

    private func trackTotals(
        in context: ModelContext,
        predicate: Predicate<Track>,
        relationship: PartialKeyPath<Track>,
        groupID: (Track) -> UUID?
    ) throws -> [UUID: TrackTotals] {
        var descriptor = FetchDescriptor<Track>(predicate: predicate)
        descriptor.propertiesToFetch = [\Track.playCount, \Track.duration, relationship]
        var totals: [UUID: TrackTotals] = [:]
        try context.enumerate(descriptor, batchSize: 500) { track in
            try Task.checkCancellation()
            guard let id = groupID(track) else { return }
            var total = totals[id, default: (0, 0, 0)]
            total.count += 1
            total.plays += track.playCount
            total.duration += track.duration
            totals[id] = total
        }
        return totals
    }

    /// Without `includingTotals` the albums' tracks are not read, and the
    /// entities report no tracks, plays or duration.
    private func albumEntities(_ albums: [Album], includingTotals: Bool = true, in context: ModelContext) throws -> [AlbumEntity] {
        guard !albums.isEmpty else { return [] }
        let ids = albums.map(\.id)
        var totals: [UUID: TrackTotals] = [:]
        if includingTotals {
            totals = try trackTotals(
                in: context,
                predicate: #Predicate { track in
                    if let album = track.albumRelation { ids.contains(album.id) } else { false }
                },
                relationship: \Track.albumRelation,
                groupID: { $0.albumRelation?.id }
            )
        }
        return albums.map { album in
            let total = totals[album.id, default: (0, 0, 0)]
            return AlbumEntity(
                id: album.id, title: album.title, albumArtist: album.albumArtist,
                trackCount: total.count, artworkSha: nil, year: album.year,
                dateAdded: album.dateAdded, playCount: total.plays, label: album.label,
                notes: album.notes, genre: album.primaryGenre,
                releaseType: album.releaseType == .unknown ? nil : album.releaseType.rawValue,
                producer: album.producer, totalDuration: includingTotals ? total.duration : nil
            )
        }
    }

    /// Without `includingTotals` the artists' tracks are not read, and the
    /// entities report no tracks or plays.
    private func artistEntities(_ artists: [Artist], includingTotals: Bool = true, in context: ModelContext) throws -> [ArtistEntity] {
        guard !artists.isEmpty else { return [] }
        let ids = artists.map(\.id)
        var totals: [UUID: TrackTotals] = [:]
        if includingTotals {
            totals = try trackTotals(
                in: context,
                predicate: #Predicate { track in
                    if let artist = track.artistRelation { ids.contains(artist.id) } else { false }
                },
                relationship: \Track.artistRelation,
                groupID: { $0.artistRelation?.id }
            )
        }
        return artists.map { artist in
            let representative = artist.albums.first
            let total = totals[artist.id, default: (0, 0, 0)]
            return ArtistEntity(
                id: artist.id, name: artist.name, sortName: artist.sortName,
                albumCount: artist.albums.count, trackCount: total.count, playCount: total.plays,
                representativeAlbumTitle: representative?.title,
                representativeAlbumArtist: representative?.albumArtist,
                biography: artist.biography, country: artist.country, genre: artist.primaryGenre
            )
        }
    }

    private func trackSortDescriptors(for sort: LibrarySortOption) -> [SortDescriptor<Track>] {
        switch sort {
        case .titleAscending:
            [SortDescriptor(\.title)]
        case .artistAscending:
            [SortDescriptor(\.artist), SortDescriptor(\.title)]
        case .recentlyAdded:
            [SortDescriptor(\.dateAdded, order: .reverse), SortDescriptor(\.title)]
        case .recentlyPlayed:
            [SortDescriptor(\.lastPlayed, order: .reverse), SortDescriptor(\.title)]
        case .mostPlayed:
            [SortDescriptor(\.playCount, order: .reverse), SortDescriptor(\.title)]
        }
    }

    private func albumSortDescriptors(for sort: LibrarySortOption) -> [SortDescriptor<Album>] {
        switch sort {
        case .titleAscending:
            [SortDescriptor(\.title)]
        case .artistAscending:
            [SortDescriptor(\.albumArtist), SortDescriptor(\.title)]
        case .recentlyAdded:
            [SortDescriptor(\.dateAdded, order: .reverse), SortDescriptor(\.title)]
        case .recentlyPlayed, .mostPlayed:
            [SortDescriptor(\.title)]
        }
    }

    private func artistSortDescriptors(for sort: LibrarySortOption) -> [SortDescriptor<Artist>] {
        switch sort {
        case .titleAscending, .artistAscending, .recentlyPlayed, .mostPlayed, .recentlyAdded:
            [SortDescriptor(\.sortName)]
        }
    }

    private func playlistSortDescriptors(for sort: LibrarySortOption) -> [SortDescriptor<Playlist>] {
        switch sort {
        case .titleAscending:
            [SortDescriptor(\.name)]
        case .recentlyAdded:
            [SortDescriptor(\.dateCreated, order: .reverse), SortDescriptor(\.name)]
        case .artistAscending, .recentlyPlayed, .mostPlayed:
            [SortDescriptor(\.name)]
        }
    }

    // MARK: - Search

    /// At most this many words of a query are matched; extra words only
    /// widen the results.
    static let maximumSearchTerms = 8

    /// Every whitespace-separated word of `query` must appear, ignoring case
    /// and diacritics, in some searched field, so "artist title" finds a track
    /// whose artist holds one word and whose title holds the other. A
    /// one-word query, or a phrase inside one field, matches as before.
    static func trackSearchPredicate(for query: String) -> Predicate<Track> {
        let predicates = searchTerms(in: query).map { term in
            #Predicate<Track> { track in
                track.title.localizedStandardContains(term) ||
                    track.artist.localizedStandardContains(term) ||
                    track.album.localizedStandardContains(term) ||
                    (track.albumArtist?.localizedStandardContains(term) ?? false) ||
                    (track.genre?.localizedStandardContains(term) ?? false)
            }
        }
        return predicates.count == 1 ? predicates[0] : Predicate(all: predicates)
    }

    /// The album counterpart of `trackSearchPredicate(for:)`.
    static func albumSearchPredicate(for query: String) -> Predicate<Album> {
        let predicates = searchTerms(in: query).map { term in
            #Predicate<Album> { album in
                album.title.localizedStandardContains(term) ||
                    album.albumArtist.localizedStandardContains(term)
            }
        }
        return predicates.count == 1 ? predicates[0] : Predicate(all: predicates)
    }

    /// The artist counterpart of `trackSearchPredicate(for:)`.
    static func artistSearchPredicate(for query: String) -> Predicate<Artist> {
        let predicates = searchTerms(in: query).map { term in
            #Predicate<Artist> { artist in
                artist.name.localizedStandardContains(term) ||
                    artist.sortName.localizedStandardContains(term)
            }
        }
        return predicates.count == 1 ? predicates[0] : Predicate(all: predicates)
    }

    /// The playlist counterpart of `trackSearchPredicate(for:)`.
    static func playlistSearchPredicate(for query: String) -> Predicate<Playlist> {
        let predicates = searchTerms(in: query).map { term in
            #Predicate<Playlist> { playlist in
                playlist.name.localizedStandardContains(term) ||
                    (playlist.playlistDescription?.localizedStandardContains(term) ?? false)
            }
        }
        return predicates.count == 1 ? predicates[0] : Predicate(all: predicates)
    }

    /// The distinct words of a trimmed, non-empty query, in order.
    static func searchTerms(in query: String) -> [String] {
        var seen = Set<String>()
        let terms = query
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { seen.insert($0.lowercased()).inserted }
        return Array(terms.prefix(maximumSearchTerms))
    }

    private func makeContext() throws -> ModelContext {
        try Task.checkCancellation()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    private func normalized(_ query: String?) -> String? {
        guard let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return query.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
