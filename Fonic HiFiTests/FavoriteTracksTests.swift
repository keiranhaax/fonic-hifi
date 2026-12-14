@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class FavoriteTracksTests: XCTestCase {
    private func entity(_ title: String, favorite: Bool = true) -> TrackEntity {
        TrackEntity(
            id: UUID(), title: title, artist: "Artist", album: "Album", albumArtist: nil,
            duration: 200, trackNumber: nil, discNumber: nil, genre: nil, year: nil,
            audioFormat: "FLAC", artworkSha: nil, fileURL: URL(fileURLWithPath: "/fixture/\(title).flac"),
            fileSize: 1, bitDepth: 16, sampleRate: 44_100, channels: 2, bitrate: nil,
            isLossless: true, dateAdded: .now, isFavorite: favorite
        )
    }

    private func pagedLoader(_ items: [TrackEntity], requests: RequestLog) -> FavoriteTracksModel.PageLoader {
        { page, pageSize in
            await requests.record(page: page, pageSize: pageSize)
            let start = min(items.count, page * pageSize)
            let end = min(items.count, start + pageSize)
            return Page(items: Array(items[start ..< end]), hasMore: end < items.count, nextPage: page + 1)
        }
    }

    func testFavoritesPageInAndRefreshReloadsEveryShownPage() async {
        let items = (0 ..< 5).map { entity("Track \($0)") }
        let requests = RequestLog()
        let model = FavoriteTracksModel(pageSize: 2, load: pagedLoader(items, requests: requests))

        await model.refresh()
        XCTAssertTrue(model.hasLoaded)
        XCTAssertEqual(model.tracks.count, 2)
        await model.loadNextPageIfNeeded(currentIndex: 1)
        XCTAssertEqual(model.tracks.map(\.id), items.prefix(4).map(\.id))

        await model.refresh()
        let last = await requests.last
        XCTAssertEqual(last?.page, 0)
        XCTAssertEqual(last?.pageSize, 4, "A refresh keeps the list's length")
        XCTAssertEqual(model.tracks.count, 4)
    }

    /// Serves `items` in pages, except that the first request for
    /// `failingPage` throws `error`.
    private func loader(
        _ items: [TrackEntity],
        failingFirstRequestFor failingPage: Int,
        with error: any Error
    ) -> FavoriteTracksModel.PageLoader {
        let failure = FailOnce()
        return { page, pageSize in
            if page == failingPage, await failure.shouldFail() { throw error }
            let start = min(items.count, page * pageSize)
            let end = min(items.count, start + pageSize)
            return Page(items: Array(items[start ..< end]), hasMore: end < items.count, nextPage: page + 1)
        }
    }

    func testACancelledFirstRefreshLeavesTheListUnloaded() async {
        let items = (0 ..< 3).map { entity("Track \($0)") }
        let model = FavoriteTracksModel(
            pageSize: 2,
            load: loader(items, failingFirstRequestFor: 0, with: CancellationError())
        )

        await model.refresh()
        XCTAssertFalse(model.hasLoaded, "A cancelled request has not shown that there are no favorites")
        XCTAssertNil(model.failure)

        await model.refresh()
        XCTAssertTrue(model.hasLoaded)
        XCTAssertEqual(model.tracks.count, 2)
        await model.loadNextPageIfNeeded(currentIndex: 1)
        XCTAssertEqual(model.tracks.map(\.id), items.map(\.id), "The cancelled request left paging free")
    }

    func testALaterPageClearsAnEarlierPageFailure() async {
        let items = (0 ..< 4).map { entity("Track \($0)") }
        let model = FavoriteTracksModel(
            pageSize: 2,
            load: loader(items, failingFirstRequestFor: 1, with: PageLoadFailure())
        )
        await model.refresh()

        await model.loadNextPageIfNeeded(currentIndex: 1)
        XCTAssertNotNil(model.failure)
        XCTAssertEqual(model.tracks.count, 2, "The rows on screen stay")

        await model.loadNextPageIfNeeded(currentIndex: 1)
        XCTAssertNil(model.failure, "A page that loads clears the earlier failure")
        XCTAssertEqual(model.tracks.map(\.id), items.map(\.id))
    }

    func testRetryLoadsThePageThatFailed() async {
        let items = (0 ..< 4).map { entity("Track \($0)") }
        let model = FavoriteTracksModel(
            pageSize: 2,
            load: loader(items, failingFirstRequestFor: 1, with: PageLoadFailure())
        )
        await model.refresh()
        await model.loadNextPageIfNeeded(currentIndex: 1)
        XCTAssertNotNil(model.failure)

        await model.retry()
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.tracks.map(\.id), items.map(\.id))
    }

    func testPlaybackListIsEveryFavoriteNotOnlyTheLoadedPages() async throws {
        let items = (0 ..< 5).map { entity("Track \($0)") }
        let model = FavoriteTracksModel(pageSize: 2, load: pagedLoader(items, requests: RequestLog()))
        await model.refresh()

        let all = try await model.allForPlayback()
        XCTAssertEqual(all.map(\.id), items.map(\.id))
    }

    func testSettingAFavoriteUpdatesTheLibraryQueueAndPlaybackSurface() async throws {
        let dataManager = try XCTUnwrap(DataManager.makePreviewDataManager())
        let track = Track(url: URL(fileURLWithPath: "/fixture/heart.flac"), title: "Heart", artist: "Artist", album: "Album", audioFormat: "FLAC")
        dataManager.mainContext.insert(track)
        try dataManager.mainContext.save()
        let queueManager = AudioQueueManager()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(enableTransitionValidation: false),
            queueManager: queueManager
        )
        facade.replaceQueue(with: [track], startIndex: 0)
        facade.setCurrentTrack(track)
        let revision = dataManager.libraryRevision

        try await TrackFavorites.set(true, trackID: track.id, dataManager: dataManager, audioEngine: facade)

        let favorites = try await dataManager.getFavoriteTracks(limit: 10)
        XCTAssertEqual(favorites.map(\.id), [track.id])
        XCTAssertEqual(queueManager.tracks.first?.isFavorite, true, "Queued entries carry the new flag")
        XCTAssertEqual(facade.currentTrack?.isFavorite, true)
        XCTAssertGreaterThan(dataManager.libraryRevision, revision, "Lists showing favorites refresh")
    }

    func testAFavoriteChangeIsConfirmedAndAFailureIsReportedAsALibraryFailure() async throws {
        let dataManager = try XCTUnwrap(DataManager.makePreviewDataManager())
        let track = Track(url: URL(fileURLWithPath: "/fixture/heart.flac"), title: "Heart", artist: "Artist", album: "Album", audioFormat: "FLAC")
        dataManager.mainContext.insert(track)
        try dataManager.mainContext.save()
        let facade = AudioEngineFacade(stateManager: PlaybackStateManager(enableTransitionValidation: false))
        let center = QueueFeedbackCenter()

        await TrackFavorites.setAndConfirm(
            true, trackID: track.id, title: track.title, dataManager: dataManager, audioEngine: facade, feedback: center
        )
        XCTAssertEqual(center.message?.kind, .favorited)
        XCTAssertEqual(center.message?.subject, "Heart")

        await TrackFavorites.setAndConfirm(
            false, trackID: track.id, title: track.title, dataManager: dataManager, audioEngine: facade, feedback: center
        )
        XCTAssertEqual(center.message?.kind, .unfavorited)
        let favorites = try await dataManager.getFavoriteTracks(limit: 10)
        XCTAssertTrue(favorites.isEmpty)

        // A track the library no longer has cannot be saved.
        await TrackFavorites.setAndConfirm(
            true, trackID: UUID(), title: "Gone", dataManager: dataManager, audioEngine: facade, feedback: center
        )
        XCTAssertEqual(center.message?.kind, .favoriteFailed)
        XCTAssertEqual(center.message?.subject, "Gone")

        await TrackFavorites.setAndConfirm(
            true, trackID: track.id, title: track.title, dataManager: nil, audioEngine: facade, feedback: center
        )
        XCTAssertEqual(center.message?.kind, .favoriteFailed, "An unavailable library is reported, not ignored")
        XCTAssertEqual(center.postCount, 4)
        XCTAssertNil(facade.playbackError, "A favorite failure is not a playback error")
    }
}

private struct PageLoadFailure: Error {}

private actor FailOnce {
    private var hasFailed = false

    /// True for the first call only.
    func shouldFail() -> Bool {
        defer { hasFailed = true }
        return !hasFailed
    }
}

private actor RequestLog {
    private(set) var last: (page: Int, pageSize: Int)?

    func record(page: Int, pageSize: Int) {
        last = (page, pageSize)
    }
}
