@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class GenreTrackListModelTests: XCTestCase {
    private func makeRepository(jazzTitles: [String], otherGenre: Int = 2) throws -> SwiftDataLibraryRepository {
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        for (index, title) in jazzTitles.enumerated() {
            let track = Track(
                url: URL(fileURLWithPath: "/tmp/jazz-\(index).flac"),
                title: title,
                artist: "Artist \(jazzTitles.count - index)",
                audioFormat: "FLAC"
            )
            track.genre = "Jazz"
            container.mainContext.insert(track)
        }
        for index in 0 ..< otherGenre {
            let track = Track(
                url: URL(fileURLWithPath: "/tmp/rock-\(index).flac"),
                title: "Rock \(index)",
                artist: "Artist",
                audioFormat: "FLAC"
            )
            track.genre = "Rock"
            container.mainContext.insert(track)
        }
        try container.mainContext.save()
        return SwiftDataLibraryRepository(container: container)
    }

    private func makeModel(_ repository: any LibraryRepository, pageSize: Int = 2) -> GenreTrackListModel {
        GenreTrackListModel(
            genre: "Jazz",
            repository: repository,
            configuration: LibraryPaginationConfiguration(pageSize: pageSize, prefetchThreshold: 1)
        )
    }

    /// P-LIB-03: a cancelled row cannot lose its page and refresh retries preserve the loaded prefix.
    func testGenrePagesSurviveCancelledRowsAndFailedRefreshes() async {
        await forAll(cases: 25, { rng in
            (Int.random(in: 3 ... 18, using: &rng), Int.random(in: 1 ... 5, using: &rng), Bool.random(using: &rng))
        }) { input in
            let (count, size, cancel) = input
            let titles = (0 ..< count).map { String(format: "Song %02d", $0) }
            let repository = SortFailingRepository(base: try self.makeRepository(jazzTitles: titles.reversed()), failingSort: .artistAscending)
            let model = self.makeModel(repository, pageSize: size)
            await model.reload()
            for end in stride(from: size, to: count, by: size) {
                let row = Task { await model.loadMoreIfNeeded(currentIndex: end - 1) }
                if cancel { row.cancel() }
                await row.value
                let visible = Array(titles.prefix(end + size))
                try require(model.tracks.map(\.title) == visible, "page missing or duplicated")
                await repository.failNextRefresh()
                await model.reload()
                try require(model.refreshFailed && model.tracks.map(\.title) == visible, "failed refresh changed rows")
                await model.loadMoreIfNeeded(currentIndex: visible.count - 1)
                try require(model.tracks.map(\.title) == visible, "stale paging resumed before retry")
                await model.reload()
                try require(!model.refreshFailed && model.tracks.map(\.title) == visible, "retry lost a loaded page")
            }
            try require(model.tracks.map(\.title) == titles, "incomplete genre")
        }
    }

    func testCancellationWhileLoadingAndRefreshingDoesNotDuplicateGenreRows() async {
        await forAll(cases: 16, { rng in
            (Int.random(in: 1 ... 4, using: &rng), Bool.random(using: &rng))
        }) { input in
            let (size, refresh) = input
            let titles = (0 ..< size * 3).map { String(format: "Song %02d", $0) }
            let held = self.expectation(description: "Genre page requested")
            let repository = PageHoldingRepository(
                base: try self.makeRepository(jazzTitles: titles.reversed()), onHold: { held.fulfill() }
            )
            let model = self.makeModel(repository, pageSize: size)
            await model.reload()
            let row = Task { await model.loadMoreIfNeeded(currentIndex: size - 1) }
            await self.fulfillment(of: [held], timeout: 5)
            row.cancel()
            if refresh { await model.reload() }
            await repository.releaseHeldPage()
            await row.value
            try require(model.tracks.map(\.title) == Array(titles.prefix(2 * size)), "cancelled caller lost or duplicated a page")
            await model.loadMoreIfNeeded(currentIndex: 2 * size - 1)
            try require(model.tracks.map(\.title) == titles, "paging did not resume at the next offset")
        }
    }

    func testFirstPageShowsOnlyTheGenreWithItsTotal() async throws {
        let model = makeModel(try makeRepository(jazzTitles: ["C", "A", "E", "B", "D"]))

        await model.reload()

        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.tracks.map(\.title), ["A", "B"])
        XCTAssertEqual(model.totalCount, 5)
    }

    func testRowsNearTheEndLoadTheNextPage() async throws {
        let model = makeModel(try makeRepository(jazzTitles: ["C", "A", "E", "B", "D"]))
        await model.reload()

        await model.loadMoreIfNeeded(currentIndex: 0)
        XCTAssertEqual(model.tracks.count, 2, "A row far from the end loads nothing")

        await model.loadMoreIfNeeded(currentIndex: 1)
        await model.loadMoreIfNeeded(currentIndex: 3)
        await model.loadMoreIfNeeded(currentIndex: 4)
        XCTAssertEqual(model.tracks.map(\.title), ["A", "B", "C", "D", "E"])
        XCTAssertFalse(model.isLoadingMore)
    }

    func testRowThatScrollsAwayStillDeliversItsPage() async throws {
        let model = makeModel(try makeRepository(jazzTitles: ["C", "A", "E", "B", "D"]))
        await model.reload()

        // The row's task is cancelled as it scrolls off; the page must still land.
        let row = Task { await model.loadMoreIfNeeded(currentIndex: 1) }
        row.cancel()
        await row.value

        XCTAssertEqual(model.tracks.map(\.title), ["A", "B", "C", "D"], "Paging stalled after a cancelled row")
        XCTAssertFalse(model.isLoadingMore)
        await model.loadMoreIfNeeded(currentIndex: 3)
        XCTAssertEqual(model.tracks.count, 5)
    }

    func testLibraryChangeRefreshKeepsEveryLoadedPage() async throws {
        let model = makeModel(try makeRepository(jazzTitles: ["C", "A", "E", "B", "D"]))
        await model.reload()
        await model.loadMoreIfNeeded(currentIndex: 1)
        XCTAssertEqual(model.tracks.count, 4)

        // An import or a favorite change bumps the revision; the list must not
        // shrink back to the first page.
        await model.reload()

        XCTAssertEqual(model.tracks.map(\.title), ["A", "B", "C", "D"])
        await model.loadMoreIfNeeded(currentIndex: 3)
        XCTAssertEqual(model.tracks.map(\.title), ["A", "B", "C", "D", "E"], "Paging continues after the refresh")
    }

    func testScheduledRefreshesCollapseAndKeepTheList() async throws {
        let model = makeModel(try makeRepository(jazzTitles: ["C", "A", "E", "B", "D"]))
        await model.reload()
        await model.loadMoreIfNeeded(currentIndex: 1)

        model.scheduleRefresh()
        model.scheduleRefresh()
        try await Task.sleep(for: .milliseconds(700))

        XCTAssertEqual(model.tracks.count, 4)
        XCTAssertEqual(model.phase, .loaded)
    }

    func testRefreshWhileAPageIsLoadingKeepsThatPageToo() async throws {
        let pageHeld = expectation(description: "The second page is held")
        let repository = PageHoldingRepository(
            base: try makeRepository(jazzTitles: ["C", "A", "E", "B", "D"]),
            onHold: { pageHeld.fulfill() }
        )
        let model = makeModel(repository)
        await model.reload()
        let paging = Task { await model.loadMoreIfNeeded(currentIndex: 1) }
        await fulfillment(of: [pageHeld], timeout: 5)
        XCTAssertTrue(model.isLoadingMore)

        // A library change lands while the second page is still loading.
        await model.reload()

        XCTAssertEqual(model.tracks.map(\.title), ["A", "B", "C", "D"], "The page that was loading belongs to the refresh")
        XCTAssertFalse(model.isLoadingMore)
        await repository.releaseHeldPage()
        await paging.value
        XCTAssertEqual(model.tracks.map(\.title), ["A", "B", "C", "D"], "The superseded page is dropped")

        await model.loadMoreIfNeeded(currentIndex: 3)
        XCTAssertEqual(model.tracks.map(\.title), ["A", "B", "C", "D", "E"], "Paging continues after the refreshed pages")
        let requests = await repository.genreRequests
        XCTAssertEqual(requests.map(\.page), [0, 1, 0, 2])
        XCTAssertEqual(requests.map(\.pageSize), [2, 2, 4, 2], "The refresh reloads the shown page and the loading one together")
    }

    func testSortNamesAreLocalizedResources() {
        XCTAssertEqual(GenreTrackListModel.sortTitle(.titleAscending).key, "Title")
        XCTAssertEqual(GenreTrackListModel.sortTitle(.recentlyPlayed).key, "Recently Played")
        XCTAssertEqual(GenreTrackListModel.sortTitle(.mostPlayed).key, "Most Played")
    }

    func testSortChangeReloadsInTheNewOrder() async throws {
        let model = makeModel(try makeRepository(jazzTitles: ["A", "B", "C"]), pageSize: 10)
        await model.reload()

        await model.reload(sort: .artistAscending)

        XCTAssertEqual(model.sort, .artistAscending)
        XCTAssertEqual(model.tracks.map(\.title), ["C", "B", "A"])
    }

    func testFailedSortChangeKeepsTheShownOrderItsLabelAndPaging() async throws {
        let repository = SortFailingRepository(
            base: try makeRepository(jazzTitles: ["C", "A", "E", "B", "D"]),
            failingSort: .artistAscending
        )
        let model = makeModel(repository)
        await model.reload()
        await model.loadMoreIfNeeded(currentIndex: 1)
        XCTAssertEqual(model.tracks.map(\.title), ["A", "B", "C", "D"])

        await model.reload(sort: .artistAscending)

        XCTAssertEqual(model.sort, .titleAscending, "The sort label and Play follow the rows still shown")
        XCTAssertEqual(model.loadedSort, .titleAscending)
        XCTAssertTrue(model.sortChangeFailed)
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.tracks.map(\.title), ["A", "B", "C", "D"])

        await model.loadMoreIfNeeded(currentIndex: 3)
        XCTAssertEqual(model.tracks.map(\.title), ["A", "B", "C", "D", "E"], "Paging continues in the shown order")

        model.acknowledgeSortFailure()
        XCTAssertFalse(model.sortChangeFailed)
    }

    func testLoadedSortFollowsTheRowsOnScreen() async throws {
        let model = makeModel(try makeRepository(jazzTitles: ["A", "B", "C"]), pageSize: 10)
        await model.reload()
        XCTAssertEqual(model.loadedSort, .titleAscending)

        await model.reload(sort: .artistAscending)

        XCTAssertEqual(model.loadedSort, .artistAscending)
        XCTAssertFalse(model.sortChangeFailed)
    }

    func testPlayAndShuffleReceiveTheWholeGenre() async throws {
        let titles = (0 ..< 7).map { String(format: "Track %02d", $0) }
        let model = makeModel(try makeRepository(jazzTitles: titles.reversed()))
        await model.reload()
        XCTAssertEqual(model.tracks.count, 2)

        let all = try await model.allTracks()

        XCTAssertEqual(all.map(\.title), titles)
    }

    func testFailedFirstPageIsShownAndRetryable() async {
        let model = makeModel(FailingLibraryRepository())

        await model.reload()

        XCTAssertEqual(model.phase, .failed)
        XCTAssertTrue(model.tracks.isEmpty)
    }
}

