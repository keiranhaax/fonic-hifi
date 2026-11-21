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
}

private actor RequestLog {
    private(set) var last: (page: Int, pageSize: Int)?

    func record(page: Int, pageSize: Int) {
        last = (page, pageSize)
    }
}
