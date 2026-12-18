#if DEBUG
import XCTest

@MainActor
final class GeneratedPlaylistUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func openSheet(extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestLibraryData", "-UITestCollectionData", "-UITestNoPlaylists",
            "-UITestGeneratedPlaylist", "-UITestNoCurrentTrack", "-UITestResetQueuePersistence",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ] + extra
        app.launch()
        addTeardownBlock { app.terminate() }
        let menu = app.buttons["QuickActionsMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        app.buttons["QuickActionNewPlaylist"].tap()
        XCTAssertTrue(app.navigationBars["New Playlist"].waitForExistence(timeout: 5))
        return app
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0 ..< 8 where !element.isHittable {
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(element.isHittable)
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func startDraft(in app: XCUIApplication) {
        let field = element("NewPlaylistDescribeField", in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        reveal(field, in: app)
        field.tap()
        field.typeText("Three favorites")
        let generate = app.buttons["NewPlaylistGenerateButton"]
        reveal(generate, in: app)
        generate.tap()
        XCTAssertTrue(app.buttons["NewPlaylistStopButton"].waitForExistence(timeout: 3))
    }

    private func saveAndOpen(_ title: String, in app: XCUIApplication) {
        let create = app.buttons["NewPlaylistCreateButton"]
        XCTAssertTrue(create.isEnabled)
        create.tap()
        XCTAssertTrue(app.navigationBars["New Playlist"].waitForNonExistence(timeout: 5))
        app.tabBars.buttons["Library"].tap()
        app.buttons["Playlists"].tap()
        let row = app.buttons["Open playlist \(title)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
    }

    func testProgressStopAndCancelLeaveTheLibraryEmpty() {
        let app = openSheet()
        startDraft(in: app)
        XCTAssertFalse(app.buttons["NewPlaylistCreateButton"].isEnabled)
        XCTAssertFalse(app.textFields["NewPlaylistNameField"].isEnabled)
        capture("Playlist - Creating on device", in: app)
        app.buttons["NewPlaylistStopButton"].tap()
        XCTAssertTrue(app.buttons["NewPlaylistGenerateButton"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["NewPlaylistCreateButton"].isEnabled)
        let sheet = app.navigationBars["New Playlist"]
        sheet.buttons["Cancel"].tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        app.tabBars.buttons["Library"].tap()
        app.buttons["Playlists"].tap()
        XCTAssertTrue(app.staticTexts["No Playlists"].waitForExistence(timeout: 5))
    }

    func testInterpretedRulesAndShortfallWaitForAcceptanceThenSaveInOrder() {
        let app = openSheet()
        startDraft(in: app)
        let shortage = element("NewPlaylistShortfall", in: app)
        XCTAssertTrue(shortage.waitForExistence(timeout: 12))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        XCTAssertTrue(shortage.label.contains("2 tracks short"))
        XCTAssertEqual(app.textFields["NewPlaylistNameField"].value as? String, "Three Favorites")
        XCTAssertTrue(app.descendants(matching: .any)["Favorites only"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["3 tracks"].exists)
        let suggestion = app.buttons["NewPlaylistShortfallSuggestion"]
        reveal(suggestion, in: app)
        capture("Playlist - Rules and shortfall", in: app)
        suggestion.tap()
        XCTAssertTrue(shortage.waitForNonExistence(timeout: 5))
        let removed = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Favorites only", "Removed")
        ).firstMatch
        XCTAssertTrue(removed.waitForExistence(timeout: 5))
        saveAndOpen("Three Favorites", in: app)
        let rows = ["Here Again", "Lost in Between", "Mirrors"].map { app.buttons["Play \($0) by Semantic Artist"] }
        for row in rows { XCTAssertTrue(row.waitForExistence(timeout: 5)) }
        XCTAssertLessThan(rows[0].frame.minY, rows[1].frame.minY)
        XCTAssertLessThan(rows[1].frame.minY, rows[2].frame.minY)
    }

    func testConflictingHandAdditionCanBeKeptAndSaved() {
        let app = openSheet()
        let addSongs = app.buttons["NewPlaylistAddSongsButton"]
        reveal(addSongs, in: app)
        addSongs.tap()
        let track = app.cells.containing(NSPredicate(format: "label CONTAINS %@", "Mirrors")).firstMatch
        XCTAssertTrue(track.waitForExistence(timeout: 5))
        track.tap()
        app.buttons["PlaylistTrackPickerAdd"].tap()
        XCTAssertTrue(app.navigationBars["Add Tracks"].waitForNonExistence(timeout: 5))
        startDraft(in: app)
        let keep = app.buttons["Keep My Songs"]
        XCTAssertTrue(keep.waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["Follow the New Rules"].exists)
        capture("Playlist - Manual conflict", in: app)
        keep.tap()
        let shortage = element("NewPlaylistShortfall", in: app)
        XCTAssertTrue(shortage.waitForExistence(timeout: 5))
        XCTAssertTrue(shortage.label.contains("1 track short"))
        saveAndOpen("Three Favorites", in: app)
        XCTAssertTrue(app.buttons["Play Mirrors by Semantic Artist"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Play Semantic Track by Semantic Artist"].exists)
    }

    func testGeneratedDraftAtAccessibilitySize() {
        let app = openSheet(extra: ["-UITestAccessibilityText", "-appearanceMode", "dark"])
        startDraft(in: app)
        XCTAssertTrue(app.buttons["NewPlaylistStopButton"].waitForNonExistence(timeout: 12))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        reveal(element("NewPlaylistShortfall", in: app), in: app)
        capture("Playlist - Large text rules", in: app)
        reveal(app.buttons["NewPlaylistShortfallSuggestion"], in: app)
        let undo = app.buttons["NewPlaylistUndoButton"]
        reveal(undo, in: app)
        let song = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Semantic Track", "Semantic Artist")
        ).firstMatch
        reveal(song, in: app)
        capture("Playlist - Large text songs", in: app)
        undo.tap()
        XCTAssertFalse(app.buttons["NewPlaylistCreateButton"].isEnabled)
    }
}
#endif
