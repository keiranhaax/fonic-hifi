//
//  LibraryViewModel.swift
//  Fonic HiFi
//
//  Created by Codex on 3/6/26.
//
//  SwiftUI view model that fronts the library views. This replaces the
//  @Query-driven approach that eagerly loaded entire tables on the main actor
//  and introduces real pagination via the LibraryRepository boundary.
//

import Foundation
import Observation
import OSLog
import SwiftUI

@MainActor
final class LibraryViewModel: ObservableObject {
    enum Section: CaseIterable, Hashable, Sendable {
        case tracks
        case albums
        case artists
        case playlists
    }

    enum LoadPhase: Equatable, Sendable {
        case idle
        case initial
        case pagination
    }

    /// What a section's items were loaded with. Views use it as the list's
    /// identity, so a new query or sort starts at the top while a refresh of
    /// the same content keeps the scroll position.
    struct ContentIdentity: Hashable, Sendable {
        let query: String?
        let sort: LibrarySortOption
    }

    @Published private(set) var tracks: [TrackEntity] = []
    @Published private(set) var albums: [AlbumEntity] = []
    @Published private(set) var artists: [ArtistEntity] = []
    @Published private(set) var playlists: [PlaylistEntity] = []
    @Published private(set) var statistics: LibraryStatisticsEntity?
    @Published private(set) var sortOptions: [Section: LibrarySortOption] = [
        .tracks: .recentlyAdded,
        .albums: .titleAscending,
        .artists: .titleAscending,
        .playlists: .titleAscending,
    ]
    @Published var lastError: LibraryViewModelError?
    /// The latest fetch failure per section. Unlike `lastError`, a later
    /// statistics failure or another section's failure never hides it, and a
    /// new request for the section clears it.
    @Published private(set) var sectionErrors: [Section: LibraryViewModelError] = [:]
    @Published private var loadPhases: [Section: LoadPhase] = [:]

    /// The query, sort and library revision a request loads.
    private struct RequestTarget: Equatable, Sendable {
        let query: String?
        let sort: LibrarySortOption
        /// `nil` when the caller does not track library revisions.
        let libraryRevision: UInt64?
        /// False for Search, whose album and artist rows show no track, play
        /// or duration totals, so its pages skip computing them.
        var includesTotals = true

        var identity: ContentIdentity {
            ContentIdentity(query: query, sort: sort)
        }
    }

    private struct PaginationState<Item: Sendable> {
        var items: [Item] = []
        /// The next page to request, in units of the configured page size.
        var nextPage: Int = 0
        var hasMore: Bool = true
        /// What `items` were loaded with, or what a failed first page asked
        /// for; `nil` until either happens.
        var loaded: RequestTarget?
        /// False after a failed first page: its empty list proves nothing
        /// about the section being empty.
        var isCommitted = true
    }

    private struct FailedRequest {
        let target: RequestTarget
        let isFirstPage: Bool
    }

    private var trackState = PaginationState<TrackEntity>()
    private var albumState = PaginationState<AlbumEntity>()
    private var artistState = PaginationState<ArtistEntity>()
    private var playlistState = PaginationState<PlaylistEntity>()
    private var requestGenerations: [Section: UInt] = [:]
    private var requestCancellations: [Section: @MainActor () -> Void] = [:]
    /// First-page requests in flight, so a repeated refresh joins rather than restarts them.
    private var pendingTargets: [Section: RequestTarget] = [:]
    private var failedRequests: [Section: FailedRequest] = [:]
    /// The newest library revision a caller reported.
    private var libraryRevision: UInt64?

    private let configuration: LibraryPaginationConfiguration
    private let repository: LibraryRepository
    private let sortPreferences: LibrarySortPreferences?
    private let logger = Log.logger(.library)

    /// - Parameter sortPreferences: Where the Library keeps each section's
    ///   sort across launches; `nil` for a screen, such as Search, whose sort
    ///   is not the listener's Library choice.
    init(
        repository: LibraryRepository,
        configuration: LibraryPaginationConfiguration = .init(),
        sortPreferences: LibrarySortPreferences? = nil
    ) {
        self.configuration = configuration
        self.repository = repository
        self.sortPreferences = sortPreferences
        for section in Section.allCases {
            if let saved = sortPreferences?.sort(for: section) {
                sortOptions[section] = saved
            }
        }
    }