private struct FailingLibraryRepository: LibraryRepository {
    struct Failure: Error {}

    func tracks(page _: Int, pageSize _: Int, searchQuery _: String?, sort _: LibrarySortOption) async throws -> Page<TrackEntity> { throw Failure() }
    func albums(page _: Int, pageSize _: Int, searchQuery _: String?, sort _: LibrarySortOption) async throws -> Page<AlbumEntity> { throw Failure() }
    func artists(page _: Int, pageSize _: Int, searchQuery _: String?, sort _: LibrarySortOption) async throws -> Page<ArtistEntity> { throw Failure() }
    func playlists(page _: Int, pageSize _: Int, searchQuery _: String?, sort _: LibrarySortOption) async throws -> Page<PlaylistEntity> { throw Failure() }
    func tracks(inAlbum _: UUID) async throws -> [TrackEntity] { throw Failure() }
    func album(id _: UUID) async throws -> AlbumEntity? { throw Failure() }
    func artist(id _: UUID) async throws -> ArtistEntity? { throw Failure() }
    func albums(by _: String) async throws -> [AlbumEntity] { throw Failure() }
    func tracks(by _: String) async throws -> [TrackEntity] { throw Failure() }
    func recentAdditions(limit _: Int) async throws -> [TrackEntity] { throw Failure() }
    func libraryStatistics() async throws -> LibraryStatisticsEntity { throw Failure() }
    func uniqueGenres() async throws -> [String] { throw Failure() }
    func track(id _: UUID) async throws -> TrackEntity? { throw Failure() }
    func lyrics(forTrack _: UUID) async throws -> String? { throw Failure() }
    func tracks(inGenre _: String, page _: Int, pageSize _: Int, sort _: LibrarySortOption) async throws -> Page<TrackEntity> {
        throw Failure()
    }
}

