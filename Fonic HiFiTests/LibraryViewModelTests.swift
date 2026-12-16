import XCTest
import SwiftData
import Combine
@testable import Fonic_HiFi

@MainActor
final class LibraryViewModelTests: XCTestCase {
    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    func testCancelledStatisticsLoadDoesNotPublishFailureOrState() async throws {
        let repository = SwiftDataLibraryRepository(container: try makeInMemoryContainer())
        let viewModel = LibraryViewModel(repository: repository)
        let task = Task { await viewModel.ensureStatisticsLoaded() }
        task.cancel()
        await task.value
        XCTAssertNil(viewModel.statistics)
        XCTAssertNil(viewModel.lastError)

        await viewModel.ensureStatisticsLoaded()
        XCTAssertNotNil(viewModel.statistics)
        XCTAssertNil(viewModel.lastError)
    }

    func testRefreshLoadsInitialTrackPage() async {
        let repository = MockLibraryRepository()
        let firstPage = Page(
            items: [makeTrackEntity(index: 0), makeTrackEntity(index: 1)],
            hasMore: true,
            nextPage: 1,
            totalCount: 4
        )
        await repository.configureTrackPages([firstPage])

        let viewModel = LibraryViewModel(
            repository: repository,
            configuration: .init(pageSize: 2, prefetchThreshold: 1)
        )

        await viewModel.refresh(section: .tracks, query: nil)

        XCTAssertEqual(viewModel.tracks.count, 2)
        XCTAssertNil(viewModel.lastError)
    }

    func testLoadNextPageWhenThresholdReached() async {
        let repository = MockLibraryRepository()
        let firstPage = Page(
            items: [makeTrackEntity(index: 0)],
            hasMore: true,
            nextPage: 1,
            totalCount: 3
        )
        let secondPage = Page(
            items: [makeTrackEntity(index: 1), makeTrackEntity(index: 2)],
            hasMore: false,
            nextPage: 2,
            totalCount: 3
        )
        await repository.configureTrackPages([firstPage, secondPage])

        let viewModel = LibraryViewModel(
            repository: repository,
            configuration: .init(pageSize: 1, prefetchThreshold: 1)
        )

        await viewModel.refresh(section: .tracks, query: nil)
        XCTAssertEqual(viewModel.tracks.count, 1)

        await viewModel.loadNextPageIfNeeded(section: .tracks, currentItemIndex: 0, query: nil)
        XCTAssertEqual(viewModel.tracks.count, 3)
    }

    func testRefreshErrorSetsLastError() async {
        let repository = MockLibraryRepository()
        await repository.configureTrackError(page: 0, error: MockError.expected)

        let viewModel = LibraryViewModel(
            repository: repository,
            configuration: .init(pageSize: 1, prefetchThreshold: 1)
        )

        await viewModel.refresh(section: .tracks, query: nil)

        XCTAssertEqual(viewModel.tracks.count, 0)
        XCTAssertEqual(viewModel.lastError, .fetchFailed(section: .tracks, reason: MockError.expected.localizedDescription))
    }

    func testRefreshWithNewQueryResetsPagination() async {
        let repository = MockLibraryRepository()
        let firstPage = Page(
            items: [makeTrackEntity(index: 0)],
            hasMore: true,
            nextPage: 1,
            totalCount: 3
        )
        let secondPage = Page(
            items: [makeTrackEntity(index: 1), makeTrackEntity(index: 2)],
            hasMore: false,
            nextPage: 2,
            totalCount: 3
        )
        await repository.configureTrackPages([firstPage, secondPage])

        let viewModel = LibraryViewModel(
            repository: repository,
            configuration: .init(pageSize: 1, prefetchThreshold: 1)
        )

        await viewModel.refresh(section: .tracks, query: nil)
        await viewModel.loadNextPageIfNeeded(section: .tracks, currentItemIndex: 0, query: nil)
        XCTAssertEqual(viewModel.tracks.count, 3)

        await viewModel.refresh(section: .tracks, query: "ambient")
        XCTAssertEqual(viewModel.tracks.count, 1)
        XCTAssertNil(viewModel.lastError)
    }

