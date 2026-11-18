import XCTest

/// Favorites set from a track menu show in the Library's Favorites list.
@MainActor
final class FavoritesUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    func testFavoriteFromTheMenuAppearsInFavoritesAndLeavesWhenRemoved() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestLibraryData", "-UITestNoCurrentTrack", "-UITestResetQueuePersistence",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ]
        app.launch()
        addTeardownBlock { app.terminate() }
        app.tabBars.buttons["Library"].tap()

        let row = app.buttons["Play Semantic Track by Semantic Artist"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.press(forDuration: 1.2)
        let favorite = app.buttons["Add to Favorites"]
        XCTAssertTrue(favorite.waitForExistence(timeout: 3))
        favorite.tap()

        app.buttons["LibraryMoreMenu"].tap()
        app.buttons["LibraryFavoritesMenuItem"].tap()
        XCTAssertTrue(app.navigationBars["Favorites"].waitForExistence(timeout: 5))
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        row.press(forDuration: 1.2)
        let unfavorite = app.buttons["Remove from Favorites"]
        XCTAssertTrue(unfavorite.waitForExistence(timeout: 3))
        unfavorite.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No Favorites"].waitForExistence(timeout: 5))
    }
}
