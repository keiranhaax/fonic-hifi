import XCTest

@testable import Fonic_HiFi

@MainActor
final class LibraryLoadingPresentationTests: XCTestCase {
    func testInitialLoadUsesBlockingMessage() {
        XCTAssertEqual(
            LibraryView.loadingOverlayMessage(
                selectedTab: .tracks,
                phase: .initial,
                isSectionEmpty: true,
                hasLoaded: false
            ),
            "Loading tracks…"
        )
    }

    func testPaginationDoesNotUseBlockingMessage() {
        XCTAssertNil(
            LibraryView.loadingOverlayMessage(
                selectedTab: .tracks,
                phase: .pagination,
                isSectionEmpty: true,
                hasLoaded: false
            )
        )
    }

    func testRefreshOfItemsOnScreenDoesNotUseBlockingMessage() {
        XCTAssertNil(
            LibraryView.loadingOverlayMessage(
                selectedTab: .tracks,
                phase: .initial,
                isSectionEmpty: false,
                hasLoaded: true
            )
        )
    }

    func testSectionWhoseFirstLoadWasCancelledShowsNoEmptyState() {
        XCTAssertEqual(
            LibraryView.contentState(
                for: .tracks,
                isSectionEmpty: true,
                failure: nil,
                searchQuery: nil,
                libraryTrackCount: nil,
                hasLoaded: false
            ),
            .loading
        )
    }

    func testIdleSectionDoesNotUseBlockingMessage() {
        XCTAssertNil(
            LibraryView.loadingOverlayMessage(
                selectedTab: .albums,
                phase: .idle,
                isSectionEmpty: true,
                hasLoaded: false
            )
        )
    }

    // MARK: - Empty and Error States

    func testSectionWithItemsShowsContentDespiteFailureOrQuery() {
        XCTAssertEqual(
            LibraryView.contentState(
                for: .tracks,
                isSectionEmpty: false,
                failure: .fetchFailed(section: .tracks, reason: "offline"),
                searchQuery: "beta",
                libraryTrackCount: 12,
                hasLoaded: true
            ),
            .content
        )
    }

    func testEmptySectionStillLoadingLeavesTheLoadingOverlayInCharge() {
        XCTAssertEqual(
            LibraryView.contentState(
                for: .albums,
                isSectionEmpty: true,
                failure: nil,
                searchQuery: nil,
                libraryTrackCount: nil,
                hasLoaded: false
            ),
            .loading
        )
    }

    func testReturningToALoadedEmptySectionKeepsItsEmptyStateWithoutTheLoadingCard() {
        // Every return refetches in the background (phase .initial).
        XCTAssertNil(
            LibraryView.loadingOverlayMessage(
                selectedTab: .playlists,
                phase: .initial,
                isSectionEmpty: true,
                hasLoaded: true
            )
        )
        XCTAssertEqual(
            LibraryView.contentState(
                for: .playlists,
                isSectionEmpty: true,
                failure: nil,
                searchQuery: nil,
                libraryTrackCount: 40,
                hasLoaded: true
            ),
            .emptySection(.playlists)
        )
    }

    func testFailedFirstPageShowsInlineErrorBeforeAnyEmptyState() {
        let failure = LibraryViewModelError.fetchFailed(section: .albums, reason: "disk")

        XCTAssertEqual(
            LibraryView.contentState(
                for: .albums,
                isSectionEmpty: true,
                failure: failure,
                searchQuery: "after",
                libraryTrackCount: 0,
                hasLoaded: true
            ),
            .failed(message: failure.errorDescription ?? "")
        )
    }

    func testEmptySearchShowsSearchStateEvenInAnEmptyLibrary() {
        for trackCount in [0, 40] {
            XCTAssertEqual(
                LibraryView.contentState(
                    for: .tracks,
                    isSectionEmpty: true,
                    failure: nil,
                    searchQuery: "zzz",
                    libraryTrackCount: trackCount,
                    hasLoaded: true
                ),
                .noSearchResults(query: "zzz")
            )
        }
    }

    func testEmptyPlaylistsInALibraryWithMusicUseThePlaylistState() {
        XCTAssertEqual(
            LibraryView.contentState(
                for: .playlists,
                isSectionEmpty: true,
                failure: nil,
                searchQuery: nil,
                libraryTrackCount: 40,
                hasLoaded: true
            ),
            .emptySection(.playlists)
        )
    }

    func testWholeLibraryStateAppearsOnEverySectionOnlyWithoutTracks() {
        for tab in LibraryView.LibraryTab.allCases {
            XCTAssertEqual(
                LibraryView.contentState(
                    for: tab,
                    isSectionEmpty: true,
                    failure: nil,
                    searchQuery: nil,
                    libraryTrackCount: 0,
                    hasLoaded: true
                ),
                .emptyLibrary
            )
        }
    }

    func testWithoutStatisticsOnlyAnEmptyUnfilteredTrackListMeansAnEmptyLibrary() {
        XCTAssertEqual(
            LibraryView.contentState(
                for: .tracks,
                isSectionEmpty: true,
                failure: nil,
                searchQuery: nil,
                libraryTrackCount: nil,
                hasLoaded: true
            ),
            .emptyLibrary
        )
        XCTAssertEqual(
            LibraryView.contentState(
                for: .playlists,
                isSectionEmpty: true,
                failure: nil,
                searchQuery: nil,
                libraryTrackCount: nil,
                hasLoaded: true
            ),
            .emptySection(.playlists)
        )
    }
}