    /// P-LIB-01: a stale success or failure cannot replace the newest committed page.
    func testRefreshOwnershipAcrossCompletionOrders() async {
        await forAll(cases: 30, { rng in
            let count = Int.random(in: 2 ... 5, using: &rng)
            return (Array(0 ..< count).shuffled(using: &rng), Int.random(in: 0 ..< (1 << count), using: &rng))
        }) { input in
            let (order, failures) = input
            let repository = ControlledLibraryRepository()
            let model = LibraryViewModel(repository: repository)
            let initial = Task { await model.refresh(section: .tracks, query: nil) }
            await repository.waitForTrackRequestCount(1)
            await repository.failTrackRequest(query: nil)
            await initial.value
            try require(!model.hasLoaded(.tracks) && model.error(for: .tracks) != nil, "failure committed an empty page")

            let shown = self.makeTrackEntity(index: 0)
            let retry = Task { await model.retry(section: .tracks) }
            await repository.waitForTrackRequestCount(2)
            await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [shown], hasMore: false, nextPage: 1))
            await retry.value
            let items = order.indices.map { self.makeTrackEntity(index: $0 + 1) }
            var requests: [Task<Void, Never>] = []
            for index in order.indices {
                requests.append(Task { await model.refreshInBackground(section: .tracks, query: "q\(index)", libraryRevision: 1) })
                await repository.waitForTrackRequestCount(index + 3)
            }
            let latest = order.count - 1
            var expected = shown.id
            var coherent = model.tracks.map(\.id) == [expected]
            for index in order {
                let query = "q\(index)"
                if index != latest && failures & (1 << index) != 0 {
                    await repository.failTrackRequest(query: query)
                } else {
                    let page = Page(items: [items[index]], hasMore: false, nextPage: 1)
                    await repository.completeTrackRequest(page: 0, query: query, with: page)
                }
                await requests[index].value
                if index == latest { expected = items[index].id }
                coherent = coherent && model.tracks.map(\.id) == [expected] && model.error(for: .tracks) == nil
            }
            try require(coherent, "stale request changed the visible page or error")
            let query = "q\(latest)"
            let returned = Task { await model.refreshInBackground(section: .tracks, query: query, libraryRevision: 1) }
            await repository.waitForTrackRequestCount(order.count + 3)
            await repository.completeTrackRequest(page: 0, query: query, with: Page(items: [shown], hasMore: false, nextPage: 1))
            await returned.value
            try require(model.tracks.map(\.id) == [shown.id], "return did not refresh the same revision")
        }
    }

    func testNewQueryRejectsOutOfOrderCompletionFromCancelledRequest() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(
            repository: repository,
            configuration: .init(pageSize: 1, prefetchThreshold: 1)
        )

        let originalRequest = Task {
            await viewModel.refresh(section: .tracks, query: nil)
        }
        await repository.waitForTrackRequestCount(1)
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .initial)

        let replacementRequest = Task {
            await viewModel.refresh(section: .tracks, query: "ambient")
        }
        await repository.waitForTrackRequestCount(2)

        let replacementTrack = makeTrackEntity(index: 2)
        await repository.completeTrackRequest(
            page: 0,
            query: "ambient",
            with: Page(items: [replacementTrack], hasMore: false, nextPage: 1, totalCount: 1)
        )
        await replacementRequest.value

        XCTAssertEqual(viewModel.tracks.map(\.id), [replacementTrack.id])
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .idle)

        let staleTrack = makeTrackEntity(index: 1)
        await repository.completeTrackRequest(
            page: 0,
            query: nil,
            with: Page(items: [staleTrack], hasMore: false, nextPage: 1, totalCount: 1)
        )
        await originalRequest.value

        XCTAssertEqual(viewModel.tracks.map(\.id), [replacementTrack.id])
    }

    func testDuplicatePaginationTriggerStartsOnlyOneRequest() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(
            repository: repository,
            configuration: .init(pageSize: 1, prefetchThreshold: 1)
        )

        let initialRequest = Task {
            await viewModel.refresh(section: .tracks, query: nil)
        }
        await repository.waitForTrackRequestCount(1)
        let firstTrack = makeTrackEntity(index: 0)
        await repository.completeTrackRequest(
            page: 0,
            query: nil,
            with: Page(items: [firstTrack], hasMore: true, nextPage: 1, totalCount: 2)
        )
        await initialRequest.value

        let paginationRequest = Task {
            await viewModel.loadNextPageIfNeeded(
                section: .tracks,
                currentItemIndex: 0,
                query: nil
            )
        }
        await repository.waitForTrackRequestCount(2)
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .pagination)

        await viewModel.loadNextPageIfNeeded(
            section: .tracks,
            currentItemIndex: 0,
            query: nil
        )
        let requestCount = await repository.trackRequestCount()
        XCTAssertEqual(requestCount, 2)

        let secondTrack = makeTrackEntity(index: 1)
        await repository.completeTrackRequest(
            page: 1,
            query: nil,
            with: Page(items: [secondTrack], hasMore: false, nextPage: 2, totalCount: 2)
        )
        await paginationRequest.value

        XCTAssertEqual(viewModel.tracks.map(\.id), [firstTrack.id, secondTrack.id])
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .idle)
    }

    func testCancellingSectionRequestPreventsCompletionFromCommitting() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(repository: repository)

        let request = Task {
            await viewModel.refresh(section: .tracks, query: nil)
        }
        await repository.waitForTrackRequestCount(1)

        viewModel.cancelRequest(for: .tracks)
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .idle)

        let cancelledTrack = makeTrackEntity(index: 0)
        await repository.completeTrackRequest(
            page: 0,
            query: nil,
            with: Page(items: [cancelledTrack], hasMore: false, nextPage: 1, totalCount: 1)
        )
        await request.value

        XCTAssertTrue(viewModel.tracks.isEmpty)
    }

    func testSetSortResetsPaginationAndRefetchesUsingRealRepository() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let first = Track(
            url: URL(fileURLWithPath: "/tmp/sort-first.flac"),
            title: "Zulu",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        first.dateAdded = Date(timeIntervalSince1970: 20)
        let second = Track(
            url: URL(fileURLWithPath: "/tmp/sort-second.flac"),
            title: "Alpha",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        second.dateAdded = Date(timeIntervalSince1970: 10)
        [first, second].forEach(context.insert)
        try context.save()

        let viewModel = LibraryViewModel(
            repository: SwiftDataLibraryRepository(container: container),
            configuration: .init(pageSize: 1, prefetchThreshold: 1)
        )

        await viewModel.refresh(section: .tracks, query: nil)
        XCTAssertEqual(viewModel.tracks.map(\.title), ["Zulu"])

        await viewModel.setSort(.titleAscending, for: .tracks)

        XCTAssertEqual(viewModel.currentSort(for: .tracks), .titleAscending)
        XCTAssertEqual(viewModel.tracks.map(\.title), ["Alpha"])
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .idle)
    }

    func testConcurrentSortReplacementLeavesRealRepositoryFinalOwner() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let newest = Track(
            url: URL(fileURLWithPath: "/tmp/concurrent-sort-newest.flac"),
            title: "Zulu",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        newest.dateAdded = Date(timeIntervalSince1970: 30)
        let middle = Track(
            url: URL(fileURLWithPath: "/tmp/concurrent-sort-middle.flac"),
            title: "Bravo",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        middle.dateAdded = Date(timeIntervalSince1970: 20)
        let oldest = Track(
            url: URL(fileURLWithPath: "/tmp/concurrent-sort-oldest.flac"),
            title: "Alpha",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        oldest.dateAdded = Date(timeIntervalSince1970: 10)
        [newest, middle, oldest].forEach(context.insert)
        try context.save()

        let viewModel = LibraryViewModel(
            repository: SwiftDataLibraryRepository(container: container),
            configuration: .init(pageSize: 10, prefetchThreshold: 1)
        )

        let initialRefresh = Task {
            await viewModel.refresh(section: .tracks, query: nil)
        }

        var initialPhaseObserved = false
        for _ in 0 ..< 100 {
            if viewModel.loadPhase(for: .tracks) == .initial {
                initialPhaseObserved = true
                break
            }
            await Task.yield()
        }
        guard initialPhaseObserved else {
            XCTFail("Initial refresh never entered the .initial phase before replacement sort")
            await initialRefresh.value
            return
        }

        let replacementSort = Task {
            await viewModel.setSort(.titleAscending, for: .tracks)
        }

        await initialRefresh.value
        await replacementSort.value

        XCTAssertEqual(viewModel.currentSort(for: .tracks), .titleAscending)
        XCTAssertEqual(viewModel.tracks.map(\.title), ["Alpha", "Bravo", "Zulu"])
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .idle)
    }

    func testAlbumTracksForwardsToRealRepository() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let album = Album(title: "Album", albumArtist: "Artist")
        let track = Track(
            url: URL(fileURLWithPath: "/tmp/album-track.flac"),
            title: "Track",
            artist: "Artist",
            album: album.title,
            audioFormat: "FLAC"
        )
        track.discNumber = 1
        track.trackNumber = 1
        track.albumRelation = album
        context.insert(album)
        context.insert(track)
        try context.save()

        let viewModel = LibraryViewModel(
            repository: SwiftDataLibraryRepository(container: container)
        )

        let tracks = try await viewModel.albumTracks(albumId: album.id)

        XCTAssertEqual(tracks.map(\.title), ["Track"])
    }

    func testSearchPublishesFastCategoryBeforeSlowCategoryFinishes() async {
        let repository = ControlledLibraryRepository()
        let album = AlbumEntity(id: UUID(), title: "Fast Album", albumArtist: "Artist",
                                trackCount: 1, artworkSha: nil, year: nil, dateAdded: .now)
        await repository.configureAlbums([album])
        let model = LibraryViewModel(repository: repository)
        let published = expectation(description: "Album becomes visible while tracks are still loading")
        let subscription = model.$albums.filter { !$0.isEmpty }.prefix(1).sink { _ in published.fulfill() }
        let search = Task { await model.search("Fast") }
        await repository.waitForTrackRequestCount(1)
        await fulfillment(of: [published], timeout: 2)
        XCTAssertEqual(model.loadPhase(for: .tracks), .initial)
        XCTAssertEqual(model.albums.map(\.id), [album.id])
        await repository.failTrackRequest(query: "Fast")
        await search.value
        XCTAssertEqual(model.albums.map(\.id), [album.id], "A category failure must retain successful results")
        XCTAssertEqual(model.lastError, .fetchFailed(section: .tracks, reason: MockError.expected.localizedDescription))
        subscription.cancel()
    }

    func testSearchReplacementAndParentCancellationRejectLateResults() async {
        let repository = ControlledLibraryRepository()
        let model = LibraryViewModel(repository: repository)
        let oldSearch = Task { await model.search("old") }
        await repository.waitForTrackRequestCount(1)
        let newSearch = Task { await model.search("new") }
        await repository.waitForTrackRequestCount(2)
        let newTrack = makeTrackEntity(index: 2)
        await repository.completeTrackRequest(page: 0, query: "new", with: Page(items: [newTrack], hasMore: false, nextPage: 1))
        await newSearch.value
        await repository.completeTrackRequest(page: 0, query: "old", with: Page(items: [makeTrackEntity(index: 1)], hasMore: false, nextPage: 1))
        await oldSearch.value
        XCTAssertEqual(model.tracks.map(\.id), [newTrack.id])

        let cancelledSearch = Task { await model.search("cancelled") }
        await repository.waitForTrackRequestCount(3)
        cancelledSearch.cancel()
        await repository.completeTrackRequest(page: 0, query: "cancelled", with: Page(items: [makeTrackEntity(index: 3)], hasMore: false, nextPage: 1))
        await cancelledSearch.value
        XCTAssertTrue(model.tracks.isEmpty)
        XCTAssertEqual(model.loadPhase(for: .tracks), .idle)
        XCTAssertNil(model.lastError)
    }

    func testCancelledSearchDoesNotPublishLateRepositoryError() async {
        let repository = ControlledLibraryRepository()
        let model = LibraryViewModel(repository: repository)
        let search = Task { await model.search("cancelled") }
        await repository.waitForTrackRequestCount(1)
        search.cancel()
        await repository.failTrackRequest(query: "cancelled")
        await search.value
        XCTAssertNil(model.lastError)
        XCTAssertEqual(model.loadPhase(for: .tracks), .idle)
    }

    // MARK: - Refresh keeps the shown items

    func testRefreshKeepsShownItemsUntilReplacementCommits() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(repository: repository, configuration: .init(pageSize: 2, prefetchThreshold: 1))
        let shown = [makeTrackEntity(index: 0), makeTrackEntity(index: 1)]
        let initial = Task { await viewModel.refresh(section: .tracks, query: nil) }
        await repository.waitForTrackRequestCount(1)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: shown, hasMore: false, nextPage: 1))
        await initial.value

        let refresh = Task { await viewModel.refresh(section: .tracks, query: nil) }
        await repository.waitForTrackRequestCount(2)
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .initial)
        XCTAssertEqual(viewModel.tracks.map(\.id), shown.map(\.id), "A refresh must not empty the list before its page arrives")

        let replacement = makeTrackEntity(index: 2)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [replacement], hasMore: false, nextPage: 1))
        await refresh.value
        XCTAssertEqual(viewModel.tracks.map(\.id), [replacement.id])
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .idle)
    }

    func testCancelledRefreshKeepsShownItems() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(repository: repository)
        let shown = makeTrackEntity(index: 0)
        let initial = Task { await viewModel.refresh(section: .tracks, query: nil) }
        await repository.waitForTrackRequestCount(1)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [shown], hasMore: false, nextPage: 1))
        await initial.value

        let search = Task { await viewModel.refresh(section: .tracks, query: "amb") }
        await repository.waitForTrackRequestCount(2)
        viewModel.cancelRequest(for: .tracks)
        await repository.completeTrackRequest(page: 0, query: "amb", with: Page(items: [], hasMore: false, nextPage: 1))
        await search.value

        XCTAssertEqual(viewModel.tracks.map(\.id), [shown.id], "Typing during the debounce must not flash an empty list")
        XCTAssertNil(viewModel.query(for: .tracks))
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .idle)
    }

    func testNewQueryReplacesResultsAndContentIdentityOnlyWhenItsPageCommits() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(repository: repository)
        let shown = makeTrackEntity(index: 0)
        let initial = Task { await viewModel.refresh(section: .tracks, query: nil) }
        await repository.waitForTrackRequestCount(1)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [shown], hasMore: false, nextPage: 1))
        await initial.value
        let unfiltered = viewModel.contentIdentity(for: .tracks)
        XCTAssertEqual(unfiltered, LibraryViewModel.ContentIdentity(query: nil, sort: .recentlyAdded))

        let search = Task { await viewModel.refresh(section: .tracks, query: "ambient") }
        await repository.waitForTrackRequestCount(2)
        XCTAssertEqual(viewModel.contentIdentity(for: .tracks), unfiltered)
        XCTAssertEqual(viewModel.tracks.map(\.id), [shown.id])

        let match = makeTrackEntity(index: 1)
        await repository.completeTrackRequest(page: 0, query: "ambient", with: Page(items: [match], hasMore: false, nextPage: 1))
        await search.value
        XCTAssertEqual(viewModel.tracks.map(\.id), [match.id])
        XCTAssertEqual(viewModel.query(for: .tracks), "ambient")
        XCTAssertEqual(viewModel.contentIdentity(for: .tracks), LibraryViewModel.ContentIdentity(query: "ambient", sort: .recentlyAdded))
    }

    func testBackgroundRefreshJoinsAMatchingRequestAndRefetchesOnReturn() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(repository: repository)
        let first = Task { await viewModel.refreshInBackground(section: .tracks, query: nil, libraryRevision: 3) }
        await repository.waitForTrackRequestCount(1)

        // A second appearance while the same load is in flight joins it.
        await viewModel.refreshInBackground(section: .tracks, query: nil, libraryRevision: 3)
        var requestCount = await repository.trackRequestCount()
        XCTAssertEqual(requestCount, 1)

        let unplayed = makeTrackEntity(index: 0)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [unplayed], hasMore: false, nextPage: 1))
        await first.value
        XCTAssertFalse(viewModel.hasLoaded(.albums))
        XCTAssertTrue(viewModel.hasLoaded(.tracks))

        // Returning to the tab with the same revision still fetches: play
        // counts and favorites change without a revision bump.
        let returned = Task { await viewModel.refreshInBackground(section: .tracks, query: "  ", libraryRevision: 3) }
        await repository.waitForTrackRequestCount(2)
        requestCount = await repository.trackRequestCount()
        XCTAssertEqual(requestCount, 2)
        XCTAssertEqual(viewModel.tracks.map(\.id), [unplayed.id], "The shown items stay while the refetch runs")
        XCTAssertEqual(viewModel.loadPhase(for: .tracks), .initial)
        XCTAssertEqual(viewModel.contentIdentity(for: .tracks), LibraryViewModel.ContentIdentity(query: nil, sort: .recentlyAdded))
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [], hasMore: false, nextPage: 1))
        await returned.value
        XCTAssertTrue(viewModel.tracks.isEmpty)
    }

    func testReturningPicksUpAPlayCountChangeWithoutARevisionBump() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(repository: repository)
        let quiet = makeTrackEntity(index: 0, playCount: 0)
        let favorite = makeTrackEntity(index: 1, playCount: 1)
        let sorted = Task { await viewModel.setSort(.mostPlayed, for: .tracks) }
        await repository.waitForTrackRequestCount(1)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [favorite, quiet], hasMore: false, nextPage: 1))
        await sorted.value
        XCTAssertEqual(viewModel.tracks.map(\.id), [favorite.id, quiet.id])

        // `quiet` was played twice meanwhile; nothing bumped the revision.
        let replayed = makeTrackEntity(index: 0, playCount: 2, id: quiet.id)
        let returned = Task { await viewModel.refreshInBackground(section: .tracks, query: nil, libraryRevision: 7) }
        await repository.waitForTrackRequestCount(2)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [replayed, favorite], hasMore: false, nextPage: 1))
        await returned.value

        XCTAssertEqual(viewModel.tracks.map(\.id), [quiet.id, favorite.id], "Most Played reorders on return")
        XCTAssertEqual(viewModel.tracks.first?.playCount, 2)
    }

    func testRevisionRefreshReloadsEveryPageAlreadyShown() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(repository: repository, configuration: .init(pageSize: 2, prefetchThreshold: 1))
        let firstPage = [makeTrackEntity(index: 0), makeTrackEntity(index: 1)]
        let initial = Task { await viewModel.refreshInBackground(section: .tracks, query: nil, libraryRevision: 1) }
        await repository.waitForTrackRequestCount(1)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: firstPage, hasMore: true, nextPage: 1))
        await initial.value
        let next = Task { await viewModel.loadNextPageIfNeeded(section: .tracks, currentItemIndex: 1, query: nil) }
        await repository.waitForTrackRequestCount(2)
        let secondPage = [makeTrackEntity(index: 2), makeTrackEntity(index: 3)]
        await repository.completeTrackRequest(page: 1, query: nil, with: Page(items: secondPage, hasMore: true, nextPage: 2))
        await next.value
        XCTAssertEqual(viewModel.tracks.count, 4)

        let refresh = Task { await viewModel.refreshInBackground(section: .tracks, query: nil, libraryRevision: 2) }
        await repository.waitForTrackRequestCount(3)
        let lastRequest = await repository.lastTrackRequest()
        XCTAssertEqual(lastRequest?.page, 0)
        XCTAssertEqual(lastRequest?.pageSize, 4, "Both shown pages reload together so the list keeps its length")
        let reloaded = firstPage + secondPage
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: reloaded, hasMore: true, nextPage: 1))
        await refresh.value
        XCTAssertEqual(viewModel.tracks.map(\.id), reloaded.map(\.id))

        // Pagination continues after the reloaded window.
        let more = Task { await viewModel.loadNextPageIfNeeded(section: .tracks, currentItemIndex: 3, query: nil) }
        await repository.waitForTrackRequestCount(4)
        let continued = await repository.lastTrackRequest()
        XCTAssertEqual(continued?.page, 2)
        XCTAssertEqual(continued?.pageSize, 2)
        await repository.completeTrackRequest(page: 2, query: nil, with: Page(items: [makeTrackEntity(index: 4)], hasMore: false, nextPage: 3))
        await more.value
        XCTAssertEqual(viewModel.tracks.count, 5)
    }

    func testFailedRefreshOfShownContentKeepsItemsAndRetryReloadsFirstPage() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(repository: repository)
        let shown = makeTrackEntity(index: 0)
        let initial = Task { await viewModel.refresh(section: .tracks, query: nil) }
        await repository.waitForTrackRequestCount(1)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [shown], hasMore: false, nextPage: 1))
        await initial.value

        let refresh = Task { await viewModel.refreshInBackground(section: .tracks, query: nil, libraryRevision: 9) }
        await repository.waitForTrackRequestCount(2)
        await repository.failTrackRequest(page: 0, query: nil)
        await refresh.value
        XCTAssertEqual(viewModel.tracks.map(\.id), [shown.id])
        XCTAssertNotNil(viewModel.error(for: .tracks))

        let retry = Task { await viewModel.retry(section: .tracks) }
        await repository.waitForTrackRequestCount(3)
        let retried = await repository.lastTrackRequest()
        XCTAssertEqual(retried?.page, 0)
        let fresh = makeTrackEntity(index: 1)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [shown, fresh], hasMore: false, nextPage: 1))
        await retry.value
        XCTAssertEqual(viewModel.tracks.map(\.id), [shown.id, fresh.id])
        XCTAssertNil(viewModel.error(for: .tracks))
    }

    func testFailedFirstPageForNewQueryShowsFailureInsteadOfPreviousResults() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(repository: repository)
        let initial = Task { await viewModel.refresh(section: .tracks, query: nil) }
        await repository.waitForTrackRequestCount(1)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [makeTrackEntity(index: 0)], hasMore: false, nextPage: 1))
        await initial.value

        let search = Task { await viewModel.refresh(section: .tracks, query: "beta") }
        await repository.waitForTrackRequestCount(2)
        await repository.failTrackRequest(query: "beta")
        await search.value

        XCTAssertTrue(viewModel.tracks.isEmpty)
        XCTAssertEqual(viewModel.query(for: .tracks), "beta")
        XCTAssertEqual(viewModel.error(for: .tracks), .fetchFailed(section: .tracks, reason: MockError.expected.localizedDescription))

        // Coming back with the same query loads it again rather than keeping the failure.
        let again = Task { await viewModel.refreshInBackground(section: .tracks, query: "beta", libraryRevision: 0) }
        await repository.waitForTrackRequestCount(3)
        await repository.completeTrackRequest(page: 0, query: "beta", with: Page(items: [makeTrackEntity(index: 1)], hasMore: false, nextPage: 1))
        await again.value
        XCTAssertEqual(viewModel.tracks.count, 1)
        XCTAssertNil(viewModel.error(for: .tracks))
    }

    func testRetryingAFailedFirstPageShowsLoadingRatherThanAnEmptySection() async {
        let repository = ControlledLibraryRepository()
        let viewModel = LibraryViewModel(repository: repository)
        let first = Task { await viewModel.refresh(section: .tracks, query: nil) }
        await repository.waitForTrackRequestCount(1)
        await repository.failTrackRequest(query: nil)
        await first.value
        XCTAssertNotNil(viewModel.error(for: .tracks))
        XCTAssertFalse(viewModel.hasLoaded(.tracks), "A failed first page proves nothing about the section being empty")

        // Try Again clears the failure while its request runs. The library has
        // tracks, so the section must not claim to be empty meanwhile.
        let retry = Task { await viewModel.retry(section: .tracks) }
        await repository.waitForTrackRequestCount(2)
        XCTAssertNil(viewModel.error(for: .tracks))
        XCTAssertEqual(
            LibraryView.contentState(
                for: .tracks,
                isSectionEmpty: viewModel.tracks.isEmpty,
                failure: viewModel.error(for: .tracks),
                searchQuery: viewModel.query(for: .tracks),
                libraryTrackCount: 12,
                hasLoaded: viewModel.hasLoaded(.tracks)
            ),
            .loading
        )
        XCTAssertEqual(
            LibraryView.loadingOverlayMessage(
                selectedTab: .tracks,
                phase: viewModel.loadPhase(for: .tracks),
                isSectionEmpty: viewModel.tracks.isEmpty,
                hasLoaded: viewModel.hasLoaded(.tracks)
            ),
            "Loading tracks…"
        )

        let track = makeTrackEntity(index: 0)
        await repository.completeTrackRequest(page: 0, query: nil, with: Page(items: [track], hasMore: false, nextPage: 1))
        await retry.value
        XCTAssertEqual(viewModel.tracks.map(\.id), [track.id])
        XCTAssertTrue(viewModel.hasLoaded(.tracks))
    }

    // MARK: - Whole-list playback

    func testPlaybackListIsTheWholeCollectionWhenPagesRemain() async throws {
        let repository = MockLibraryRepository()
        let first = makeTrackEntity(index: 0)
        let rest = [makeTrackEntity(index: 1), makeTrackEntity(index: 2)]
        await repository.configureTrackPages([
            Page(items: [first], hasMore: true, nextPage: 1, totalCount: 3),
            Page(items: rest, hasMore: false, nextPage: 2, totalCount: 3),
        ])
        let viewModel = LibraryViewModel(repository: repository, configuration: .init(pageSize: 1, prefetchThreshold: 1))
        await viewModel.refresh(section: .tracks, query: nil)
        XCTAssertEqual(viewModel.tracks.count, 1)

        let playable = try await viewModel.allTracksForPlayback()
        XCTAssertEqual(playable.map(\.id), ([first] + rest).map(\.id), "Playback continues past the loaded page")
    }

    /// P-LIB-02: playback uses the complete filtered list even when only one page is visible.
    func testPlayAllMatchesTheFilteredOrderAcrossPageSizes() async {
        await forAll(cases: 24, { rng in
            let count = Int.random(in: 2 ... 12, using: &rng)
            return (Array(0 ..< count).shuffled(using: &rng), Int.random(in: 1 ... count + 1, using: &rng))
        }) { input in
            let (order, size) = input
            let container = try self.makeInMemoryContainer()
            let repository = SwiftDataLibraryRepository(container: container)
            for (index, number) in (order + [-1]).enumerated() {
                let title = number < 0 ? "Other" : String(format: "Song %02d", number)
                let track = Track(
                    url: URL(fileURLWithPath: "/tmp/collection-\(index).wav"), title: title,
                    artist: String(format: "Artist %02d", index), audioFormat: "WAV"
                )
                track.genre = number < 0 ? "Other" : "Jazz"
                container.mainContext.insert(track)
            }
            try container.mainContext.save()
            let configuration = LibraryPaginationConfiguration(pageSize: size, prefetchThreshold: 1)
            let model = LibraryViewModel(repository: repository, configuration: configuration)
            let genre = GenreTrackListModel(genre: "Jazz", repository: repository, configuration: configuration)
            for sort in [LibrarySortOption.titleAscending, .artistAscending] {
                await model.setSort(sort, for: .tracks)
                await model.refresh(section: .tracks, query: "Song")
                await genre.reload(sort: sort)
                let expected = (sort == .titleAscending ? order.sorted() : order).map { String(format: "Song %02d", $0) }
                let tracks = try await model.allTracksForPlayback()
                let jazz = try await genre.allTracks()
                try require(tracks.map(\.title) == expected && jazz.map(\.title) == expected, "incorrect play-all order for \(sort)")
                try require(model.tracks.map(\.title) == Array(expected.prefix(size)), "play-all changed the visible page")
            }
        }
    }

    func testRealRepositoryPlaybackListFollowsTheListsQueryAndSort() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        for (title, artist) in [("Zulu", "Signal"), ("Alpha", "Signal"), ("Mike", "Signal"), ("Other", "Noise")] {
            context.insert(Track(url: URL(fileURLWithPath: "/tmp/\(title).flac"), title: title, artist: artist, album: "Album", audioFormat: "FLAC"))
        }
        try context.save()
        let viewModel = LibraryViewModel(
            repository: SwiftDataLibraryRepository(container: container),
            configuration: .init(pageSize: 1, prefetchThreshold: 1)
        )
        let sorted = Task { await viewModel.setSort(.titleAscending, for: .tracks) }
        await sorted.value
        await viewModel.refresh(section: .tracks, query: "Signal")
        XCTAssertEqual(viewModel.tracks.map(\.title), ["Alpha"])

        let playable = try await viewModel.allTracksForPlayback()
        XCTAssertEqual(playable.map(\.title), ["Alpha", "Mike", "Zulu"])

        await viewModel.search("Noise")
        let held = try await viewModel.tracksForSearchPlayback(query: "Signal")
        XCTAssertEqual(held.map(\.title), ["Alpha", "Mike", "Zulu"])
        XCTAssertEqual(viewModel.tracks.map(\.title), ["Other"])
        await viewModel.search("Signal")
        let paged = try await viewModel.tracksForSearchPlayback(query: "Signal")
        XCTAssertEqual(paged.map(\.title), ["Alpha", "Mike", "Zulu"])
        XCTAssertEqual(viewModel.tracks.count, 1)
    }

    // MARK: - Sort persistence

    func testLibrarySortChoiceSurvivesANewViewModel() async throws {
        let suite = "LibrarySortPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = LibrarySortPreferences(defaults: defaults)
        let repository = MockLibraryRepository()

        let first = LibraryViewModel(repository: repository, sortPreferences: preferences)
        await first.setSort(.mostPlayed, for: .tracks)

        let relaunched = LibraryViewModel(repository: repository, sortPreferences: preferences)
        XCTAssertEqual(relaunched.currentSort(for: .tracks), .mostPlayed)
        XCTAssertEqual(relaunched.currentSort(for: .albums), .titleAscending)
        XCTAssertEqual(
            LibraryViewModel(repository: repository).currentSort(for: .tracks),
            .recentlyAdded,
            "A screen without the Library's preferences keeps the default sort"
        )

        // A saved sort the section no longer offers falls back to the default.
        defaults.set(LibrarySortOption.mostPlayed.rawValue, forKey: LibraryLayoutPreferenceKey.sortKey(for: .artists))
        XCTAssertEqual(
            LibraryViewModel(repository: repository, sortPreferences: preferences).currentSort(for: .artists),
            .titleAscending
        )
    }

    // MARK: - Helpers

    /// P-NPL-01: let a newer load finish while the previous track or lyrics read is suspended.
    func testNowPlayingRejectsAnOlderLoadCancelledDuringEitherRead() async {
        await forAll(cases: 24, { rng in
            (UUID.random(using: &rng), UUID.random(using: &rng), Bool.random(using: &rng))
        }) { input in
            let (oldID, newID, holdLyrics) = input
            let repository = ControlledLibraryRepository()
            let clock = ControlledTestClock()
            let old = self.makeTrackEntity(index: 0, id: oldID)
            let new = self.makeTrackEntity(index: 1, id: newID)
            await repository.configureDetails(tracks: [old, new], suspendedID: oldID, holdLyrics: holdLyrics, clock: clock)
            let previous = Task { try await NowPlayingTrackDetails.load(trackID: oldID, from: repository) }
            defer { previous.cancel() }
            try await clock.waitUntilSleeperCount()
            let current = try await NowPlayingTrackDetails.load(trackID: newID, from: repository)
            previous.cancel()
            let result = await previous.result
            guard case let .failure(error) = result, error is CancellationError else {
                throw PropertyViolation(description: "cancelled read returned stale details")
            }
            try require(current.track?.id == newID && current.lyrics == new.title, "newer detail fields mixed tracks")
            let requests = await repository.lyricRequests
            try require(requests == (holdLyrics ? [oldID, newID] : [newID]), "unexpected lyrics read after cancellation")
        }
    }

    private func makeTrackEntity(index: Int, playCount: Int = 0, id: UUID = UUID()) -> TrackEntity {
        TrackEntity(
            id: id,
            title: "Track \(index)",
            artist: "Artist \(index)",
            album: "Album \(index % 2)",
            albumArtist: "Artist \(index % 2)",
            duration: TimeInterval(200 + index),
            trackNumber: index + 1,
            discNumber: 1,
            genre: "Electronic",
            year: 2025,
            audioFormat: "FLAC",
            artworkSha: nil,
            fileURL: URL(fileURLWithPath: "/tmp/track\(index).flac"),
            fileSize: 24_000_000,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            bitrate: nil,
            isLossless: true,
            dateAdded: .now,
            playCount: playCount
        )
    }
}