    // MARK: - Public API

    /// Reloads the section's first page. The current items stay visible until
    /// the replacement commits.
    func refresh(section: Section, query: String?) async {
        await loadFirstPage(section: section, target: target(for: section, query: normalized(query)))
    }

    /// Reloads the section in the background, keeping its items and scroll
    /// position until the replacement commits, for example when the listener
    /// returns to the tab or switches sections. Play counts, last-played
    /// dates, favorites and playlist counts change without a library revision,
    /// so a section that looks current is still fetched again; only a request
    /// already in flight for the same query, sort and revision is joined.
    func refreshInBackground(section: Section, query: String?, libraryRevision revision: UInt64) async {
        libraryRevision = max(libraryRevision ?? revision, revision)
        let target = RequestTarget(
            query: normalized(query),
            sort: currentSort(for: section),
            libraryRevision: revision
        )
        if loadPhase(for: section) == .initial, pendingTargets[section] == target {
            return
        }
        await loadFirstPage(section: section, target: target)
    }

    /// Reloads one section with the query and sort it was last loaded with,
    /// for example after a playlist edit, leaving the other sections alone.
    func reload(section: Section) async {
        let query = pendingTargets[section]?.query ?? state(for: section).loaded?.query
        await loadFirstPage(section: section, target: target(for: section, query: query))
    }

    /// Repeats the section's last failed request: its first page, or the next
    /// page after the items already shown.
    func retry(section: Section) async {
        guard let failed = failedRequests[section] else {
            await reload(section: section)
            return
        }
        if failed.isFirstPage {
            await loadFirstPage(section: section, target: target(for: section, query: failed.target.query))
        } else {
            await loadNextPage(section: section)
        }
    }

    func loadNextPageIfNeeded(section: Section, currentItemIndex: Int, query: String?) async {
        let state = state(for: section)
        guard state.hasMore else { return }
        guard loadPhase(for: section) == .idle else { return }
        guard state.loaded?.identity == ContentIdentity(query: normalized(query), sort: currentSort(for: section)) else {
            return
        }

        let thresholdIndex = max(0, state.count - configuration.prefetchThreshold)
        if currentItemIndex >= thresholdIndex {
            await loadNextPage(section: section)
        }
    }

    func loadPhase(for section: Section) -> LoadPhase {
        loadPhases[section] ?? .idle
    }

    func error(for section: Section) -> LibraryViewModelError? {
        sectionErrors[section]
    }

    /// The search query the section's current items were loaded with.
    func query(for section: Section) -> String? {
        state(for: section).loaded?.query
    }

    /// The query and sort the section's current items were loaded with, or
    /// `nil` before its first page commits.
    func contentIdentity(for section: Section) -> ContentIdentity? {
        state(for: section).loaded?.identity
    }

    /// Whether a first page has committed for the section. A failed first
    /// page has not, so a retry shows loading rather than an empty section.
    func hasLoaded(_ section: Section) -> Bool {
        let state = state(for: section)
        return state.loaded != nil && state.isCommitted
    }

    func currentSort(for section: Section) -> LibrarySortOption {
        sortOptions[section] ?? LibrarySortOption.defaultOption(for: section.librarySection)
    }

    func setSort(_ option: LibrarySortOption, for section: Section) async {
        guard LibrarySortOption.options(for: section.librarySection).contains(option) else { return }
        guard currentSort(for: section) != option else { return }

        sortOptions[section] = option
        sortPreferences?.setSort(option, for: section)
        let query = pendingTargets[section]?.query ?? state(for: section).loaded?.query
        await loadFirstPage(section: section, target: target(for: section, query: query))
    }

    func albumTracks(albumId: UUID) async throws -> [TrackEntity] {
        try await repository.tracks(inAlbum: albumId)
    }

    /// Detail queries do not replace the paginated Library tab's visible state.
    func albumDetails(id: UUID) async throws -> AlbumEntity? {
        try await repository.album(id: id)
    }

