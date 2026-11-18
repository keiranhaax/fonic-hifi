import XCTest

/// Playlists can be renamed and deleted from the Library and from their detail.
@MainActor
final class PlaylistManagementUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func launchToPlaylists() -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestLibraryData", "-UITestNoCurrentTrack", "-UITestResetQueuePersistence",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ]
        app.launch()
        addTeardownBlock { app.terminate() }
        let library = app.tabBars.buttons["Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        library.tap()
        app.buttons["Playlists"].tap()
        XCTAssertTrue(app.buttons["Open playlist Semantic Playlist"].waitForExistence(timeout: 5))
        return app
    }

    func testRenameAndDeleteFromTheRowMenu() {
        let app = launchToPlaylists()
        app.buttons["Open playlist Semantic Playlist"].press(forDuration: 1.2)
        let rename = app.buttons["Rename…"]
        XCTAssertTrue(rename.waitForExistence(timeout: 3))
        rename.tap()

        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 30) + "Road Trip")
        app.alerts.buttons["Rename"].tap()

        let renamed = app.buttons["Open playlist Road Trip"]
        XCTAssertTrue(renamed.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Open playlist Semantic Playlist"].exists)

        // The row's swipe actions share the gesture with the paged section
        // switcher, so the menu is the path a test can drive.
        renamed.press(forDuration: 1.2)
        let delete = app.buttons["Delete Playlist…"]
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        delete.tap()
        let confirm = app.buttons["Delete Playlist"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        confirm.tap()
        XCTAssertTrue(renamed.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No Playlists"].waitForExistence(timeout: 5))
    }

    func testDeleteFromThePlaylistDetailReturnsToTheList() {
        let app = launchToPlaylists()
        app.buttons["Open playlist Semantic Playlist"].tap()
        let options = app.buttons["PlaylistOptionsMenu"]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        options.tap()
        app.buttons["Delete Playlist…"].tap()
        let confirm = app.buttons["Delete Playlist"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        confirm.tap()

        XCTAssertTrue(app.staticTexts["No Playlists"].waitForExistence(timeout: 5))
        XCTAssertFalse(options.exists)
    }
}
