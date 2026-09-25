import XCTest

@MainActor
final class SearchPaginationUITests: XCTestCase {
    func testSearchPagingRetainsOtherCategoriesAndReturnState() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestLibraryData", "-UITestSearchPaginationData",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ]
        app.launch()
        addTeardownBlock { app.terminate() }
        let searchTab = app.tabBars.buttons["Search"]
        XCTAssertTrue(searchTab.waitForExistence(timeout: 10))
        searchTab.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Semantic\n")
        XCTAssertTrue(app.buttons["Play Semantic Track by Semantic Artist"].waitForExistence(timeout: 5))

        let loadMore = app.buttons["SearchLoadMore-tracks"]
        for _ in 0 ..< 12 where !loadMore.isHittable { app.swipeUp() }
        XCTAssertTrue(loadMore.isHittable)
        capture("Search - Initial page", app: app)
        loadMore.tap()
        let last = app.buttons["Play Semantic Track 30 by Semantic Artist"]
        for _ in 0 ..< 6 where !last.isHittable { app.swipeUp() }
        XCTAssertTrue(last.isHittable)
        XCTAssertFalse(loadMore.exists)

        let album = app.buttons["Open album Semantic Album by Semantic Artist"]
        let artist = app.buttons["Open artist Semantic Artist"]
        let playlist = app.buttons["Open playlist Semantic Playlist"]
        for _ in 0 ..< 4 where !playlist.isHittable { app.swipeUp() }
        XCTAssertTrue(album.isHittable)
        XCTAssertTrue(artist.isHittable)
        XCTAssertTrue(playlist.isHittable)
        capture("Search - All results and categories", app: app)
        album.tap()
        XCTAssertTrue(app.navigationBars["Semantic Album"].waitForExistence(timeout: 5))
        app.navigationBars["Semantic Album"].buttons["Done"].tap()
        XCTAssertTrue(playlist.waitForExistence(timeout: 5))
        app.tabBars.buttons["Home"].tap()
        app.tabBars.buttons["Search"].tap()
        XCTAssertTrue(playlist.waitForExistence(timeout: 5))
        XCTAssertFalse(loadMore.exists, "Returning to Search must retain its loaded pages")
    }

    private func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
