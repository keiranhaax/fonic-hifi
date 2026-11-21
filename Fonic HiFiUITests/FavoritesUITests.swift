import XCTest

/// The Library's Favorites list follows the favorite toggle in track menus.
@MainActor
final class FavoritesUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func openFavorites(_ app: XCUIApplication) {
        app.buttons["LibraryMoreMenu"].tap()
        app.buttons["LibraryFavoritesMenuItem"].tap()
        XCTAssertTrue(app.navigationBars["Favorites"].waitForExistence(timeout: 5))
    }

    /// The fixture's seeded favorite state may change (Home's Favorites card
    /// uses it), so the test starts by making the track a favorite either way.
    private func makeFavorite(_ row: XCUIElement, in app: XCUIApplication) {
        row.press(forDuration: 1.2)
        let add = app.buttons["Add to Favorites"]
        let remove = app.buttons["Remove from Favorites"]
        XCTAssertTrue(add.waitForExistence(timeout: 3) || remove.exists)
        if add.exists {
            add.tap()
        } else {
            // Already a favorite: close the menu without changing anything by
            // tapping the dimmed backdrop over the navigation bar. A fixed
            // screen point can land on the Dynamic Island, which keeps the tap.
            app.navigationBars["Library"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
            XCTAssertTrue(remove.waitForNonExistence(timeout: 3))
        }
    }

    func testFavoritesListFollowsTheMenuToggle() {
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
        makeFavorite(row, in: app)

        openFavorites(app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        row.press(forDuration: 1.2)
        let unfavorite = app.buttons["Remove from Favorites"]
        XCTAssertTrue(unfavorite.waitForExistence(timeout: 3))
        unfavorite.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No Favorites"].waitForExistence(timeout: 5))

        // Back in the Library, the track's menu offers Add to Favorites again.
        app.navigationBars["Favorites"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 1.2)
        let favorite = app.buttons["Add to Favorites"]
        XCTAssertTrue(favorite.waitForExistence(timeout: 3))
        favorite.tap()
        openFavorites(app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
    }
}
