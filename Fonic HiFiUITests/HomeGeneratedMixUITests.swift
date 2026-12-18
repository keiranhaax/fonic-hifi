import XCTest

/// The on-device mix in Made for You, driven by the DEBUG-only fixed provider
/// that `-UITestGeneratedMix` selects. It seeds five tracks and picks
/// "Mix Track 3", "Mix Track 1", "Mix Track 5", "Mix Track 2" and "Mix Track 4"
/// with the mood "Night Drive".
@MainActor
final class HomeGeneratedMixUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func launchApp(mode: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestResetQueuePersistence", "-UITestNoCurrentTrack",
            "-UITestGeneratedMix", mode,
        ]
        app.launch()
        addTeardownBlock { app.terminate() }
        return app
    }

    private func placeholder(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "HomeGeneratedMix", "Preparing a mix on device")
        ).firstMatch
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
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed)
    }

    func testPlaceholderLeadsTheRowAndTheMixReplacesItInPlace() {
        let app = launchApp(mode: "delayed")
        let placeholder = placeholder(in: app)
        XCTAssertTrue(placeholder.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["HomeGeneratedMix"].exists, "Nothing plays until the mix is ready")
        let myMix = app.buttons["Play My Mix"]
        XCTAssertTrue(myMix.exists)
        XCTAssertLessThan(placeholder.frame.minX, myMix.frame.minX, "The mix's slot leads Made for You")
        let placeholderFrame = placeholder.frame
        let localFrame = myMix.frame
        capture("Made for You - Placeholder", in: app)

        let mix = app.buttons["HomeGeneratedMix"]
        XCTAssertTrue(mix.waitForExistence(timeout: 20))
        XCTAssertEqual(mix.label, "Play Night Drive")
        XCTAssertTrue(
            (mix.value as? String)?.contains("Generated on device") == true,
            "VoiceOver reads the attribution with hints turned off"
        )
        // A button's frame reaches a few points past the tile on each side,
        // so the tiles are compared by their centers.
        XCTAssertEqual(mix.frame.midX, placeholderFrame.midX, accuracy: 0.5, "The mix replaces the placeholder in place")
        XCTAssertEqual(mix.frame.midY, placeholderFrame.midY, accuracy: 0.5)
        XCTAssertEqual(myMix.frame, localFrame, "Local tiles do not move")
        XCTAssertFalse(placeholder.exists)
        XCTAssertFalse(app.buttons["Play your recommendations"].exists, "No standalone For You card")
        capture("Made for You - Generated Mix", in: app)

        // An unchanged return to Home shows the cached mix at once.
        app.tabBars.buttons["Library"].tap()
        app.tabBars.buttons["Home"].tap()
        XCTAssertTrue(app.buttons["HomeGeneratedMix"].waitForExistence(timeout: 5))
        XCTAssertFalse(placeholder.exists)

        mix.tap()
        waitForMiniPlayer("Mix Track 3", in: app)
        app.buttons["Next Track"].tap()
        waitForMiniPlayer("Mix Track 1", in: app)
    }

    func testGeneratedTileInDarkAndAccessibilityText() {
        let variants: [(String, [String])] = [
            ("Dark", ["-appearanceMode", "dark"]),
            ("Accessibility Text", ["-UITestAccessibilityText"]),
        ]
        for (name, arguments) in variants {
            let app = XCUIApplication()
            app.launchArguments = [
                "-UITestPreviewData", "-UITestResetQueuePersistence", "-UITestNoCurrentTrack",
                "-UITestGeneratedMix", "delayed",
            ] + arguments
            app.launch()
            let placeholder = placeholder(in: app)
            XCTAssertTrue(placeholder.waitForExistence(timeout: 10))
            let placeholderFrame = placeholder.frame
            let myMix = app.buttons["Play My Mix"]
            let localFrame = myMix.frame
            capture("Made for You - Placeholder - " + name, in: app)
            let mix = app.buttons["HomeGeneratedMix"]
            XCTAssertTrue(mix.waitForExistence(timeout: 20))
            capture("Made for You - Mix Arrived - " + name, in: app)
            // Accessibility sizes drop the tiles' height floor and line limits,
            // so the swap must still leave the other tiles where they were. A
            // button reports a padded frame at these sizes, so the mix is
            // compared with the placeholder only along the row.
            XCTAssertEqual(mix.frame.midX, placeholderFrame.midX, accuracy: 0.5, name)
            XCTAssertEqual(myMix.frame, localFrame, name)
            if !mix.isHittable {
                app.swipeUp()
            }
            XCTAssertTrue(mix.isHittable)
            XCTAssertTrue((mix.value as? String)?.contains("Generated on device") == true)
            capture("Made for You - Generated Mix - " + name, in: app)
            app.terminate()
        }
    }

    /// P5: the standalone New Playlist sheet stops Home's generation while it
    /// is open; after it closes, Home generates again and the mix still takes
    /// the placeholder's place.
    func testNewPlaylistSheetPausesTheMixAndHomeResumesAfterIt() {
        let app = launchApp(mode: "delayed")
        let placeholder = placeholder(in: app)
        XCTAssertTrue(placeholder.waitForExistence(timeout: 10))
        let placeholderFrame = placeholder.frame
        let myMix = app.buttons["Play My Mix"]
        let localFrame = myMix.frame

        app.buttons["QuickActionsMenu"].tap()
        app.buttons["QuickActionNewPlaylist"].tap()
        let sheet = app.navigationBars["New Playlist"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        // Longer than the fixed provider's 6 s answer: a generation left
        // running would have finished under the sheet.
        let stays = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: sheet)
        XCTAssertEqual(XCTWaiter.wait(for: [stays], timeout: 8), .timedOut)
        sheet.buttons["Cancel"].tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))

        XCTAssertTrue(placeholder.waitForExistence(timeout: 2), "The placeholder waited for the resume")
        XCTAssertFalse(app.buttons["HomeGeneratedMix"].exists, "The paused generation did not finish")
        let mix = app.buttons["HomeGeneratedMix"]
        XCTAssertTrue(mix.waitForExistence(timeout: 20), "Home resumes when eligible")
        XCTAssertEqual(mix.frame.midX, placeholderFrame.midX, accuracy: 0.5)
        XCTAssertEqual(myMix.frame, localFrame)
    }

    func testFailedFirstGenerationClosesTheSlot() {
        let app = launchApp(mode: "failing")
        let placeholder = placeholder(in: app)
        XCTAssertTrue(placeholder.waitForExistence(timeout: 10))

        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: placeholder)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 20), .completed)
        XCTAssertFalse(app.buttons["HomeGeneratedMix"].exists, "A failed generation shows no tile")
        XCTAssertTrue(app.buttons["Play My Mix"].isHittable)
        capture("Made for You - Failed Generation", in: app)
    }
}
