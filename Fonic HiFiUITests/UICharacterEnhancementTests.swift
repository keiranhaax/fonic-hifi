import XCTest

@MainActor
final class UICharacterEnhancementTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func launchApp(arguments: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData",
            "-UITestQueueData",
            "-UITestArtwork",
            "-UITestResetQueuePersistence",
        ] + arguments
        app.launch()
        addTeardownBlock { app.terminate() }
        return app
    }

    private func openPlayer(in app: XCUIApplication) {
        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
        miniPlayer.tap()
        XCTAssertTrue(app.buttons["DismissNowPlayingButton"].waitForExistence(timeout: 5))
    }

    private func openQueue(in app: XCUIApplication) {
        let queue = app.buttons["Show queue"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        queue.tap()
        XCTAssertTrue(app.navigationBars["Queue"].waitForExistence(timeout: 5))
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name + " - Accessibility Layout"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }

    private func assertTarget(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertGreaterThanOrEqual(element.frame.width, 43.99)
        XCTAssertGreaterThanOrEqual(element.frame.height, 43.99)
        XCTAssertGreaterThanOrEqual(element.frame.minX, app.windows.firstMatch.frame.minX)
        XCTAssertLessThanOrEqual(element.frame.maxX, app.windows.firstMatch.frame.maxX)
    }

    private func assertPlayerTitle(_ title: String, in app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["NowPlayingTrackTitle"].wait(for: \.label, toEqual: title, timeout: 5))
    }

    func testHomeFeaturedSleeveKeepsPlaybackAction() {
        let app = launchApp(arguments: ["-appearanceMode", "light"])
        let featured = app.buttons["HomeFeaturedTrack"]
        XCTAssertTrue(featured.waitForExistence(timeout: 10))
        XCTAssertEqual(featured.label, "Play Semantic Track by Semantic Artist")
        XCTAssertTrue(featured.isHittable)
        XCTAssertGreaterThan(featured.frame.width, app.windows.firstMatch.frame.width * 0.8)
        // The spotlight holds all four fixture additions, so no shelf repeats them.
        XCTAssertFalse(app.scrollViews["HomeRecentTrackCarousel"].exists)
        assertTarget(featured, in: app)
        capture("Home - Featured Sleeve - Light", in: app)

        featured.tap()
        XCTAssertFalse(app.buttons["DismissNowPlayingButton"].waitForExistence(timeout: 1))
        openPlayer(in: app)
        assertPlayerTitle("Semantic Track", in: app)
        XCTAssertTrue(app.buttons["NowPlayingPlayPauseButton"].isHittable)
        capture("Home - Featured Playback", in: app)
        app.buttons["DismissNowPlayingButton"].tap()
        XCTAssertTrue(featured.waitForExistence(timeout: 5))
    }

    func testQueueDistinguishesUpcomingTracksAndPreservesEditing() {
        let app = launchApp()
        openPlayer(in: app)
        openQueue(in: app)

        let current = app.buttons["Semantic Track"]
        let second = app.buttons["Second Movement"]
        let uncovered = app.buttons["Uncovered Track"]
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        XCTAssertEqual(current.value as? String, "Semantic Artist, Paused")
        XCTAssertEqual(second.value as? String, "Semantic Artist, Up Next")
        XCTAssertEqual(uncovered.value as? String, "Semantic Artist, Up Next")
        assertTarget(current, in: app)
        assertTarget(second, in: app)
        capture("Queue - Local Covers and Missing Cover", in: app)

        second.swipeLeft()
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        delete.tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Up Next · 2 tracks"].exists)

        app.buttons["Night Signal"].tap()
        app.navigationBars["Queue"].buttons["Done"].tap()
        assertPlayerTitle("Night Signal", in: app)
        capture("Now Playing - Dark Sleeve", in: app)
        openQueue(in: app)
        XCTAssertEqual(app.buttons["Night Signal"].value as? String, "Semantic Artist, Playing")
    }

    func testAccessibilityTextKeepsHomeAndQueueUsable() {
        let app = launchApp(arguments: [
            "-UITestAccessibilityText",
            "-UITestLongNowPlayingMetadata",
            "-showNowPlayingAnimation", "NO",
        ])
        let featured = app.buttons["HomeFeaturedTrack"]
        XCTAssertTrue(featured.waitForExistence(timeout: 10))
        assertTarget(featured, in: app)
        capture("Home - Accessibility Text", in: app)
        openPlayer(in: app)
        openQueue(in: app)

        let current = app.buttons["Semantic Track"]
        let second = app.buttons["Second Movement — Echoes Across the Longest Room"]
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        XCTAssertTrue(second.exists)
        assertTarget(current, in: app)
        assertTarget(second, in: app)
        XCTAssertGreaterThan(second.frame.height, current.frame.height)
        XCTAssertEqual(second.value as? String, "Fonic Ensemble with the Signal Paths Orchestra, Up Next")
        XCTAssertTrue(app.navigationBars["Queue"].buttons["Done"].isHittable)
        capture("Queue - Accessibility Text", in: app)
        app.navigationBars["Queue"].buttons["Done"].tap()
        XCTAssertTrue(app.buttons["DismissNowPlayingButton"].isHittable)
        capture("Now Playing - Animations Disabled", in: app)
    }

    func testPlayingTrackSurvivesBackgroundAndReturnWithoutAnActivationError() {
        let app = launchApp()
        let featured = app.buttons["HomeFeaturedTrack"]
        XCTAssertTrue(featured.waitForExistence(timeout: 10))
        featured.tap()
        openPlayer(in: app)
        assertPlayerTitle("Semantic Track", in: app)
        let transport = app.buttons["NowPlayingPlayPauseButton"]
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 5))

        let progress = app.otherElements["Playback progress"]
        let before = progress.value as? String
        XCTAssertNotNil(before)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))

        assertPlayerTitle("Semantic Track", in: app)
        XCTAssertEqual(transport.label, "Pause")
        XCTAssertFalse(app.otherElements["NowPlayingPlaybackErrorBanner"].exists)
        let advanced = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value != nil AND value != %@", before ?? ""),
            object: progress
        )
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 4), .completed)
        transport.tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Play", timeout: 5))
    }

    func testPauseInMiniPlayerThenExpandAndResume() {
        let app = launchApp()
        let featured = app.buttons["HomeFeaturedTrack"]
        XCTAssertTrue(featured.waitForExistence(timeout: 10))
        featured.tap()
        let mini = app.otherElements["MiniPlayer"]
        let pause = mini.buttons["Pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.tap()
        XCTAssertTrue(mini.buttons["Play"].waitForExistence(timeout: 5))

        mini.buttons["Open Now Playing"].tap()
        let transport = app.buttons["NowPlayingPlayPauseButton"]
        XCTAssertTrue(transport.waitForExistence(timeout: 5))
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Play", timeout: 5))
        assertPlayerTitle("Semantic Track", in: app)
        transport.tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 5))
        app.buttons["DismissNowPlayingButton"].tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        openPlayer(in: app)
        assertPlayerTitle("Semantic Track", in: app)
    }

    func testTrackChangesAndPlayerReopeningKeepControlsUsable() {
        let app = launchApp()
        openPlayer(in: app)
        for title in ["Second Movement", "Night Signal", "Uncovered Track"] {
            app.buttons["Next track"].tap()
            assertPlayerTitle(title, in: app)
            XCTAssertTrue(app.buttons["NowPlayingArtwork"].isHittable)
            XCTAssertTrue(app.buttons["NowPlayingPlayPauseButton"].isHittable)
        }
        capture("Now Playing - Missing Cover After Track Changes", in: app)
        for _ in 0..<2 {
            app.buttons["DismissNowPlayingButton"].tap()
            openPlayer(in: app)
            assertPlayerTitle("Uncovered Track", in: app)
        }
    }

    func testCoverWithAnimationsOffStillSwipesAndDismissesVertically() {
        let app = launchApp(arguments: ["-showNowPlayingAnimation", "NO"])
        openPlayer(in: app)
        let cover = app.buttons["NowPlayingArtwork"]
        XCTAssertTrue(cover.waitForExistence(timeout: 5))
        cover.swipeLeft()
        assertPlayerTitle("Second Movement", in: app)
        cover.swipeDown()
        XCTAssertTrue(app.buttons["DismissNowPlayingButton"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Open Now Playing"].isHittable)
    }

    func testCoverSwipeAdvancesOnceAndStopsAtTheEndOfTheQueue() {
        let app = launchApp()
        openPlayer(in: app)
        let cover = app.buttons["NowPlayingArtwork"]
        XCTAssertTrue(cover.waitForExistence(timeout: 5))
        assertPlayerTitle("Semantic Track", in: app)

        let start = cover.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.6))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -34, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        assertPlayerTitle("Semantic Track", in: app)
        for title in ["Second Movement", "Night Signal", "Uncovered Track"] {
            cover.swipeLeft(velocity: .slow)
            assertPlayerTitle(title, in: app)
            XCTAssertTrue(app.buttons["NowPlayingPlayPauseButton"].isHittable)
        }

        let next = app.buttons["Next track"]
        XCTAssertTrue(next.wait(for: \.isEnabled, toEqual: false, timeout: 5))
        cover.swipeLeft()
        assertPlayerTitle("Uncovered Track", in: app)
        XCTAssertTrue(app.buttons["NowPlayingPlayPauseButton"].wait(for: \.label, toEqual: "Pause", timeout: 5))
        cover.tap()
        XCTAssertTrue(app.navigationBars["Track Details"].waitForExistence(timeout: 5))
    }

    func testScrubbingKeepsPausedTransportAnchored() {
        let app = launchApp()
        let featured = app.buttons["HomeFeaturedTrack"]
        XCTAssertTrue(featured.waitForExistence(timeout: 10))
        featured.tap()
        openPlayer(in: app)
        assertPlayerTitle("Semantic Track", in: app)
        let transport = app.buttons["NowPlayingPlayPauseButton"]
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 5))
        transport.tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Play", timeout: 5))
        let transportFrame = transport.frame

        let progress = app.otherElements["Playback progress"]
        XCTAssertTrue(progress.isHittable)
        assertTarget(progress, in: app)
        progress.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            .press(
                forDuration: 0.1,
                thenDragTo: progress.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5))
            )
        // Scrubbing is relative: the 45% drag moves the paused position by
        // about 27 of the fixture's 60 seconds instead of jumping to the touch.
        let updatedProgress = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement,
                      let value = element.value as? String,
                      value.hasSuffix("seconds of 1 minute"),
                      let number = value.split(separator: " ").first,
                      let seconds = Int(number) else { return false }
                return (24...31).contains(seconds)
            },
            object: progress
        )
        XCTAssertEqual(XCTWaiter.wait(for: [updatedProgress], timeout: 5), .completed)
        XCTAssertEqual(transport.label, "Play")
        XCTAssertEqual(transport.frame, transportFrame)
        capture("Now Playing - Paused Scrubbing", in: app)

        // Drag back by the same width, lifting away from the bar partway.
        // The fine portion should leave us well above the original position.
        let start = progress.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
        start.press(
            forDuration: 0.1,
            thenDragTo: start.withOffset(CGVector(dx: -progress.frame.width * 0.45, dy: -112)),
            withVelocity: .slow,
            thenHoldForDuration: 0.3
        )
        let finePosition = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let value = (object as? XCUIElement)?.value as? String,
                      let number = value.split(separator: " ").first,
                      let seconds = Int(number) else { return false }
                return (6...19).contains(seconds)
            },
            object: progress
        )
        XCTAssertEqual(XCTWaiter.wait(for: [finePosition], timeout: 5), .completed)
        XCTAssertEqual(transport.label, "Play")
        XCTAssertEqual(transport.frame, transportFrame)
    }
}