    func artistDetails(id: UUID) async throws -> ArtistEntity? {
        try await repository.artist(id: id)
    }

    func albums(by artist: String) async throws -> [AlbumEntity] {
        try await repository.albums(by: artist)
    }

    func tracks(by artist: String) async throws -> [TrackEntity] {
        try await repository.tracks(by: artist)
    }

    /// Every track in the Tracks section's list, in its current search and
    /// sort, for a row tap that plays the whole list. The loaded items serve
    /// when every page is loaded; otherwise the repository reads the rest off
    /// the main actor.
    func allTracksForPlayback() async throws -> [TrackEntity] {
        let state = state(for: .tracks)
        guard let loaded = state.loaded, state.hasMore else { return tracks }
        return try await repository.allTracks(searchQuery: loaded.query, sort: loaded.sort)
    }

    /// Search can keep the previous query visible while replacement pages load.
    func tracksForSearchPlayback(query: String) async throws -> [TrackEntity] {
        guard let query = normalized(query) else { return [] }
        if state(for: .tracks).loaded?.query == query {
            return try await allTracksForPlayback()
        }
        return try await repository.allTracks(searchQuery: query, sort: .titleAscending)
    }

    func hasMoreResults(in section: Section) -> Bool {
        state(for: section).hasMore
    }

    /// Empties every section, for a search screen that starts over.
    func clearSearch() {
        for section in Section.allCases {
            cancelRequest(for: section)
            resetState(for: section)
        }
        resetErrors()
    }

    /// Loads every section's first page for the Search tab. Its pages, their
    /// next pages and retries leave out album and artist totals.
    func search(_ query: String) async {
        guard !Task.isCancelled else { return }
        clearSearch()
        guard let query = normalized(query) else { return }
        for section in Section.allCases { sortOptions[section] = .titleAscending }
        async let tracks: Void = loadSearchResults(section: .tracks, query: query)
        async let albums: Void = loadSearchResults(section: .albums, query: query)
        async let artists: Void = loadSearchResults(section: .artists, query: query)
        async let playlists: Void = loadSearchResults(section: .playlists, query: query)
        _ = await (tracks, albums, artists, playlists)
    }

    /// Stops the section's request. Items already shown stay.
    func cancelRequest(for section: Section) {
        requestCancellations.removeValue(forKey: section)?()
        pendingTargets[section] = nil
        requestGenerations[section, default: 0] &+= 1
        loadPhases[section] = .idle
    }

    func ensureStatisticsLoaded() async {
        guard statistics == nil else { return }
        await loadStatistics()
    }

    /// Loads fresh statistics after the library changed; `ensureStatisticsLoaded`
    /// keeps its first result.
    func reloadStatistics() async {
        await loadStatistics()
    }

    private func loadStatistics() async {
        do {
            let loaded = try await repository.libraryStatistics()
            guard !Task.isCancelled else { return }
            statistics = loaded
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            let wrapped = LibraryViewModelError.statistics(error.localizedDescription)
            lastError = wrapped
            logger.error("Failed to load library statistics: \(error.localizedDescription, privacy: .private)")
        }
    }

    func resetErrors() {
        lastError = nil
        sectionErrors = [:]
        failedRequests = [:]
    }

    // MARK: - Internal Fetching

    /// A reload, retry or sort change keeps whether the section's items carry totals.
    private func target(for section: Section, query: String?) -> RequestTarget {
        RequestTarget(
            query: query?.isEmpty == true ? nil : query,
            sort: currentSort(for: section),
            libraryRevision: libraryRevision,
            includesTotals: (pendingTargets[section] ?? state(for: section).loaded)?.includesTotals ?? true
        )
    }

    private func loadSearchResults(section: Section, query: String) async {
        var target = target(for: section, query: query)
        target.includesTotals = false
        await loadFirstPage(section: section, target: target)
    }

    /// Replaces the section's items with a fresh first page. A refresh of the
    /// same query and sort reloads every page already shown in one request,
    /// so the list keeps its length and the listener's place in it.
    private func loadFirstPage(section: Section, target: RequestTarget) async {
        guard !Task.isCancelled else { return }
        cancelRequest(for: section)

        let state = state(for: section)
        let loadedPages = state.loaded?.identity == target.identity ? max(1, state.nextPage) : 1
        pendingTargets[section] = target
        await request(section: section, target: target, page: 0, pageCount: loadedPages)
    }

