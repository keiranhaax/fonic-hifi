import XCTest

/// Recovery mode, launched on the empty store a failed launch falls back to.
@MainActor
final class RecoveryModeUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func element(containing text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    func testRecoveryModeExplainsTheEmptyLibraryAndWhyImportIsOff() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestRecoveryMode", "-UITestNoCurrentTrack", "-UITestResetQueuePersistence",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ]
        app.launch()
        addTeardownBlock { app.terminate() }

        let banner = element(containing: "showing an empty", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        XCTAssertFalse(element(containing: "browse your existing library", in: app).exists)
        XCTAssertFalse(element(containing: "Limited Mode Active", in: app).exists)

        // The launch alert reports the recovery store; dismiss it to reach the tabs.
        let ok = app.alerts.buttons["OK"]
        if ok.waitForExistence(timeout: 3) { ok.tap() }

        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.staticTexts["LibraryImportUnavailableReason"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["LibraryEmptyStateImportButton"].isEnabled)

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Recovery mode - Library"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