private actor ControlledLibraryRepository: LibraryRepository {
    private var albumItems: [AlbumEntity] = []
    func configureAlbums(_ items: [AlbumEntity]) { albumItems = items }
    func uniqueGenres() async throws -> [String] { [] }
    func album(id: UUID) async throws -> AlbumEntity? { nil }
    func artist(id: UUID) async throws -> ArtistEntity? { nil }
    func albums(by artist: String) async throws -> [AlbumEntity] { [] }
    func tracks(by artist: String) async throws -> [TrackEntity] { [] }
    private var details: [TrackEntity] = []
    private var detailGate: (id: UUID, lyrics: Bool, clock: ControlledTestClock)?
    private(set) var lyricRequests: [UUID] = []

    func configureDetails(tracks: [TrackEntity], suspendedID: UUID, holdLyrics: Bool, clock: ControlledTestClock) {
        details = tracks
        detailGate = (suspendedID, holdLyrics, clock)
    }

    // Simulate a storage read that still delivers its value when the caller cancels.
    func track(id: UUID) async throws -> TrackEntity? {
        if let gate = detailGate, gate.id == id, !gate.lyrics { try? await gate.clock.sleep(for: .seconds(1)) }
        return details.first { $0.id == id }
    }

    func lyrics(forTrack id: UUID) async throws -> String? {
        lyricRequests.append(id)
        if let gate = detailGate, gate.id == id, gate.lyrics { try? await gate.clock.sleep(for: .seconds(1)) }
        return details.first { $0.id == id }?.title
    }
    func tracks(inGenre _: String, page: Int, pageSize _: Int, sort _: LibrarySortOption) async throws -> Page<TrackEntity> {
        Page(items: [], hasMore: false, nextPage: page + 1, totalCount: 0)
    }

    private struct TrackRequestKey: Hashable {
        let page: Int
        let query: String?
    }

    private struct PendingRequest {
        let id: UUID
        let continuation: CheckedContinuation<Page<TrackEntity>, any Error>
    }

    /// A request or a wait a test leaves unresolved ends after this long, so
    /// a broken test fails instead of holding the shared simulator.
    private static let timeout: Duration = .seconds(10)

    private var trackContinuations: [TrackRequestKey: [PendingRequest]] = [:]
    private var trackRequests: [TrackRequestKey] = []
    private var trackRequestPageSizes: [Int] = []
    private var requestCountWaiters: [
        (id: UUID, count: Int, continuation: CheckedContinuation<Void, Never>)
    ] = []

    func tracks(
        page: Int,
        pageSize: Int,
        searchQuery: String?,
        sort _: LibrarySortOption
    ) async throws -> Page<TrackEntity> {
        let key = TrackRequestKey(page: page, query: searchQuery)
        trackRequests.append(key)
        trackRequestPageSizes.append(pageSize)
        resumeSatisfiedWaiters()

        let id = UUID()
        Task { [weak self] in
            guard (try? await Task.sleep(for: Self.timeout)) != nil else { return }
            await self?.expireRequest(id, key: key)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                trackContinuations[key, default: []].append(PendingRequest(id: id, continuation: continuation))
            }
        } onCancel: {
            // The controlled boundary intentionally completes cancelled work so
            // the view model's generation check is exercised.
        }
    }

    func waitForTrackRequestCount(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        guard trackRequests.count < count else { return }
        let id = UUID()
        let timeout = Task { [weak self] in
            guard (try? await Task.sleep(for: Self.timeout)) != nil else { return }
            await self?.expireWaiter(id, file: file, line: line)
        }
        await withCheckedContinuation { continuation in
            requestCountWaiters.append((id, count, continuation))
        }
        timeout.cancel()
    }

    /// Fails a request nobody completed; the test's own assertions then fail.
    private func expireRequest(_ id: UUID, key: TrackRequestKey) {
        guard var pending = trackContinuations[key], let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let request = pending.remove(at: index)
        trackContinuations[key] = pending.isEmpty ? nil : pending
        request.continuation.resume(throwing: MockError.expected)
    }

    private func expireWaiter(_ id: UUID, file: StaticString, line: UInt) {
        guard let index = requestCountWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = requestCountWaiters.remove(at: index)
        XCTFail("Timed out waiting for \(waiter.count) track requests; \(trackRequests.count) arrived", file: file, line: line)
        waiter.continuation.resume()
    }

    func trackRequestCount() -> Int {
        trackRequests.count
    }

    func lastTrackRequest() -> (page: Int, pageSize: Int, query: String?)? {
        guard let key = trackRequests.last, let pageSize = trackRequestPageSizes.last else { return nil }
        return (key.page, pageSize, key.query)
    }

    func completeTrackRequest(
        page: Int,
        query: String?,
        with result: Page<TrackEntity>
    ) {
        let key = TrackRequestKey(page: page, query: query)
        guard var continuations = trackContinuations[key], !continuations.isEmpty else { return }

        let request = continuations.removeFirst()
        trackContinuations[key] = continuations.isEmpty ? nil : continuations
        request.continuation.resume(returning: result)
    }

    func failTrackRequest(page: Int = 0, query: String?) {
        let key = TrackRequestKey(page: page, query: query)
        guard var continuations = trackContinuations[key], !continuations.isEmpty else { return }
        let request = continuations.removeFirst()
        trackContinuations[key] = continuations.isEmpty ? nil : continuations
        request.continuation.resume(throwing: MockError.expected)
    }

    func albums(
        page: Int,
        pageSize _: Int,
        searchQuery _: String?,
        sort _: LibrarySortOption = .titleAscending
    ) async throws -> Page<AlbumEntity> {
        Page(items: albumItems, hasMore: false, nextPage: page + 1, totalCount: albumItems.count)
    }

    func artists(
        page: Int,
        pageSize _: Int,
        searchQuery _: String?,
        sort _: LibrarySortOption = .titleAscending
    ) async throws -> Page<ArtistEntity> {
        Page(items: [], hasMore: false, nextPage: page + 1, totalCount: 0)
    }

    func playlists(
        page: Int,
        pageSize _: Int,
        searchQuery _: String?,
        sort _: LibrarySortOption = .titleAscending
    ) async throws -> Page<PlaylistEntity> {
        Page(items: [], hasMore: false, nextPage: page + 1, totalCount: 0)
    }

    func tracks(inAlbum albumId: UUID) async throws -> [TrackEntity] {
        []
    }

    func recentAdditions(limit _: Int) async throws -> [TrackEntity] {
        []
    }

    func libraryStatistics() async throws -> LibraryStatisticsEntity {
        LibraryStatisticsEntity(
            trackCount: 0,
            albumCount: 0,
            artistCount: 0,
            playlistCount: 0,
            totalDuration: 0,
            totalFileSize: 0,
            losslessTrackCount: 0,
            hiResTrackCount: 0
        )
    }

    private func resumeSatisfiedWaiters() {
        var pending: [(id: UUID, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in requestCountWaiters {
            if trackRequests.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                pending.append(waiter)
            }
        }
        requestCountWaiters = pending
    }
}

