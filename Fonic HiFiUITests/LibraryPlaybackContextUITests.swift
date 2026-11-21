import XCTest

/// A row tap in the Library plays the list it was tapped in, so playback
/// continues to the next row instead of stopping after the chosen track.
@MainActor
final class LibraryPlaybackContextUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    /// The library fixture's tracks share a ten-second silent file, so the
    /// queue advances within the test's wait. Nothing is current at launch.
    private func launch() -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestLibraryData", "-UITestCollectionData",
            "-UITestNoCurrentTrack", "-UITestResetQueuePersistence",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ]
        app.launch()
        addTeardownBlock { app.terminate() }
        return app
    }

    private func waitForValue(_ value: String, on element: XCUIElement, timeout: TimeInterval) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", value),
            object: element
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, element.debugDescription)
    }

    func testLibraryTrackRowSpeaksPlaybackAndItsInfoButtonFillsItsTarget() {
        let app = launch()
        app.tabBars.buttons["Library"].tap()

        // A tap near the corner of the 44-point frame, well outside the glyph.
        let info = app.buttons["Track information for Mirrors"]
        XCTAssertTrue(info.waitForExistence(timeout: 10))
        info.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.08)).tap()
        let details = app.navigationBars["Track Details"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        details.buttons["Done"].tap()

        let row = app.buttons["Play Mirrors by Semantic Artist"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "Now playing"), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 10), .completed, row.debugDescription)
    }

    func testAlbumRowTapPlaysOnThroughTheAlbum() {
        let app = launch()
        app.tabBars.buttons["Library"].tap()
        app.buttons["Albums"].tap()
        let album = app.buttons["Open album Semantic Album by Semantic Artist"]
        XCTAssertTrue(album.waitForExistence(timeout: 10))
        album.tap()

        let chosen = app.buttons["Play Mirrors"]
        XCTAssertTrue(chosen.waitForExistence(timeout: 5))
        app.scrollAboveBottomBars(chosen, in: app.scrollViews["AlbumDetailScroll"])
        chosen.tap()
        waitForValue("Playing", on: chosen, timeout: 10)

        // Only a queue built from the album reaches the next row; a lone
        // track would stop when its file ends.
        let next = app.buttons["Play Lost in Between"]
        waitForValue("Playing", on: next, timeout: 30)
        XCTAssertFalse(app.buttons["DismissNowPlayingButton"].exists)
    }
}
