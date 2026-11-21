import XCTest

/// Track row menus present their sheets from a host that outlives the rows.
@MainActor
final class TrackRowMenuUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestLibraryData", "-UITestNoCurrentTrack",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ] + extra
        app.launch()
        addTeardownBlock { app.terminate() }
        return app
    }

    /// The shared menu's items, in every list that uses it.
    private func assertSharedItems(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for item in ["Play Next", "Add to Queue", "Add to Playlist…", "Track Info", "Remove from Library…"] {
            XCTAssertTrue(app.buttons[item].waitForExistence(timeout: 3), "Missing \(item)", file: file, line: line)
        }
    }

    func testSearchResultOpensAddToPlaylistFromItsMenu() {
        let app = launch()

        let searchTab = app.tabBars.buttons["Search"]
        XCTAssertTrue(searchTab.waitForExistence(timeout: 10))
        searchTab.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Semantic\n")

        let row = app.buttons["Play Semantic Track by Semantic Artist"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 1.2)
        assertSharedItems(in: app)
        app.buttons["Add to Playlist…"].tap()
        XCTAssertTrue(app.navigationBars["Add to Playlist"].waitForExistence(timeout: 5))
    }

    func testAddToQueueConfirmsWithABriefMessage() {
        let app = launch()
        app.tabBars.buttons["Library"].tap()
        let row = app.buttons["Play Semantic Track by Semantic Artist"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.press(forDuration: 1.2)
        let add = app.buttons["Add to Queue"]
        XCTAssertTrue(add.waitForExistence(timeout: 3))
        add.tap()

        // Checked at once: waitForExistence first polls after a second, and
        // the message is brief by design.
        let banner = app.descendants(matching: .any)["QueueFeedbackBanner"]
        XCTAssertTrue(banner.exists || banner.waitForExistence(timeout: 2))
        XCTAssertTrue(banner.waitForNonExistence(timeout: 6), "The message leaves on its own")
    }

    func testAlbumRowOffersTheSameMenuAndShowsTrackInfo() {
        let app = launch(["-UITestCollectionData"])
        app.tabBars.buttons["Library"].tap()
        app.buttons["Albums"].tap()
        let album = app.buttons["Open album Semantic Album by Semantic Artist"]
        XCTAssertTrue(album.waitForExistence(timeout: 10))
        album.tap()

        let more = app.buttons["More actions for Mirrors"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        app.scrollAboveBottomBars(more, in: app.scrollViews["AlbumDetailScroll"])
        more.tap()
        assertSharedItems(in: app)
        app.buttons["Track Info"].tap()
        XCTAssertTrue(app.navigationBars["Track Details"].waitForExistence(timeout: 5))
    }
}
