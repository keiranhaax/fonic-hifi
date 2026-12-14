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
    /// A refresh of the rows on screen failed. The rows are kept, but their
    /// page offsets may be stale, so paging waits until `reload()` succeeds.
    @Published private(set) var refreshFailed = false
    @Published private(set) var sort: LibrarySortOption = .titleAscending
    /// The order the rows on screen were loaded in. It trails `sort` while a
    /// newly chosen order is still loading.
    @Published private(set) var loadedSort: LibrarySortOption = .titleAscending
    /// A newly chosen order could not be loaded. The rows, `sort` and Play
    /// stay with the order still shown until the listener picks again.
    @Published private(set) var sortChangeFailed = false

    private let repository: any LibraryRepository
    private let pageSize: Int
    private let prefetchThreshold: Int
    private var nextPage = 0
    private var hasMore = false
    /// The next-page fetch. It belongs to the model, not to the row that asked
    /// for it, so a row scrolling away cannot drop a fetched page and stall paging.
    private var pageTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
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

    /// Replaces the list when the new items arrive. A new sort starts again at
    /// the first page. A refresh in the same order (a library change) reloads
    /// every page already shown, and a page still loading, in one request,
    /// so the list keeps its length and the listener's place in it.
    func reload(sort newSort: LibrarySortOption? = nil) async {
        let isRefresh = newSort == nil || newSort == sort
        if let newSort { sort = newSort }
        let pageCount = isRefresh ? max(1, nextPage + (pageTask == nil ? 0 : 1)) : 1
        generation &+= 1
        let request = generation
        pageTask?.cancel()
        pageTask = nil
        if tracks.isEmpty { phase = .loading }
        isLoadingMore = false
        pageFailed = false
        do {
            let page = try await repository.tracks(
                inGenre: genre,
                page: 0,
                pageSize: pageSize * pageCount,
                sort: sort
            )
            guard request == generation, !Task.isCancelled else { return }
            tracks = page.items
            loadedSort = sort
            totalCount = page.totalCount ?? page.items.count
            nextPage = pageCount
            hasMore = page.hasMore
            phase = .loaded
            refreshFailed = false
        } catch is CancellationError {
            return
        } catch {
            guard request == generation else { return }
            logger.error("Genre tracks could not be loaded: \(error.localizedDescription, privacy: .private)")
            if !tracks.isEmpty, sort != loadedSort {
                // The rows on screen are still in the previous order, so the
                // sort label, paging and Play go back to it.
                sort = loadedSort
                sortChangeFailed = true
            } else if tracks.isEmpty {
                phase = .failed
            } else {
                // The rows on screen stay until a reload succeeds. The footer's
                // retry reloads them, whether or not more pages remain.
                refreshFailed = true
            }
        }
    }

    /// The listener has seen that the new order could not be loaded.
    func acknowledgeSortFailure() {
        sortChangeFailed = false
    }

    /// Refreshes after a library change. Bursts (an import, enrichment, a run
    /// of menu actions) collapse into one reload after a short pause.
    func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                return
            }
            await self?.reload()
        }
    }

    /// Fetches the next page once the row at `index` is near the end. A caller
    /// that is cancelled stops waiting, but the fetch still lands; a caller
    /// arriving while a page is pending waits for it.
    func loadMoreIfNeeded(currentIndex index: Int) async {
        if let pageTask {
            await pageTask.value
            return
        }
        // No paging while a re-sort is pending: its page would be in the new
        // order and would stay appended if the re-sort then failed.
        guard phase == .loaded, sort == loadedSort, !refreshFailed, hasMore, index >= tracks.count - prefetchThreshold else { return }
        let request = generation
        isLoadingMore = true
        pageFailed = false
        let task = Task { [weak self] in
            guard let self else { return }
            await fetchNextPage(request: request)
        }
        pageTask = task
        await task.value
    }

    private func fetchNextPage(request: UInt) async {
        defer {
            if request == generation {
                isLoadingMore = false
                pageTask = nil
            }
        }
        do {
            let page = try await repository.tracks(inGenre: genre, page: nextPage, pageSize: pageSize, sort: sort)
            guard request == generation else { return }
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

    /// The sort menu's localized name for `option`.
    nonisolated static func sortTitle(_ option: LibrarySortOption) -> LocalizedStringResource {
        switch option {
        case .titleAscending: LocalizedStringResource("Title", comment: "Genre track sort: by title")
        case .artistAscending: LocalizedStringResource("Artist", comment: "Genre track sort: by artist")
        case .recentlyAdded: LocalizedStringResource("Recently Added", comment: "Genre track sort: newest first")
        case .recentlyPlayed: LocalizedStringResource("Recently Played", comment: "Genre track sort: last played first")
        case .mostPlayed: LocalizedStringResource("Most Played", comment: "Genre track sort: most plays first")
        }
    }

    /// Every track of the genre in the order of the rows on screen, for Play
    /// and Shuffle, which queue the whole genre rather than the pages loaded
    /// so far. The order is read once, so a sort change while the pages load
    /// cannot mix orders.
    func allTracks() async throws -> [TrackEntity] {
        let order = loadedSort
        var collected: [TrackEntity] = []
        var page = 0
        while true {
            try Task.checkCancellation()
            let result = try await repository.tracks(inGenre: genre, page: page, pageSize: 500, sort: order)
            collected.append(contentsOf: result.items)
            guard result.hasMore, !result.items.isEmpty else { return collected }
            page = result.nextPage
        }
    }
}