    private func loadNextPage(section: Section) async {
        guard !Task.isCancelled else { return }
        guard loadPhase(for: section) == .idle else { return }
        let state = state(for: section)
        guard state.hasMore, let loaded = state.loaded else { return }
        await request(section: section, target: loaded, page: state.nextPage, pageCount: 1)
    }

    private typealias PageLoader<Item: Sendable> = @Sendable (
        _ page: Int, _ pageSize: Int, _ query: String?, _ sort: LibrarySortOption
    ) async throws -> Page<Item>

    /// Requests `pageCount` configured pages starting at `page`.
    private func request(section: Section, target: RequestTarget, page: Int, pageCount: Int) async {
        let repository = repository
        let includesTotals = target.includesTotals
        switch section {
        case .tracks:
            let load: PageLoader<TrackEntity> = { page, pageSize, query, sort in
                try await repository.tracks(page: page, pageSize: pageSize, searchQuery: query, sort: sort)
            }
            await request(section: section, state: \.trackState, published: \.tracks, target: target, page: page, pageCount: pageCount, load: load)
        case .albums:
            let load: PageLoader<AlbumEntity> = { page, pageSize, query, sort in
                try await repository.albums(page: page, pageSize: pageSize, searchQuery: query, sort: sort, includingTotals: includesTotals)
            }
            await request(section: section, state: \.albumState, published: \.albums, target: target, page: page, pageCount: pageCount, load: load)
        case .artists:
            let load: PageLoader<ArtistEntity> = { page, pageSize, query, sort in
                try await repository.artists(page: page, pageSize: pageSize, searchQuery: query, sort: sort, includingTotals: includesTotals)
            }
            await request(section: section, state: \.artistState, published: \.artists, target: target, page: page, pageCount: pageCount, load: load)
        case .playlists:
            let load: PageLoader<PlaylistEntity> = { page, pageSize, query, sort in
                try await repository.playlists(page: page, pageSize: pageSize, searchQuery: query, sort: sort)
            }
            await request(section: section, state: \.playlistState, published: \.playlists, target: target, page: page, pageCount: pageCount, load: load)
        }
    }

    private func request<Item: Sendable>(
        section: Section,
        state stateKeyPath: ReferenceWritableKeyPath<LibraryViewModel, PaginationState<Item>>,
        published publishedKeyPath: ReferenceWritableKeyPath<LibraryViewModel, [Item]>,
        target: RequestTarget,
        page: Int,
        pageCount: Int,
        load: @escaping PageLoader<Item>
    ) async {
        let generation = nextRequestGeneration(for: section)
        if sectionErrors[section] != nil {
            sectionErrors[section] = nil
        }
        failedRequests[section] = nil
        loadPhases[section] = page == 0 ? .initial : .pagination

        // One request of several pages reads the same rows as those pages
        // requested one by one, because the offset is page times page size.
        let pageSize = configuration.pageSize * pageCount
        let requestPage = page / pageCount
        let task = Task { try await load(requestPage, pageSize, target.query, target.sort) }
        requestCancellations[section] = { task.cancel() }

        let result: Page<Item>
        do {
            result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            finishRequest(section: section, generation: generation)
            return
        } catch {
            finishFailedRequest(
                section: section,
                generation: generation,
                error: error,
                request: FailedRequest(target: target, isFirstPage: page == 0),
                state: stateKeyPath,
                published: publishedKeyPath
            )
            return
        }

        guard requestGenerations[section] == generation else { return }
        if page == 0 {
            self[keyPath: stateKeyPath] = PaginationState(
                items: result.items,
                nextPage: pageCount,
                hasMore: result.hasMore,
                loaded: target
            )
        } else {
            guard self[keyPath: stateKeyPath].loaded == target else {
                finishRequest(section: section, generation: generation)
                return
            }
            self[keyPath: stateKeyPath].items.append(contentsOf: result.items)
            self[keyPath: stateKeyPath].nextPage = page + pageCount
            self[keyPath: stateKeyPath].hasMore = result.hasMore
        }
        self[keyPath: publishedKeyPath] = self[keyPath: stateKeyPath].items
        finishRequest(section: section, generation: generation)
    }

