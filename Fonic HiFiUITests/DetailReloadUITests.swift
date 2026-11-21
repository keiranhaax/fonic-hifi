import XCTest

/// Album and artist pages reload in place when the library changes: rows,
/// scroll position and the artist's Albums or All Tracks choice stay, and the
/// new data shows without a loading spinner.
@MainActor
final class DetailReloadUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func launch() -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestLibraryData", "-UITestCollectionData", "-UITestNoCurrentTrack",
            "-UITestResetQueuePersistence",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ]
        app.launch()
        addTeardownBlock { app.terminate() }
        app.tabBars.buttons["Library"].tap()
        return app
    }

    /// A favorite change bumps the library revision, which reloads the page.
    private func favorite(_ title: String, in app: XCUIApplication) {
        let more = app.buttons["More actions for \(title)"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        more.tap()
        let add = app.buttons["Add to Favorites"]
        XCTAssertTrue(add.waitForExistence(timeout: 3))
        add.tap()
    }

    private func assertNoSpinner(_ label: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0 ..< 10 {
            XCTAssertFalse(app.staticTexts[label].exists, "\(label) replaced the page", file: file, line: line)
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    func testAlbumReloadsInPlaceWithTheNewFavorite() {
        let app = launch()
        app.buttons["Albums"].tap()
        let album = app.buttons["Open album Semantic Album by Semantic Artist"]
        XCTAssertTrue(album.waitForExistence(timeout: 10))
        album.tap()
        let more = app.buttons["More actions for Mirrors"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        app.scrollAboveBottomBars(more, in: app.scrollViews["AlbumDetailScroll"])

        favorite("Mirrors", in: app)
        assertNoSpinner("Loading tracks…", in: app)
        XCTAssertTrue(app.buttons["Play Mirrors"].exists)

        // The reload keeps the scroll position, so the row is still clear.
        app.assertAboveBottomBars(more)
        more.tap()
        XCTAssertTrue(app.buttons["Remove from Favorites"].waitForExistence(timeout: 5), "The reloaded row carries the new flag")
    }

    func testArtistKeepsAllTracksAcrossALibraryChange() {
        let app = launch()
        app.buttons["Artists"].tap()
        let artist = app.buttons["Open artist Semantic Artist"]
        XCTAssertTrue(artist.waitForExistence(timeout: 10))
        artist.tap()
        let scroll = app.scrollViews["ArtistDetailScroll"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 5))
        scroll.buttons["All Tracks"].tap()
        let song = scroll.buttons["Play Mirrors"]
        XCTAssertTrue(song.waitForExistence(timeout: 5))
        app.scrollAboveBottomBars(song, in: scroll)

        favorite("Mirrors", in: app)
        assertNoSpinner("Loading artist…", in: app)
        XCTAssertTrue(song.exists, "All Tracks stays selected after the reload")
    }
}