private actor MockLibraryRepository: LibraryRepository {
    func uniqueGenres() async throws -> [String] { [] }
    func album(id: UUID) async throws -> AlbumEntity? { nil }
    func artist(id: UUID) async throws -> ArtistEntity? { nil }
    func albums(by artist: String) async throws -> [AlbumEntity] { [] }
    func tracks(by artist: String) async throws -> [TrackEntity] { [] }
    func track(id _: UUID) async throws -> TrackEntity? { nil }
    func lyrics(forTrack _: UUID) async throws -> String? { nil }
    func tracks(inGenre _: String, page: Int, pageSize _: Int, sort _: LibrarySortOption) async throws -> Page<TrackEntity> {
        Page(items: [], hasMore: false, nextPage: page + 1, totalCount: 0)
    }

    private var trackPages: [Page<TrackEntity>] = []
    private var trackErrors: [Int: Error] = [:]

    func configureTrackPages(_ pages: [Page<TrackEntity>]) {
        trackPages = pages
    }

    func configureTrackError(page: Int, error: Error) {
        trackErrors[page] = error
    }

    func tracks(
        page: Int,
        pageSize _: Int,
        searchQuery _: String?,
        sort _: LibrarySortOption = .recentlyAdded
    ) async throws -> Page<TrackEntity> {
        if let error = trackErrors[page] {
            throw error
        }
        guard page < trackPages.count else {
            return Page(items: [], hasMore: false, nextPage: page + 1, totalCount: 0)
        }
        return trackPages[page]
    }

    func albums(
        page: Int,
        pageSize _: Int,
        searchQuery _: String?,
        sort _: LibrarySortOption = .titleAscending
    ) async throws -> Page<AlbumEntity> {
        Page(items: [], hasMore: false, nextPage: page + 1, totalCount: 0)
    }

    func artists(
        page: Int,
        pageSize _: Int,
        searchQuery _: String?,
        sort _: LibrarySortOption = .titleAscending
    ) async throws -> Page<ArtistEntity> {
        Page(items: [], hasMore: false, nextPage: page + 1, totalCount: 0)
    }

    func playlists(
        page: Int,
        pageSize _: Int,
        searchQuery _: String?,
        sort _: LibrarySortOption = .titleAscending
    ) async throws -> Page<PlaylistEntity> {
        Page(items: [], hasMore: false, nextPage: page + 1, totalCount: 0)
    }

    func tracks(inAlbum albumId: UUID) async throws -> [TrackEntity] {
        []
    }

    func recentAdditions(limit _: Int) async throws -> [TrackEntity] { [] }

    func libraryStatistics() async throws -> LibraryStatisticsEntity {
        LibraryStatisticsEntity(
            trackCount: trackPages.first?.items.count ?? 0,
            albumCount: 0,
            artistCount: 0,
            playlistCount: 0,
            totalDuration: 0,
            totalFileSize: 0,
            losslessTrackCount: 0,
            hiResTrackCount: 0
        )
    }
}

private enum MockError: LocalizedError {
    case expected

    var errorDescription: String? {
        "expected failure"
    }
}
