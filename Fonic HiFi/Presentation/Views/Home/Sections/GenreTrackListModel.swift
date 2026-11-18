//
//  GenreTrackListModel.swift
//  Fonic HiFi
//
//  Pages one genre's tracks through LibraryRepository, so the Home genre sheet
//  never loads the whole genre as live models on the main actor.
//

import Foundation
import OSLog

@MainActor
final class GenreTrackListModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
    }

    let genre: String
    @Published private(set) var tracks: [TrackEntity] = []
    @Published private(set) var totalCount: Int?
    @Published private(set) var phase: Phase = .loading
    @Published private(set) var isLoadingMore = false
    @Published private(set) var pageFailed = false
    @Published private(set) var sort: LibrarySortOption = .titleAscending

    private let repository: any LibraryRepository
    private let pageSize: Int
    private let prefetchThreshold: Int
    private var nextPage = 0
    private var hasMore = false
    /// Advanced by every reload, so a page that finishes after the sort
    /// changed is dropped.
    private var generation: UInt = 0
    private let logger = Log.logger(.library)

    init(
        genre: String,
        repository: any LibraryRepository,
        configuration: LibraryPaginationConfiguration = .init()
    ) {
        self.genre = genre
        self.repository = repository
        pageSize = configuration.pageSize
        prefetchThreshold = configuration.prefetchThreshold
    }

    /// Loads the first page, replacing what is shown only when it arrives.
    func reload(sort newSort: LibrarySortOption? = nil) async {
        if let newSort { sort = newSort }
        generation &+= 1
        let request = generation
        if tracks.isEmpty { phase = .loading }
        isLoadingMore = false
        pageFailed = false
        do {
            let page = try await repository.tracks(inGenre: genre, page: 0, pageSize: pageSize, sort: sort)
            guard request == generation, !Task.isCancelled else { return }
            tracks = page.items
            totalCount = page.totalCount ?? page.items.count
            nextPage = page.nextPage
            hasMore = page.hasMore
            phase = .loaded
        } catch is CancellationError {
            return
        } catch {
            guard request == generation else { return }
            logger.error("Genre tracks could not be loaded: \(error.localizedDescription, privacy: .private)")
            phase = .failed
        }
    }

    /// Fetches the next page once the row at `index` is near the end.
    func loadMoreIfNeeded(currentIndex index: Int) async {
        guard phase == .loaded, hasMore, !isLoadingMore,
              index >= tracks.count - prefetchThreshold
        else { return }
        let request = generation
        isLoadingMore = true
        pageFailed = false
        defer { if request == generation { isLoadingMore = false } }
        do {
            let page = try await repository.tracks(inGenre: genre, page: nextPage, pageSize: pageSize, sort: sort)
            guard request == generation, !Task.isCancelled else { return }
            let known = Set(tracks.map(\.id))
            tracks.append(contentsOf: page.items.filter { !known.contains($0.id) })
            nextPage = page.nextPage
            hasMore = page.hasMore
        } catch is CancellationError {
            return
        } catch {
            guard request == generation else { return }
            logger.error("More genre tracks could not be loaded: \(error.localizedDescription, privacy: .private)")
            pageFailed = true
        }
    }

    /// Every track of the genre in the current order, for Play and Shuffle,
    /// which queue the whole genre rather than the pages loaded so far.
    func allTracks() async throws -> [TrackEntity] {
        var collected: [TrackEntity] = []
        var page = 0
        while true {
            try Task.checkCancellation()
            let result = try await repository.tracks(inGenre: genre, page: page, pageSize: 500, sort: sort)
            collected.append(contentsOf: result.items)
            guard result.hasMore, !result.items.isEmpty else { return collected }
            page = result.nextPage
        }
    }
}