/// Forwards to a real repository, but fails every genre request in one sort
/// order, so a sort change can fail while the first order keeps loading.
private actor SortFailingRepository: LibraryRepository {
    struct Failure: Error {}

    private let base: SwiftDataLibraryRepository
    private var rejectRefresh = false

    func failNextRefresh() {
        rejectRefresh = true
    }

    private let failingSort: LibrarySortOption

    init(base: SwiftDataLibraryRepository, failingSort: LibrarySortOption) {
        self.base = base
        self.failingSort = failingSort
    }

    func tracks(inGenre genre: String, page: Int, pageSize: Int, sort: LibrarySortOption) async throws -> Page<TrackEntity> {
        if page == 0 && rejectRefresh {
            rejectRefresh = false
            throw Failure()
        }

        if sort == failingSort { throw Failure() }
        return try await base.tracks(inGenre: genre, page: page, pageSize: pageSize, sort: sort)
    }

    func tracks(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<TrackEntity> {
        try await base.tracks(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func albums(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<AlbumEntity> {
        try await base.albums(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func artists(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<ArtistEntity> {
        try await base.artists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func playlists(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<PlaylistEntity> {
        try await base.playlists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func tracks(inAlbum albumId: UUID) async throws -> [TrackEntity] { try await base.tracks(inAlbum: albumId) }
    func album(id: UUID) async throws -> AlbumEntity? { try await base.album(id: id) }
    func artist(id: UUID) async throws -> ArtistEntity? { try await base.artist(id: id) }
    func albums(by artist: String) async throws -> [AlbumEntity] { try await base.albums(by: artist) }
    func tracks(by artist: String) async throws -> [TrackEntity] { try await base.tracks(by: artist) }
    func recentAdditions(limit: Int) async throws -> [TrackEntity] { try await base.recentAdditions(limit: limit) }
    func libraryStatistics() async throws -> LibraryStatisticsEntity { try await base.libraryStatistics() }
    func uniqueGenres() async throws -> [String] { try await base.uniqueGenres() }
    func track(id: UUID) async throws -> TrackEntity? { try await base.track(id: id) }
    func lyrics(forTrack id: UUID) async throws -> String? { try await base.lyrics(forTrack: id) }
}

/// Forwards to a real repository, but holds the first genre request for a
/// page after the first until the test releases it, so a refresh can run
/// while that page is still loading.
private actor PageHoldingRepository: LibraryRepository {
    struct GenreRequest {
        let page: Int
        let pageSize: Int
    }

    private let base: SwiftDataLibraryRepository
    private let onHold: @Sendable () -> Void
    private var holdsNextPage = true
    private var heldPage: CheckedContinuation<Void, Never>?
    private(set) var genreRequests: [GenreRequest] = []

    init(base: SwiftDataLibraryRepository, onHold: @escaping @Sendable () -> Void) {
        self.base = base
        self.onHold = onHold
    }

    func releaseHeldPage() {
        heldPage?.resume()
        heldPage = nil
    }

    func tracks(inGenre genre: String, page: Int, pageSize: Int, sort: LibrarySortOption) async throws -> Page<TrackEntity> {
        genreRequests.append(GenreRequest(page: page, pageSize: pageSize))
        if page > 0, holdsNextPage {
            holdsNextPage = false
            await withCheckedContinuation { continuation in
                heldPage = continuation
                onHold()
            }
        }
        return try await base.tracks(inGenre: genre, page: page, pageSize: pageSize, sort: sort)
    }

    func tracks(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<TrackEntity> {
        try await base.tracks(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func albums(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<AlbumEntity> {
        try await base.albums(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func artists(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<ArtistEntity> {
        try await base.artists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func playlists(page: Int, pageSize: Int, searchQuery: String?, sort: LibrarySortOption) async throws -> Page<PlaylistEntity> {
        try await base.playlists(page: page, pageSize: pageSize, searchQuery: searchQuery, sort: sort)
    }

    func tracks(inAlbum albumId: UUID) async throws -> [TrackEntity] { try await base.tracks(inAlbum: albumId) }
    func album(id: UUID) async throws -> AlbumEntity? { try await base.album(id: id) }
    func artist(id: UUID) async throws -> ArtistEntity? { try await base.artist(id: id) }
    func albums(by artist: String) async throws -> [AlbumEntity] { try await base.albums(by: artist) }
    func tracks(by artist: String) async throws -> [TrackEntity] { try await base.tracks(by: artist) }
    func recentAdditions(limit: Int) async throws -> [TrackEntity] { try await base.recentAdditions(limit: limit) }
    func libraryStatistics() async throws -> LibraryStatisticsEntity { try await base.libraryStatistics() }
    func uniqueGenres() async throws -> [String] { try await base.uniqueGenres() }
    func track(id: UUID) async throws -> TrackEntity? { try await base.track(id: id) }
    func lyrics(forTrack id: UUID) async throws -> String? { try await base.lyrics(forTrack: id) }
}
