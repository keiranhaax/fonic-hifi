import XCTest

@MainActor
final class HomeMockupTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func launchApp(arguments: [String] = [], artwork: Bool = true) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestQueueData", "-UITestResetQueuePersistence",
            "-appearanceMode", "dark", "-artworkThemingEnabled", "YES",
        ] + (artwork ? ["-UITestArtwork"] : []) + arguments
        app.launch()
        addTeardownBlock { app.terminate() }
        XCTAssertTrue(app.buttons["HomeFeaturedTrack"].waitForExistence(timeout: 10))
        return app
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name + " - Layout"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }

    private func waitForMiniPlayer(_ title: String, in app: XCUIApplication) {
        let open = app.buttons["Open Now Playing"]
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS %@", title),
            object: open
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["DismissNowPlayingButton"].exists)
    }

    func testHomeArtworkFollowsTransportWithoutOpeningNowPlaying() {
        let app = launchApp()
        waitForMiniPlayer("Semantic Track", in: app)
        capture("Home - Bright Cover - Restored Paused", in: app)

        for title in ["Second Movement", "Night Signal", "Uncovered Track"] {
            app.buttons["Next Track"].tap()
            waitForMiniPlayer(title, in: app)
            capture("Home - " + title, in: app)
        }
        app.buttons["Pause"].tap()
        XCTAssertTrue(app.buttons["Play"].waitForExistence(timeout: 5))
        waitForMiniPlayer("Uncovered Track", in: app)
        capture("Home - Missing Cover - Paused", in: app)
    }

    func testHeroPagingAndCollectionPlayback() {
        let app = launchApp()
        let featured = app.buttons["HomeFeaturedTrack"]
        XCTAssertGreaterThan(featured.frame.width, app.windows.firstMatch.frame.width * 0.8)
        XCTAssertLessThan(featured.frame.height, featured.frame.width * 0.8)
        XCTAssertTrue(app.buttons["Play My Mix"].isHittable)
        XCTAssertTrue(app.buttons["Open artist Semantic Artist"].isHittable)
        // Preview launches report the model unavailable and this fixture seeds
        // four tracks, so Made for You stays local and no card replaces it.
        XCTAssertFalse(app.descendants(matching: .any)["HomeGeneratedMix"].exists)
        XCTAssertFalse(app.buttons["Play your recommendations"].exists)
        capture("Home - Initial Composition", in: app)

        featured.swipeLeft()
        let second = app.buttons.matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "HomeFeaturedAddition", "Play Second Movement by Semantic Artist")
        ).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        // Playing from Home keeps the listener on Home; the mini player follows.
        second.tap()
        waitForMiniPlayer("Second Movement", in: app)
        let favorites = app.buttons["Play Favorites"]
        XCTAssertTrue(favorites.waitForExistence(timeout: 5))
        favorites.tap()
        waitForMiniPlayer("Semantic Track", in: app)
    }

    func testHomeAppearanceAndLongTextVariants() {
        let variants: [(String, [String], Bool)] = [
            ("Light", ["-appearanceMode", "light"], true),
            ("Artwork Disabled", ["-artworkThemingEnabled", "NO"], true),
            ("Missing Artwork", [], false),
            ("Accessibility", ["-UITestAccessibilityText", "-UITestLongNowPlayingMetadata", "-showNowPlayingAnimation", "NO"], true),
        ]
        for (name, arguments, artwork) in variants {
            let app = launchApp(arguments: arguments, artwork: artwork)
            let featured = app.buttons["HomeFeaturedTrack"]
            XCTAssertTrue(featured.isHittable)
            XCTAssertGreaterThanOrEqual(featured.frame.height, 44)
            XCTAssertLessThanOrEqual(featured.frame.maxX, app.windows.firstMatch.frame.maxX)
            capture("Home - " + name, in: app)
            app.terminate()
        }
    }

    func testScrollingKeepsTransportAndNavigationAvailable() {
        let app = launchApp()
        app.swipeUp()
        XCTAssertTrue(app.buttons["Next Track"].isHittable)
        capture("Home - Scrolled Shelves", in: app)
        let tabs = app.tabBars
        for title in ["Library", "Search", "Settings", "Home"] {
            let tab = tabs.buttons[title]
            XCTAssertTrue(tab.isHittable)
            tab.tap()
            XCTAssertTrue(app.buttons["Open Now Playing"].waitForExistence(timeout: 5))
        }
        capture("Home - Returned From Tabs", in: app)
    }
}
