import XCTest

/// Remove from Library deletes the track everywhere it was shown, and
/// playback does not keep a removed track.
@MainActor
final class LibraryRemovalUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    /// The library fixture holds one track, alone on its album.
    private func launch() -> XCUIApplication {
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
        return app
    }

    private func confirmRemoval(in app: XCUIApplication) {
        let remove = app.buttons["Remove from Library…"]
        XCTAssertTrue(remove.waitForExistence(timeout: 3))
        remove.tap()
        let confirm = app.buttons["Remove from Library"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        confirm.tap()
    }

    func testRemovingThePlayingTrackStopsItAndClearsThePlayer() {
        let app = launch()
        let row = app.buttons["Play Semantic Track by Semantic Artist"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let miniPlayer = app.buttons["Open Now Playing"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))

        row.press(forDuration: 1.2)
        confirmRemoval(in: app)

        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        XCTAssertTrue(miniPlayer.waitForNonExistence(timeout: 5), "A removed track must not stay on the playback surface")
    }

    func testRemovingAnAlbumsLastTrackClosesTheAlbum() {
        let app = launch()
        app.buttons["Albums"].tap()
        let album = app.buttons["Open album Semantic Album by Semantic Artist"]
        XCTAssertTrue(album.waitForExistence(timeout: 5))
        album.tap()
        let more = app.buttons["More actions for Semantic Track"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        more.tap()
        confirmRemoval(in: app)

        XCTAssertTrue(app.buttons["PlayAlbum"].waitForNonExistence(timeout: 5), "The emptied album's page closes")
        XCTAssertTrue(album.waitForNonExistence(timeout: 5))
    }
}
