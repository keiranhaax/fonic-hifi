import XCTest

/// The standalone New Playlist sheet from Library and Quick Actions, and the
/// manual one inside Add to Playlist. Every preview launch reports the
/// on-device model unavailable, so these cover manual creation, hand edits
/// and saving; generated drafts are covered by PlaylistDraftModelTests.
@MainActor
final class NewPlaylistUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestLibraryData", "-UITestNoPlaylists", "-UITestNoCurrentTrack",
            "-UITestResetQueuePersistence",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ] + extra
        app.launch()
        addTeardownBlock { app.terminate() }
        return app
    }

    private func openPlaylists(in app: XCUIApplication) {
        let library = app.tabBars.buttons["Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        library.tap()
        app.buttons["Playlists"].tap()
    }

    private func openSheetFromQuickActions(in app: XCUIApplication) {
        let menu = app.buttons["QuickActionsMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        app.buttons["QuickActionNewPlaylist"].tap()
        XCTAssertTrue(app.navigationBars["New Playlist"].waitForExistence(timeout: 5))
    }

    private func element(containing text: String, in app: XCUIApplication) -> XCUIElement {
        app.cells.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    func testLibraryEmptyStateCreatesAnEmptyPlaylistWhileTheModelIsUnavailable() {
        let app = launch()
        openPlaylists(in: app)
        let newPlaylist = app.buttons["LibraryEmptyStateNewPlaylistButton"]
        XCTAssertTrue(newPlaylist.waitForExistence(timeout: 5))
        newPlaylist.tap()

        XCTAssertTrue(app.navigationBars["New Playlist"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["NewPlaylistAvailabilityNote"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["NewPlaylistDescribeField"].exists, "Manual creation stays; no filter form")
        let create = app.buttons["NewPlaylistCreateButton"]
        XCTAssertFalse(create.isEnabled, "A name comes first")
        capture("New Playlist - Model Unavailable", in: app)

        let name = app.textFields["NewPlaylistNameField"]
        name.tap()
        name.typeText("Empty Mix")
        create.tap()

        XCTAssertTrue(app.buttons["Open playlist Empty Mix"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["New Playlist"].exists)
    }

    func testQuickActionsDraftKeepsHandEditsThroughUndoAndSavesTheirOrder() {
        let app = launch(["-UITestCollectionData"])
        openSheetFromQuickActions(in: app)

        app.buttons["NewPlaylistAddSongsButton"].tap()
        XCTAssertTrue(app.navigationBars["Add Tracks"].waitForExistence(timeout: 5))
        for title in ["Mirrors", "Here Again", "Morning Light"] {
            let row = element(containing: title, in: app)
            XCTAssertTrue(row.waitForExistence(timeout: 5), title)
            row.tap()
        }
        app.buttons["PlaylistTrackPickerAdd"].tap()
        XCTAssertTrue(app.navigationBars["New Playlist"].waitForExistence(timeout: 5))

        let middle = element(containing: "Here Again", in: app)
        XCTAssertTrue(middle.waitForExistence(timeout: 5))
        let handAdded = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Here Again", "Added by you")
        ).firstMatch
        XCTAssertTrue(handAdded.exists, "The row says the listener added it")
        middle.swipeLeft()
        app.buttons["Delete"].tap()
        XCTAssertTrue(middle.waitForNonExistence(timeout: 5))
        app.buttons["NewPlaylistUndoButton"].tap()
        XCTAssertTrue(element(containing: "Here Again", in: app).waitForExistence(timeout: 5), "Undo restores the row")
        capture("New Playlist - Hand-Picked Draft", in: app)

        let name = app.textFields["NewPlaylistNameField"]
        name.tap()
        name.typeText("Hand Picked")
        app.buttons["NewPlaylistCreateButton"].tap()
        XCTAssertTrue(app.navigationBars["New Playlist"].waitForNonExistence(timeout: 5))

        openPlaylists(in: app)
        let playlist = app.buttons["Open playlist Hand Picked"]
        XCTAssertTrue(playlist.waitForExistence(timeout: 5))
        playlist.tap()
        // The picker adds in library order, so this is the draft's order too.
        let rows = ["Here Again", "Mirrors", "Morning Light"].map { app.buttons["Play \($0) by Semantic Artist"] }
        for row in rows {
            XCTAssertTrue(row.waitForExistence(timeout: 5), row.label)
        }
        XCTAssertLessThan(rows[0].frame.minY, rows[1].frame.minY)
        XCTAssertLessThan(rows[1].frame.minY, rows[2].frame.minY)
    }

    func testCancelDiscardsTheDraftAndWritesNothing() {
        let app = launch()
        openSheetFromQuickActions(in: app)
        let name = app.textFields["NewPlaylistNameField"]
        name.tap()
        name.typeText("Not Saved")
        app.buttons["NewPlaylistAddSongsButton"].tap()
        let row = element(containing: "Semantic Track", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        app.buttons["PlaylistTrackPickerAdd"].tap()
        XCTAssertTrue(element(containing: "Semantic Track", in: app).waitForExistence(timeout: 5))

        app.navigationBars["New Playlist"].buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["New Playlist"].waitForNonExistence(timeout: 5))

        openPlaylists(in: app)
        XCTAssertTrue(app.staticTexts["No Playlists"].waitForExistence(timeout: 5))
    }

    func testNewPlaylistInsideAddToPlaylistStaysManualAndAddsTheTrackOnce() {
        let app = launch()
        app.tabBars.buttons["Library"].tap()
        let track = app.buttons["Play Semantic Track by Semantic Artist"]
        XCTAssertTrue(track.waitForExistence(timeout: 10))
        track.press(forDuration: 1.2)
        app.buttons["Add to Playlist…"].tap()
        let newPlaylist = app.buttons["AddToPlaylistNewPlaylist"]
        XCTAssertTrue(newPlaylist.waitForExistence(timeout: 5))
        newPlaylist.tap()

        XCTAssertTrue(app.navigationBars["New Playlist"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["NewPlaylistAddSongsButton"].exists, "The manual sheet offers no draft")
        XCTAssertFalse(app.staticTexts["NewPlaylistAvailabilityNote"].exists)
        let name = app.textFields["Playlist Name"]
        name.tap()
        name.typeText("From Track")
        app.buttons["Create"].tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()

        app.buttons["Playlists"].tap()
        let playlist = app.buttons["Open playlist From Track"]
        XCTAssertTrue(playlist.waitForExistence(timeout: 5))
        playlist.tap()
        let rows = app.buttons.matching(identifier: "Play Semantic Track by Semantic Artist")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Play Semantic Track by Semantic Artist")).count, 1)
    }
}
