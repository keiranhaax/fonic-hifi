import XCTest

/// The widgets' `fonichifi://` links land where they promise.
@MainActor
final class AppLinkUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestResetQueuePersistence",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ] + extra
        app.launch()
        addTeardownBlock { app.terminate() }
        XCTAssertTrue(app.tabBars.buttons["Home"].waitForExistence(timeout: 10))
        return app
    }

    private func open(_ link: String, in app: XCUIApplication) throws {
        app.open(try XCTUnwrap(URL(string: link)))
    }

    func testLibraryLinkSelectsTheLibraryTab() throws {
        let app = launch(["-UITestNoCurrentTrack"])
        try open("fonichifi://library", in: app)
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Library"].isSelected)
    }

    func testNowPlayingLinkOpensThePlayerOnlyOverACurrentTrack() throws {
        let idle = launch(["-UITestNoCurrentTrack"])
        try open("fonichifi://nowplaying", in: idle)
        XCTAssertTrue(idle.tabBars.buttons["Home"].waitForExistence(timeout: 5))
        XCTAssertFalse(
            idle.buttons["DismissNowPlayingButton"].waitForExistence(timeout: 3),
            "Not Playing must not open an empty player"
        )
        idle.terminate()

        let playing = launch()
        try open("fonichifi://nowplaying", in: playing)
        XCTAssertTrue(playing.buttons["DismissNowPlayingButton"].waitForExistence(timeout: 5))
    }
}
