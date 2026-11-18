import XCTest

@testable import Fonic_HiFi

@MainActor
final class LibraryLoadingPresentationTests: XCTestCase {
    func testInitialLoadUsesBlockingMessage() {
        XCTAssertEqual(
            LibraryView.loadingOverlayMessage(
                selectedTab: .tracks,
                phase: .initial
            ),
            "Loading tracks…"
        )
    }

    func testPaginationDoesNotUseBlockingMessage() {
        XCTAssertNil(
            LibraryView.loadingOverlayMessage(
                selectedTab: .tracks,
                phase: .pagination
            )
        )
    }

    func testRefreshOfItemsOnScreenDoesNotUseBlockingMessage() {
        XCTAssertNil(
            LibraryView.loadingOverlayMessage(
                selectedTab: .tracks,
                phase: .initial,
                isSectionEmpty: false
            )
        )
    }

    func testSectionWhoseFirstLoadWasCancelledShowsNoEmptyState() {
        XCTAssertEqual(
            LibraryView.contentState(
                for: .tracks,
                phase: .idle,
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
                phase: .idle
            )
        )
    }

    // MARK: - Empty and Error States

    func testSectionWithItemsShowsContentDespiteFailureOrQuery() {
        XCTAssertEqual(
            LibraryView.contentState(
                for: .tracks,
                phase: .idle,
                isSectionEmpty: false,
                failure: .fetchFailed(section: .tracks, reason: "offline"),
                searchQuery: "beta",
                libraryTrackCount: 12
            ),
            .content
        )
    }

    func testEmptySectionStillLoadingLeavesTheLoadingOverlayInCharge() {
        XCTAssertEqual(
            LibraryView.contentState(
                for: .albums,
                phase: .initial,
                isSectionEmpty: true,
                failure: nil,
                searchQuery: nil,
                libraryTrackCount: nil
            ),
            .loading
        )
    }

    func testFailedFirstPageShowsInlineErrorBeforeAnyEmptyState() {
        let failure = LibraryViewModelError.fetchFailed(section: .albums, reason: "disk")

        XCTAssertEqual(
            LibraryView.contentState(
                for: .albums,
                phase: .idle,
                isSectionEmpty: true,
                failure: failure,
                searchQuery: "after",
                libraryTrackCount: 0
            ),
            .failed(message: failure.errorDescription ?? "")
        )
    }

    func testEmptySearchShowsSearchStateEvenInAnEmptyLibrary() {
        for trackCount in [0, 40] {
            XCTAssertEqual(
                LibraryView.contentState(
                    for: .tracks,
                    phase: .idle,
                    isSectionEmpty: true,
                    failure: nil,
                    searchQuery: "zzz",
                    libraryTrackCount: trackCount
                ),
                .noSearchResults(query: "zzz")
            )
        }
    }

    func testEmptyPlaylistsInALibraryWithMusicUseThePlaylistState() {
        XCTAssertEqual(
            LibraryView.contentState(
                for: .playlists,
                phase: .idle,
                isSectionEmpty: true,
                failure: nil,
                searchQuery: nil,
                libraryTrackCount: 40
            ),
            .emptySection(.playlists)
        )
    }

    func testWholeLibraryStateAppearsOnEverySectionOnlyWithoutTracks() {
        for tab in LibraryView.LibraryTab.allCases {
            XCTAssertEqual(
                LibraryView.contentState(
                    for: tab,
                    phase: .idle,
                    isSectionEmpty: true,
                    failure: nil,
                    searchQuery: nil,
                    libraryTrackCount: 0
                ),
                .emptyLibrary
            )
        }
    }

    func testWithoutStatisticsOnlyAnEmptyUnfilteredTrackListMeansAnEmptyLibrary() {
        XCTAssertEqual(
            LibraryView.contentState(
                for: .tracks,
                phase: .idle,
                isSectionEmpty: true,
                failure: nil,
                searchQuery: nil,
                libraryTrackCount: nil
            ),
            .emptyLibrary
        )
        XCTAssertEqual(
            LibraryView.contentState(
                for: .playlists,
                phase: .idle,
                isSectionEmpty: true,
                failure: nil,
                searchQuery: nil,
                libraryTrackCount: nil
            ),
            .emptySection(.playlists)
        )
    }
}