    private func finishFailedRequest<Item: Sendable>(
        section: Section,
        generation: UInt,
        error: Error,
        request: FailedRequest,
        state stateKeyPath: ReferenceWritableKeyPath<LibraryViewModel, PaginationState<Item>>,
        published publishedKeyPath: ReferenceWritableKeyPath<LibraryViewModel, [Item]>
    ) {
        guard requestGenerations[section] == generation else { return }
        guard !Task.isCancelled else {
            finishRequest(section: section, generation: generation)
            return
        }
        // Items loaded for another query or sort would misrepresent the
        // failed request, so the section shows the failure instead. A failed
        // refresh of the same content keeps what is already on screen.
        if request.isFirstPage, self[keyPath: stateKeyPath].loaded?.identity != request.target.identity {
            self[keyPath: stateKeyPath] = PaginationState(hasMore: false, loaded: request.target, isCommitted: false)
            self[keyPath: publishedKeyPath] = []
        }
        let wrapped = LibraryViewModelError.fetchFailed(section: section, reason: error.localizedDescription)
        lastError = wrapped
        sectionErrors[section] = wrapped
        failedRequests[section] = request
        logger.error("Failed to fetch section \(String(describing: section), privacy: .public): \(error.localizedDescription, privacy: .private)")
        finishRequest(section: section, generation: generation)
    }

    private func finishRequest(section: Section, generation: UInt) {
        guard requestGenerations[section] == generation else { return }
        requestCancellations[section] = nil
        pendingTargets[section] = nil
        loadPhases[section] = .idle
    }

    private func nextRequestGeneration(for section: Section) -> UInt {
        requestGenerations[section, default: 0] &+= 1
        return requestGenerations[section, default: 0]
    }

    private func resetState(for section: Section) {
        switch section {
        case .tracks:
            trackState = PaginationState()
            tracks = []
        case .albums:
            albumState = PaginationState()
            albums = []
        case .artists:
            artistState = PaginationState()
            artists = []
        case .playlists:
            playlistState = PaginationState()
            playlists = []
        }
    }

    private func state(for section: Section) -> (
        count: Int,
        nextPage: Int,
        hasMore: Bool,
        loaded: RequestTarget?,
        isCommitted: Bool
    ) {
        switch section {
        case .tracks:
            (trackState.items.count, trackState.nextPage, trackState.hasMore, trackState.loaded, trackState.isCommitted)
        case .albums:
            (albumState.items.count, albumState.nextPage, albumState.hasMore, albumState.loaded, albumState.isCommitted)
        case .artists:
            (artistState.items.count, artistState.nextPage, artistState.hasMore, artistState.loaded, artistState.isCommitted)
        case .playlists:
            (playlistState.items.count, playlistState.nextPage, playlistState.hasMore, playlistState.loaded, playlistState.isCommitted)
        }
    }

    private func normalized(_ query: String?) -> String? {
        guard let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return query.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension LibraryViewModel.Section {
    var librarySection: LibrarySection {
        switch self {
        case .tracks: .tracks
        case .albums: .albums
        case .artists: .artists
        case .playlists: .playlists
        }
    }
}

// MARK: - Error Handling

enum LibraryViewModelError: LocalizedError, Equatable {
    case fetchFailed(section: LibraryViewModel.Section, reason: String)
    case statistics(String)

    var errorDescription: String? {
        switch self {
        case let .fetchFailed(.tracks, reason):
            String(localized: "Failed to load tracks – \(reason)")
        case let .fetchFailed(.albums, reason):
            String(localized: "Failed to load albums – \(reason)")
        case let .fetchFailed(.artists, reason):
            String(localized: "Failed to load artists – \(reason)")
        case let .fetchFailed(.playlists, reason):
            String(localized: "Failed to load playlists – \(reason)")
        case let .statistics(reason):
            String(localized: "Failed to load library statistics – \(reason)")
        }
    }
}
