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

    private struct PaginationState<Item: Sendable> {
        var items: [Item] = []
        var nextPage: Int = 0
        var hasMore: Bool = true
        var lastQuery: String?
        var lastSort: LibrarySortOption = .recentlyAdded
    }

    private var trackState = PaginationState<TrackEntity>()
    private var albumState = PaginationState<AlbumEntity>()
    private var artistState = PaginationState<ArtistEntity>()
    private var playlistState = PaginationState<PlaylistEntity>()
    private var requestGenerations: [Section: UInt] = [:]
    private var requestTasks: [Section: Task<Void, Never>] = [:]

    private let configuration: LibraryPaginationConfiguration
    private let repository: LibraryRepository
    private let logger = Log.logger(.library)

    init(repository: LibraryRepository, configuration: LibraryPaginationConfiguration = .init()) {
        self.configuration = configuration
        self.repository = repository
    }

    // MARK: - Public API

    func refresh(section: Section, query: String?) async {
        await fetch(section: section, query: normalized(query), reset: true)
    }

    /// Reloads one section with the query and sort it was last loaded with,
    /// for example after a playlist edit, leaving the other sections alone.
    func reload(section: Section) async {
        await fetch(section: section, query: state(for: section).lastQuery, reset: true)
    }

    func loadNextPageIfNeeded(section: Section, currentItemIndex: Int, query: String?) async {
        let state = state(for: section)
        guard state.hasMore else { return }
        guard loadPhase(for: section) == .idle else { return }
        guard state.lastQuery == normalized(query) else { return }
        guard state.lastSort == currentSort(for: section) else { return }

        let thresholdIndex = max(0, state.count - configuration.prefetchThreshold)
        if currentItemIndex >= thresholdIndex {
            await fetch(section: section, query: normalized(query), reset: false)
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
        state(for: section).lastQuery
    }

    func currentSort(for section: Section) -> LibrarySortOption {
        sortOptions[section] ?? LibrarySortOption.defaultOption(for: section.librarySection)
    }

    func setSort(_ option: LibrarySortOption, for section: Section) async {
        guard LibrarySortOption.options(for: section.librarySection).contains(option) else { return }
        guard currentSort(for: section) != option else { return }

        sortOptions[section] = option
        await fetch(
            section: section,
            query: state(for: section).lastQuery,
            reset: true
        )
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

    func hasMoreResults(in section: Section) -> Bool {
        state(for: section).hasMore
    }

    func clearSearch() {
        for section in Section.allCases {
            cancelRequest(for: section)
            resetState(for: section, query: nil, sort: .titleAscending)
        }
        resetErrors()
    }

    func search(_ query: String) async {
        guard !Task.isCancelled else { return }
        clearSearch()
        guard let query = normalized(query) else { return }
        for section in Section.allCases { sortOptions[section] = .titleAscending }
        async let tracks: Void = refresh(section: .tracks, query: query)
        async let albums: Void = refresh(section: .albums, query: query)
        async let artists: Void = refresh(section: .artists, query: query)
        async let playlists: Void = refresh(section: .playlists, query: query)
        _ = await (tracks, albums, artists, playlists)
    }

    func cancelRequest(for section: Section) {
        requestTasks[section]?.cancel()
        requestTasks[section] = nil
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
    }

    // MARK: - Internal Fetching

    private func fetch(section: Section, query: String?, reset: Bool) async {
        guard !Task.isCancelled else { return }
        let effectiveQuery = query?.isEmpty == true ? nil : query
        let effectiveSort = currentSort(for: section)
        let currentState = state(for: section)

        if reset || currentState.lastQuery != effectiveQuery || currentState.lastSort != effectiveSort {
            cancelRequest(for: section)
            resetState(for: section, query: effectiveQuery, sort: effectiveSort)
        } else {
            guard loadPhase(for: section) == .idle else { return }
        }

        guard state(for: section).hasMore else { return }

        let targetPage = state(for: section).nextPage
        let generation = nextRequestGeneration(for: section)
        if sectionErrors[section] != nil {
            sectionErrors[section] = nil
        }
        loadPhases[section] = targetPage == 0 ? .initial : .pagination

        let task: Task<Void, Never>
        let repository = repository
        let pageSize = configuration.pageSize
        switch section {
        case .tracks:
            task = Task { [weak self] in
                do {
                    let page = try await repository.tracks(
                        page: targetPage,
                        pageSize: pageSize,
                        searchQuery: effectiveQuery,
                        sort: effectiveSort
                    )
                    try Task.checkCancellation()
                    self?.commitTracks(
                        page,
                        targetPage: targetPage,
                        query: effectiveQuery,
                        sort: effectiveSort,
                        generation: generation
                    )
                } catch is CancellationError {
                    self?.finishCancelledRequest(section: .tracks, generation: generation)
                } catch {
                    self?.finishFailedRequest(section: .tracks, generation: generation, error: error)
                }
            }
        case .albums:
            task = Task { [weak self] in
                do {
                    let page = try await repository.albums(
                        page: targetPage,
                        pageSize: pageSize,
                        searchQuery: effectiveQuery,
                        sort: effectiveSort
                    )
                    try Task.checkCancellation()
                    self?.commitAlbums(
                        page,
                        targetPage: targetPage,
                        query: effectiveQuery,
                        sort: effectiveSort,
                        generation: generation
                    )
                } catch is CancellationError {
                    self?.finishCancelledRequest(section: .albums, generation: generation)
                } catch {
                    self?.finishFailedRequest(section: .albums, generation: generation, error: error)
                }
            }
        case .artists:
            task = Task { [weak self] in
                do {
                    let page = try await repository.artists(
                        page: targetPage,
                        pageSize: pageSize,
                        searchQuery: effectiveQuery,
                        sort: effectiveSort
                    )
                    try Task.checkCancellation()
                    self?.commitArtists(
                        page,
                        targetPage: targetPage,
                        query: effectiveQuery,
                        sort: effectiveSort,
                        generation: generation
                    )
                } catch is CancellationError {
                    self?.finishCancelledRequest(section: .artists, generation: generation)
                } catch {
                    self?.finishFailedRequest(section: .artists, generation: generation, error: error)
                }
            }
        case .playlists:
            task = Task { [weak self] in
                do {
                    let page = try await repository.playlists(
                        page: targetPage,
                        pageSize: pageSize,
                        searchQuery: effectiveQuery,
                        sort: effectiveSort
                    )
                    try Task.checkCancellation()
                    self?.commitPlaylists(
                        page,
                        targetPage: targetPage,
                        query: effectiveQuery,
                        sort: effectiveSort,
                        generation: generation
                    )
                } catch is CancellationError {
                    self?.finishCancelledRequest(section: .playlists, generation: generation)
                } catch {
                    self?.finishFailedRequest(section: .playlists, generation: generation, error: error)
                }
            }
        }

        requestTasks[section] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func commitTracks(
        _ page: Page<TrackEntity>,
        targetPage: Int,
        query: String?,
        sort: LibrarySortOption,
        generation: UInt
    ) {
        guard ownsRequest(section: .tracks, query: query, sort: sort, generation: generation) else { return }
        update(&trackState, with: page, targetPage: targetPage)
        tracks = trackState.items
        finishRequest(section: .tracks, generation: generation)
    }

    private func commitAlbums(
        _ page: Page<AlbumEntity>,
        targetPage: Int,
        query: String?,
        sort: LibrarySortOption,
        generation: UInt
    ) {
        guard ownsRequest(section: .albums, query: query, sort: sort, generation: generation) else { return }
        update(&albumState, with: page, targetPage: targetPage)
        albums = albumState.items
        finishRequest(section: .albums, generation: generation)
    }

    private func commitArtists(
        _ page: Page<ArtistEntity>,
        targetPage: Int,
        query: String?,
        sort: LibrarySortOption,
        generation: UInt
    ) {
        guard ownsRequest(section: .artists, query: query, sort: sort, generation: generation) else { return }
        update(&artistState, with: page, targetPage: targetPage)
        artists = artistState.items
        finishRequest(section: .artists, generation: generation)
    }

    private func commitPlaylists(
        _ page: Page<PlaylistEntity>,
        targetPage: Int,
        query: String?,
        sort: LibrarySortOption,
        generation: UInt
    ) {
        guard ownsRequest(section: .playlists, query: query, sort: sort, generation: generation) else { return }
        update(&playlistState, with: page, targetPage: targetPage)
        playlists = playlistState.items
        finishRequest(section: .playlists, generation: generation)
    }

    private func ownsRequest(
        section: Section,
        query: String?,
        sort: LibrarySortOption,
        generation: UInt
    ) -> Bool {
        requestGenerations[section] == generation &&
            state(for: section).lastQuery == query &&
            state(for: section).lastSort == sort
    }

    private func update<Item: Sendable>(
        _ state: inout PaginationState<Item>,
        with page: Page<Item>,
        targetPage: Int
    ) {
        if targetPage == 0 {
            state.items = page.items
        } else {
            state.items.append(contentsOf: page.items)
        }
        state.nextPage = page.nextPage
        state.hasMore = page.hasMore
    }

    private func finishCancelledRequest(section: Section, generation: UInt) {
        finishRequest(section: section, generation: generation)
    }

    private func finishFailedRequest(section: Section, generation: UInt, error: Error) {
        guard requestGenerations[section] == generation else { return }
        guard !Task.isCancelled else {
            finishRequest(section: section, generation: generation)
            return
        }
        let wrapped = LibraryViewModelError.fetchFailed(section: section, reason: error.localizedDescription)
        lastError = wrapped
        sectionErrors[section] = wrapped
        logger.error("Failed to fetch section \(String(describing: section), privacy: .public): \(error.localizedDescription, privacy: .private)")
        finishRequest(section: section, generation: generation)
    }

    private func finishRequest(section: Section, generation: UInt) {
        guard requestGenerations[section] == generation else { return }
        requestTasks[section] = nil
        loadPhases[section] = .idle
    }

    private func nextRequestGeneration(for section: Section) -> UInt {
        requestGenerations[section, default: 0] &+= 1
        return requestGenerations[section, default: 0]
    }

    private func resetState(for section: Section, query: String?, sort: LibrarySortOption) {
        switch section {
        case .tracks:
            trackState = PaginationState(lastQuery: query, lastSort: sort)
            tracks = []
        case .albums:
            albumState = PaginationState(lastQuery: query, lastSort: sort)
            albums = []
        case .artists:
            artistState = PaginationState(lastQuery: query, lastSort: sort)
            artists = []
        case .playlists:
            playlistState = PaginationState(lastQuery: query, lastSort: sort)
            playlists = []
        }
    }

    private func state(for section: Section) -> (
        count: Int,
        nextPage: Int,
        hasMore: Bool,
        lastQuery: String?,
        lastSort: LibrarySortOption
    ) {
        switch section {
        case .tracks:
            (
                trackState.items.count,
                trackState.nextPage,
                trackState.hasMore,
                trackState.lastQuery,
                trackState.lastSort
            )
        case .albums:
            (
                albumState.items.count,
                albumState.nextPage,
                albumState.hasMore,
                albumState.lastQuery,
                albumState.lastSort
            )
        case .artists:
            (
                artistState.items.count,
                artistState.nextPage,
                artistState.hasMore,
                artistState.lastQuery,
                artistState.lastSort
            )
        case .playlists:
            (
                playlistState.items.count,
                playlistState.nextPage,
                playlistState.hasMore,
                playlistState.lastQuery,
                playlistState.lastSort
            )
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
        case let .fetchFailed(section, reason):
            "Failed to load \(section.displayName) – \(reason)"
        case let .statistics(reason):
            "Failed to load library statistics – \(reason)"
        }
    }
}

private extension LibraryViewModel.Section {
    var displayName: String {
        switch self {
        case .tracks: "tracks"
        case .albums: "albums"
        case .artists: "artists"
        case .playlists: "playlists"
        }
    }
}
