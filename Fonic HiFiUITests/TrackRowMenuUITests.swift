import XCTest

/// Track row menus present their sheets from a host that outlives the rows.
@MainActor
final class TrackRowMenuUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    func testSearchResultOpensAddToPlaylistFromItsMenu() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestLibraryData", "-UITestNoCurrentTrack",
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

        let row = app.buttons["Play Semantic Track by Semantic Artist"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 1.2)
        let add = app.buttons["Add to Playlist…"]
        XCTAssertTrue(add.waitForExistence(timeout: 3))
        add.tap()
        XCTAssertTrue(app.navigationBars["Add to Playlist"].waitForExistence(timeout: 5))
    }
}
