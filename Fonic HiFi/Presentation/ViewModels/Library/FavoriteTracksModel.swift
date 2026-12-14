import Foundation

/// The Library's Favorites list: hearted tracks, a page at a time, refreshed
/// in place when the library changes.
@MainActor
final class FavoriteTracksModel: ObservableObject {
    typealias PageLoader = @Sendable (_ page: Int, _ pageSize: Int) async throws -> Page<TrackEntity>

    @Published private(set) var tracks: [TrackEntity] = []
    /// Whether a first page has arrived, so an empty list means no favorites.
    @Published private(set) var hasLoaded = false
    @Published private(set) var failure: String?

    private var nextPage = 0
    private var hasMore = true
    private var isLoading = false
    private var generation: UInt = 0
    private let pageSize: Int
    private let load: PageLoader

    init(pageSize: Int = 100, load: @escaping PageLoader) {
        self.pageSize = pageSize
        self.load = load
    }

    /// Reloads every page shown so far in one request, keeping the rows on
    /// screen until it returns, so the list keeps its length and position.
    func refresh() async {
        generation &+= 1
        let request = generation
        let pages = max(1, nextPage)
        isLoading = true
        do {
            let page = try await load(0, pageSize * pages)
            guard request == generation else { return }
            tracks = page.items
            nextPage = pages
            hasMore = page.hasMore
            failure = nil
        } catch is CancellationError {
            // A cancelled request has shown nothing about the list: one that
            // has not loaded stays unloaded instead of reading as empty.
            if request == generation { isLoading = false }
            return
        } catch {
            guard request == generation else { return }
            failure = error.localizedDescription
        }
        hasLoaded = true
        isLoading = false
    }

    /// Try Again under the rows: reloads what is shown, then asks for the
    /// next page, which is the request that failed while scrolling.
    func retry() async {
        failure = nil
        await refresh()
        guard failure == nil, !Task.isCancelled else { return }
        await loadNextPageIfNeeded(currentIndex: tracks.count - 1)
    }

    func loadNextPageIfNeeded(currentIndex: Int) async {
        guard hasMore, !isLoading, currentIndex >= tracks.count - 10 else { return }
        generation &+= 1
        let request = generation
        isLoading = true
        defer { if request == generation { isLoading = false } }
        do {
            let page = try await load(nextPage, pageSize)
            guard request == generation else { return }
            tracks.append(contentsOf: page.items)
            nextPage += 1
            hasMore = page.hasMore
            failure = nil
        } catch {
            guard request == generation, !(error is CancellationError) else { return }
            failure = error.localizedDescription
        }
    }

    /// Every favorite in list order, for playing the whole list rather than
    /// the pages loaded so far.
    func allForPlayback() async throws -> [TrackEntity] {
        guard hasLoaded, hasMore else { return tracks }
        var all: [TrackEntity] = []
        var page = 0
        while true {
            try Task.checkCancellation()
            let next = try await load(page, 500)
            all.append(contentsOf: next.items)
            guard next.hasMore, !next.items.isEmpty else { return all }
            page += 1
        }
    }
}
