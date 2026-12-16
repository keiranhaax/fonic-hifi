import XCTest

@MainActor
final class LibraryNowPlayingSmokeTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func launchPreviewApp(arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments.append("-UITestPreviewData")
        app.launchArguments.append(contentsOf: arguments)
        app.launch()
        addTeardownBlock {
            app.terminate()
        }
        return app
    }

    private func tabButton(_ title: String, in app: XCUIApplication) -> XCUIElement {
        let exactMatch = app.tabBars.buttons[title]
        if exactMatch.exists {
            return exactMatch
        }
        return app.tabBars.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", title)).firstMatch
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<6 {
            let player = app.scrollViews["NowPlayingScrollableContent"]
            let viewport = player.exists ? player.frame : app.windows.firstMatch.frame
            if element.isHittable, viewport.contains(element.frame) { return }
            app.swipeUp()
        }
    }

    /// Playback started from browsing stays in place: the mini player takes the
    /// new track and the full-screen player stays closed.
    private func waitForMiniPlayer(_ title: String, in app: XCUIApplication) {
        let open = app.buttons["Open Now Playing"]
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS %@", title),
            object: open
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["DismissNowPlayingButton"].exists)
    }

    private func setSwitch(_ element: XCUIElement, enabled: Bool) {
        let expectedValue = enabled ? "1" : "0"
        guard element.value as? String != expectedValue else { return }

        XCTAssertTrue(element.isHittable)
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", expectedValue),
            object: element
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 3), .completed)
    }

    private func assertMinimumTouchTarget(
        _ element: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let measurementTolerance = 0.01
        XCTAssertGreaterThanOrEqual(
            element.frame.width,
            44 - measurementTolerance,
            file: file,
            line: line
        )
        XCTAssertGreaterThanOrEqual(
            element.frame.height,
            44 - measurementTolerance,
            file: file,
            line: line
        )
    }

    private func attachScreenshot(
        of _: XCUIApplication,
        named name: String
    ) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func waitForOrientation(
        _ orientation: UIDeviceOrientation,
        in app: XCUIApplication
    ) {
        let window = app.windows.firstMatch
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement else { return false }
                let frame = element.frame
                return orientation.isLandscape
                    ? frame.width > frame.height
                    : frame.height > frame.width
            },
            object: window
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed)
    }

    func testLibraryTabAndNowPlayingSheet() throws {
        let app = launchPreviewApp()

        let libraryTab = tabButton("Library", in: app)
        XCTAssertTrue(libraryTab.waitForExistence(timeout: 10), "Library tab not found")
        libraryTab.tap()

        let libraryNavigationBar = app.navigationBars["Library"]
        XCTAssertTrue(libraryNavigationBar.waitForExistence(timeout: 5), "Library screen did not appear")

        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 5), "Mini player not visible")
        XCTAssertTrue(
            app.staticTexts["Impulse Response"].waitForExistence(timeout: 3),
            "Preview track was not exposed in the mini player"
        )
        miniPlayer.tap()

        let nowPlayingHeader = app.staticTexts["Now Playing"]
        XCTAssertTrue(nowPlayingHeader.waitForExistence(timeout: 5), "Now Playing view did not present")

        let dismissNowPlaying = app.buttons["DismissNowPlayingButton"]
        XCTAssertTrue(dismissNowPlaying.waitForExistence(timeout: 3))
        XCTAssertTrue(dismissNowPlaying.isHittable)
        assertMinimumTouchTarget(dismissNowPlaying)
        attachScreenshot(of: app, named: "Now Playing - Missing Artwork")
        dismissNowPlaying.tap()
        XCTAssertFalse(nowPlayingHeader.waitForExistence(timeout: 1))
    }

    func testHeaderPullCancelsThenReturnsToMiniPlayer() {
        let app = launchPreviewApp(arguments: ["-UITestArtwork"])
        let open = app.buttons["Open Now Playing"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        let title = app.staticTexts["Now Playing"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))

        let start = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 36)),
                    withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(app.buttons["NowPlayingPlayPauseButton"].isHittable)
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 240)),
                    withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        XCTAssertTrue(app.buttons["DismissNowPlayingButton"].waitForExistence(timeout: 5))
    }

    func testNowPlayingSleeveInitialViewport() throws {
        let app = launchPreviewApp(arguments: ["-UITestArtwork"])
        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
        miniPlayer.tap()

        let artwork = app.buttons["NowPlayingArtwork"]
        XCTAssertTrue(artwork.waitForExistence(timeout: 5))
        attachScreenshot(of: app, named: "Now Playing - Album Sleeve - Initial")
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "Now Playing - Album Sleeve - Accessibility Layout"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        XCTAssertTrue(artwork.isHittable)
        XCTAssertGreaterThanOrEqual(artwork.frame.minX, app.windows.firstMatch.frame.minX)
        XCTAssertLessThanOrEqual(artwork.frame.maxX, app.windows.firstMatch.frame.maxX)
        XCTAssertGreaterThan(artwork.frame.width, app.windows.firstMatch.frame.width * 0.85)
        XCTAssertEqual(artwork.frame.width, app.windows.firstMatch.frame.width, accuracy: 1)
        XCTAssertGreaterThan(artwork.frame.height, app.windows.firstMatch.frame.height * 0.35)

        let title = app.staticTexts["NowPlayingTrackTitle"]
        XCTAssertTrue(title.exists)
        XCTAssertGreaterThanOrEqual(title.frame.minY, artwork.frame.maxY)
        let playPause = app.buttons["NowPlayingPlayPauseButton"]
        XCTAssertTrue(playPause.isHittable, "Primary playback control must not start below the fold")
        assertMinimumTouchTarget(playPause)
        assertMinimumTouchTarget(app.buttons["Show queue"])
        let volume = app.otherElements["PlaybackVolumeControl"]
        reveal(volume, in: app)
        XCTAssertTrue(volume.sliders.firstMatch.isHittable)
        let signalPath = app.buttons["Playback signal path"]
        reveal(signalPath, in: app)
        XCTAssertTrue(signalPath.isHittable)
        XCTAssertGreaterThanOrEqual(signalPath.frame.minY, title.frame.maxY)
        XCTAssertLessThan(signalPath.frame.maxY, playPause.frame.minY)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(signalPath.frame))
        assertMinimumTouchTarget(signalPath)
        attachScreenshot(of: app, named: "Now Playing - Album Sleeve - Controls")
        artwork.tap()
        XCTAssertTrue(app.navigationBars["Track Details"].waitForExistence(timeout: 3))
    }

    func testNowPlayingSleeveAccessibleVariants() throws {
        let variants: [(String, [String])] = [
            ("Light Library", ["-appearanceMode", "light"]),
            ("Animations Disabled", ["-showNowPlayingAnimation", "NO"]),
            ("Large Long Metadata", ["-UITestAccessibilityText", "-UITestLongNowPlayingMetadata"]),
        ]
        for (name, arguments) in variants {
            let app = launchPreviewApp(arguments: ["-UITestArtwork"] + arguments)
            let miniPlayer = app.otherElements["MiniPlayer"]
            XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
            miniPlayer.tap()
            XCTAssertTrue(app.staticTexts["Now Playing"].waitForExistence(timeout: 5))
            let dismiss = app.buttons["DismissNowPlayingButton"]
            XCTAssertTrue(dismiss.isHittable)
            assertMinimumTouchTarget(dismiss)
            attachScreenshot(of: app, named: "Now Playing - \(name) - Initial")

            let playPause = app.buttons["NowPlayingPlayPauseButton"]
            reveal(playPause, in: app)
            XCTAssertTrue(playPause.isHittable)
            assertMinimumTouchTarget(playPause)
            let volume = app.otherElements["PlaybackVolumeControl"]
            reveal(volume, in: app)
            XCTAssertTrue(volume.sliders.firstMatch.isHittable)
            attachScreenshot(of: app, named: "Now Playing - \(name) - Controls")
            dismiss.tap()
            XCTAssertTrue(miniPlayer.waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    func testLibraryExposesQuickActionsMenuInEmptyAndPopulatedStates() throws {
        let emptyApp = launchPreviewApp(arguments: ["-UITestNoCurrentTrack"])
        let emptyLibraryTab = tabButton("Library", in: emptyApp)
        XCTAssertTrue(emptyLibraryTab.waitForExistence(timeout: 10))
        emptyLibraryTab.tap()

        let emptyImport = emptyApp.buttons["LibraryEmptyStateImportButton"]
        XCTAssertTrue(emptyImport.waitForExistence(timeout: 5))
        XCTAssertTrue(emptyImport.isHittable)
        assertMinimumTouchTarget(emptyImport)
        XCTAssertTrue(
            emptyApp.buttons["LibraryMoreMenu"].waitForExistence(timeout: 5),
            "More menu missing on empty library"
        )

        emptyApp.terminate()

        let populatedApp = launchPreviewApp(arguments: ["-UITestLibraryData"])
        let populatedLibraryTab = tabButton("Library", in: populatedApp)
        XCTAssertTrue(populatedLibraryTab.waitForExistence(timeout: 10))
        populatedLibraryTab.tap()

        let menu = populatedApp.buttons["LibraryMoreMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        XCTAssertTrue(menu.isHittable)

        menu.tap()
        for identifier in [
            "QuickActionImportMusic",
            "QuickActionNewPlaylist",
            "QuickActionShuffleAll",
            "QuickActionSurpriseMe",
        ] {
            XCTAssertTrue(
                populatedApp.buttons[identifier].waitForExistence(timeout: 5),
                "\(identifier) row is not reachable"
            )
        }
        populatedLibraryTab.tap()
    }

    func testSignalPathNavigationShowsHonestUnverifiedState() throws {
        let app = launchPreviewApp(arguments: [
            "-UITestNoCurrentTrack",
            "-UITestResetQueuePersistence",
        ])

        let settingsTab = tabButton("Settings", in: app)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Settings tab not found")
        settingsTab.tap()

        let signalPath = app.staticTexts["Signal Path"]
        XCTAssertTrue(signalPath.waitForExistence(timeout: 5), "Signal Path setting not found")
        signalPath.tap()

        XCTAssertTrue(
            app.navigationBars["Signal Path"].waitForExistence(timeout: 5),
            "Signal Path view did not appear"
        )
        XCTAssertTrue(app.staticTexts["Signal Path Unverified"].exists)
        XCTAssertTrue(
            app.staticTexts[
                "Play a track to collect source, engine, processing, and output evidence."
            ].exists
        )
        attachScreenshot(of: app, named: "Signal Path - Unverified")
    }

    func testPlaybackHealthNavigationShowsEmptySessionState() throws {
        let app = launchPreviewApp(arguments: [
            "-UITestNoCurrentTrack",
            "-UITestResetQueuePersistence",
        ])

        let settingsTab = tabButton("Settings", in: app)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Settings tab not found")
        settingsTab.tap()

        let playbackHealth = app.staticTexts["Playback Health"]
        XCTAssertTrue(playbackHealth.waitForExistence(timeout: 5), "Playback Health setting not found")
        playbackHealth.tap()

        XCTAssertTrue(
            app.navigationBars["Playback Health"].waitForExistence(timeout: 5),
            "Playback Health view did not appear"
        )
        XCTAssertTrue(app.staticTexts["No Playback Events"].exists)
        XCTAssertTrue(
            app.staticTexts[
                "Recovery and reliability events will appear here when they occur."
            ].exists
        )
        attachScreenshot(of: app, named: "Playback Health - Empty")
    }

    func testNowPlayingSignalPathBadgeIsAccessibleAndOpensInspector() throws {
        let app = launchPreviewApp()

        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10), "Mini player not visible")
        miniPlayer.tap()

        let badge = app.buttons["Playback signal path"]
        XCTAssertTrue(badge.waitForExistence(timeout: 5), "Signal-path badge not exposed")
        reveal(badge, in: app)
        XCTAssertTrue(badge.isHittable)
        assertMinimumTouchTarget(badge)
        XCTAssertTrue(
            (badge.value as? String)?.contains("Physical output is not measured") == true ||
                (badge.value as? String)?.contains("has not been verified") == true
        )
        badge.tap()

        XCTAssertTrue(
            app.navigationBars["Signal Path"].waitForExistence(timeout: 5),
            "Signal Path inspector did not open"
        )
        attachScreenshot(of: app, named: "Signal Path - Now Playing Entry")
    }

    func testNowPlayingAX5SmallPhoneInitialViewports() throws {
        addTeardownBlock {
            XCUIDevice.shared.orientation = .portrait
        }

        let orientations: [(name: String, value: UIDeviceOrientation)] = [
            ("portrait", .portrait),
            ("landscape", .landscapeLeft),
        ]

        for orientation in orientations {
            XCUIDevice.shared.orientation = orientation.value
            let app = launchPreviewApp(arguments: [
                "-UITestArtwork", "-UITestAccessibilityText", "-UITestLongNowPlayingMetadata",
            ])
            waitForOrientation(orientation.value, in: app)

            let miniPlayer = app.otherElements["MiniPlayer"]
            XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
            miniPlayer.tap()

            let nowPlayingHeader = app.staticTexts["Now Playing"]
            XCTAssertTrue(nowPlayingHeader.waitForExistence(timeout: 5))

            let dismiss = app.buttons["DismissNowPlayingButton"]
            XCTAssertTrue(dismiss.isHittable)
            assertMinimumTouchTarget(dismiss)

            XCTAssertTrue(app.buttons["ShuffleButton"].exists)
            XCTAssertTrue(app.buttons["Previous track"].exists)
            XCTAssertTrue(app.buttons["Next track"].exists)
            XCTAssertTrue(app.buttons["RepeatButton"].exists)
            let volumeControl = app.otherElements["PlaybackVolumeControl"]
            XCTAssertTrue(volumeControl.exists)
            XCTAssertTrue(volumeControl.sliders.firstMatch.exists)

            attachScreenshot(
                of: app,
                named: "Now Playing - AX5 - \(orientation.name) - initial viewport"
            )
            app.terminate()
        }
    }

    func testDoubleLengthAndRightToLeftInitialViewports() throws {
        let configurations: [(name: String, arguments: [String])] = [
            (
                "double-length",
                ["-UITestLibraryData", "-NSDoubleLocalizedStrings", "YES"]
            ),
            (
                "right-to-left",
                [
                    "-UITestLibraryData",
                    "-AppleTextDirection",
                    "YES",
                    "-NSForceRightToLeftWritingDirection",
                    "YES",
                    "-NSForceRightToLeftLocalizedStrings",
                    "YES",
                ]
            ),
        ]

        for configuration in configurations {
            let app = launchPreviewApp(arguments: configuration.arguments)
            let tabBar = app.tabBars.firstMatch
            XCTAssertTrue(tabBar.waitForExistence(timeout: 10))

            if configuration.name == "double-length" {
                for title in ["Home", "Library", "Settings", "Search"] {
                    let button = tabButton(title, in: app)
                    XCTAssertTrue(button.exists, "\(title) tab lost its semantic label")
                    XCTAssertTrue(
                        button.label.localizedCaseInsensitiveContains(title),
                        "\(title) tab exposed an icon name instead of localized text"
                    )
                }

                let quickActionsMenu = app.buttons["QuickActionsMenu"]
                XCTAssertTrue(quickActionsMenu.waitForExistence(timeout: 5))
                quickActionsMenu.tap()

                for title in ["Shuffle All", "Surprise Me"] {
                    let button = app.buttons
                        .matching(NSPredicate(format: "label CONTAINS[c] %@", title))
                        .firstMatch
                    XCTAssertTrue(button.waitForExistence(timeout: 5))
                    XCTAssertTrue(button.isHittable)
                }

                tabButton("Home", in: app).tap()
            }

            attachScreenshot(
                of: app,
                named: "Localization - \(configuration.name) - Home"
            )

            tabBar.buttons.element(boundBy: 1).tap()
            XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 5))
            attachScreenshot(
                of: app,
                named: "Localization - \(configuration.name) - Library"
            )

            tabBar.buttons.element(boundBy: 2).tap()
            XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 5))
            attachScreenshot(
                of: app,
                named: "Localization - \(configuration.name) - Settings"
            )

            let miniPlayer = app.otherElements["MiniPlayer"]
            XCTAssertTrue(miniPlayer.waitForExistence(timeout: 5))
            miniPlayer.tap()
            let dismiss = app.buttons["DismissNowPlayingButton"]
            XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
            XCTAssertTrue(dismiss.isHittable)
            XCTAssertFalse(dismiss.label.isEmpty)
            attachScreenshot(
                of: app,
                named: "Localization - \(configuration.name) - Now Playing"
            )

            app.terminate()
        }
    }

    func testMiniPlayerIsHiddenWithoutCurrentTrack() throws {
        let app = launchPreviewApp(arguments: [
            "-UITestNoCurrentTrack",
            "-UITestResetQueuePersistence",
        ])

        XCTAssertTrue(tabButton("Home", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(
            app.otherElements["MiniPlayer"].waitForExistence(timeout: 1),
            "Mini player rendered without an authoritative current track"
        )
    }

    func testRootPlaybackErrorHasSemanticDismissal() throws {
        let app = launchPreviewApp(arguments: ["-UITestPlaybackError"])

        let banner = app.otherElements["RootPlaybackErrorBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10), "Root playback error did not appear")
        XCTAssertTrue(
            app.staticTexts["Playback failed: UI testing."].exists,
            "Playback error text was not exposed"
        )

        let dismissButton = app.buttons["Dismiss playback error"]
        XCTAssertTrue(dismissButton.isHittable, "Playback error dismissal was not semantic")
        XCTAssertGreaterThanOrEqual(dismissButton.frame.width, 44)
        XCTAssertGreaterThanOrEqual(dismissButton.frame.height, 44)
        dismissButton.tap()

        XCTAssertFalse(banner.waitForExistence(timeout: 1), "Dismissed root playback error remained visible")
    }

    func testNowPlayingPlaybackErrorHasSemanticDismissal() throws {
        let app = launchPreviewApp(arguments: ["-UITestPlaybackError"])

        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10), "Mini player not visible")
        miniPlayer.tap()

        let banner = app.otherElements["NowPlayingPlaybackErrorBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 5), "Now Playing playback error did not appear")
        let dismissButton = banner.buttons["Dismiss playback error"]
        XCTAssertTrue(dismissButton.isHittable, "Now Playing error dismissal was not semantic")
        dismissButton.tap()

        XCTAssertFalse(banner.waitForExistence(timeout: 1), "Dismissed Now Playing error remained visible")
    }

    func testQueueJumpFailureSurfacesPlaybackError() throws {
        let app = launchPreviewApp(arguments: ["-UITestResetQueuePersistence"])
        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
        miniPlayer.tap()

        let showQueue = app.buttons["Show queue"]
        XCTAssertTrue(showQueue.waitForExistence(timeout: 5))
        showQueue.tap()

        let queueNavigation = app.navigationBars["Queue"]
        XCTAssertTrue(queueNavigation.waitForExistence(timeout: 5))
        let track = app.buttons["Impulse Response"]
        XCTAssertTrue(track.waitForExistence(timeout: 5))
        track.tap()

        // The failure shows while the queue sheet is still open.
        XCTAssertTrue(
            app.otherElements["QueuePlaybackErrorBanner"].waitForExistence(timeout: 5),
            "A failed queue-row tap must show its error inside the queue sheet"
        )

        let done = queueNavigation.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()

        XCTAssertTrue(
            app.otherElements["NowPlayingPlaybackErrorBanner"].waitForExistence(timeout: 5),
            "Queue playback failures must reach the Now Playing error surface"
        )
    }

    func testTabNavigationAndSettingsLinks() throws {
        let app = launchPreviewApp()

        let libraryTab = tabButton("Library", in: app)
        XCTAssertTrue(libraryTab.waitForExistence(timeout: 10), "Library tab not found")

        let homeTab = tabButton("Home", in: app)
        XCTAssertTrue(homeTab.waitForExistence(timeout: 5), "Home tab not found")
        homeTab.tap()
        XCTAssertTrue(app.navigationBars["Home"].waitForExistence(timeout: 5), "Home screen did not appear")

        let settingsTab = tabButton("Settings", in: app)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 5), "Settings tab not found")
        settingsTab.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "Settings screen did not appear")

        let audioEngineRow = app.staticTexts["Audio Settings"]
        if audioEngineRow.waitForExistence(timeout: 5) {
            audioEngineRow.tap()
            let backButton = app.navigationBars.buttons["Settings"].firstMatch
            XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Settings back button not found")
            backButton.tap()
            XCTAssertTrue(
                app.navigationBars["Settings"].waitForExistence(timeout: 5),
                "Failed to return to Settings"
            )
        }

        let searchTab = tabButton("Search", in: app)
        XCTAssertTrue(searchTab.waitForExistence(timeout: 5), "Search tab not found")
        searchTab.tap()
        XCTAssertTrue(app.navigationBars["Search"].waitForExistence(timeout: 5), "Search screen did not appear")

        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), "Search field not available")
        searchField.tap()
        searchField.typeText("test\n")
    }

    /// P-SRH-01: successful debounced prefixes alone must not populate recent searches.
    func testOnlySubmittedQueriesBecomeRecentSearchesWhileTyping() throws {
        let app = launchPreviewApp(arguments: ["-UITestLibraryData"])
        let tab = tabButton("Search", in: app)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let clear = field.buttons["Clear text"].firstMatch
        let recents = app.buttons["ClearRecentSearches"]
        let row = app.buttons["Play Semantic Track by Semantic Artist"]
        for prefix in ["Sem", "Seman", "Semantic"] {
            field.tap()
            field.typeText(prefix)
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertTrue(clear.waitForExistence(timeout: 3))
            clear.tap()
            XCTAssertTrue(app.staticTexts["Search your library"].waitForExistence(timeout: 5))
            XCTAssertFalse(recents.exists)
        }
        field.tap()
        field.typeText("Semantic")
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        field.typeText("\n")
        XCTAssertTrue(clear.waitForExistence(timeout: 3))
        clear.tap()
        XCTAssertTrue(recents.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Semantic"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Sem"].exists)
        XCTAssertFalse(app.buttons["Seman"].exists)
        recents.tap()
    }

    func testSearchRecordsRecentSearchesAndClears() throws {
        let app = launchPreviewApp(arguments: ["-UITestLibraryData"])

        let searchTab = app.buttons["Search"]
        XCTAssertTrue(searchTab.waitForExistence(timeout: 10), "Search tab not found")
        searchTab.tap()

        XCTAssertFalse(app.buttons["SearchModeMenu"].exists, "Removed search mode menu is still exposed")

        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), "Search field not available")
        searchField.tap()
        searchField.typeText("a\n")

        // Return to the recents list by clearing the query.
        let clearText = searchField.buttons["Clear text"].firstMatch
        if clearText.waitForExistence(timeout: 3) {
            clearText.tap()
        } else {
            searchField.tap()
            searchField.typeText(XCUIKeyboardKey.delete.rawValue)
        }

        let clearRecents = app.buttons["ClearRecentSearches"]
        XCTAssertTrue(
            clearRecents.waitForExistence(timeout: 5),
            "Recent searches did not record the successful query"
        )
        clearRecents.tap()
        XCTAssertTrue(
            app.staticTexts["Search your library"].waitForExistence(timeout: 5),
            "Clearing recents did not return to the empty search state"
        )
    }

    /// Opens the equalizer and returns the 32 Hz band slider.
    private func openEqualizerBand(in app: XCUIApplication) -> XCUIElement {
        app.buttons["Settings"].tap()
        let equalizerLink = app.staticTexts["Equalizer"]
        XCTAssertTrue(equalizerLink.waitForExistence(timeout: 5), "Equalizer setting not found")
        equalizerLink.tap()

        let band = app.descendants(matching: .any)["32 Hz"]
        XCTAssertTrue(band.waitForExistence(timeout: 5), "32 Hz band is not an adjustable control")
        return band
    }

    /// Leaves the persisted equalizer flat and off for the tests that follow.
    /// Reset to Flat keeps the switch as it is, so the switch goes off first.
    private func restoreFlatDisabledEqualizer(_ enableSwitch: XCUIElement, in app: XCUIApplication) {
        for _ in 0 ..< 3 where enableSwitch.exists && !enableSwitch.isHittable {
            app.swipeDown()
        }
        if enableSwitch.exists, enableSwitch.isHittable {
            setSwitch(enableSwitch, enabled: false)
        }
        let reset = app.buttons["Reset to Flat"]
        if reset.exists { reset.tap() }
    }

    /// The band's gain in decibels, read from its VoiceOver value.
    private func equalizerGain(of band: XCUIElement) -> Double? {
        guard let value = band.value as? String,
              let number = value.split(separator: " ").first else { return nil }
        return Double(number.replacingOccurrences(of: "\u{2212}", with: "-"))
    }

    /// The thumb's center as a fraction of the slider's height. It travels
    /// between one thumb radius (10 pt) from each end of the track.
    private func equalizerThumbFraction(forGain gain: Double, sliderHeight: CGFloat) -> CGFloat {
        let travel = sliderHeight - 20
        return (10 + travel * CGFloat(1 - (gain + 12) / 24)) / sliderHeight
    }

    func testEqualizerBandHasAccessibleAdjustmentTarget() throws {
        let app = launchPreviewApp()
        let band = openEqualizerBand(in: app)

        assertMinimumTouchTarget(band)
        XCTAssertTrue((band.value as? String)?.contains("decibels") == true)
    }

    func testEqualizerBandAdjustsFromTheThumbAndLeavesOtherSwipesToScrolling() throws {
        let app = launchPreviewApp()
        let band = openEqualizerBand(in: app)
        // The equalizer persists between launches, so start from whatever
        // gain the band has. Afterwards, switching it off and Reset to Flat
        // (which keeps the switch as it is) restore the default, flat and off,
        // for the tests that follow.
        let enableSwitch = app.switches["Enable Equalizer"]
        addTeardownBlock {
            self.restoreFlatDisabledEqualizer(enableSwitch, in: app)
        }
        XCTAssertTrue(enableSwitch.waitForExistence(timeout: 5), "Equalizer enable switch not found")
        setSwitch(enableSwitch, enabled: true)

        // Scroll from the section header, which belongs to no slider, until
        // the band is clear of the tab bar.
        let header = app.staticTexts["Frequency Response"]
        XCTAssertTrue(header.waitForExistence(timeout: 5), "Frequency Response header not found")
        let headerCenter = header.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        headerCenter.press(forDuration: 0.05, thenDragTo: headerCenter.withOffset(CGVector(dx: 0, dy: -250)))
        XCTAssertLessThan(
            band.frame.maxY,
            app.windows.firstMatch.frame.height * 0.75,
            "The band is not clear of the tab bar"
        )

        let startGain = try XCTUnwrap(equalizerGain(of: band), "Band value is not a gain in decibels")

        // Dragging the thumb moves the gain toward the middle of the range.
        let direction: CGFloat = startGain > 0 ? 1 : -1
        let thumb = band.coordinate(withNormalizedOffset: CGVector(
            dx: 0.5,
            dy: equalizerThumbFraction(forGain: startGain, sliderHeight: band.frame.height)
        ))
        thumb.press(forDuration: 0.05, thenDragTo: thumb.withOffset(CGVector(dx: 0, dy: 30 * direction)))
        let movedGain = try XCTUnwrap(equalizerGain(of: band))
        XCTAssertNotEqual(movedGain, startGain, "Dragging the thumb did not change the gain")
        XCTAssertEqual(movedGain > startGain, direction < 0, "Dragging the thumb moved the gain the wrong way")

        // A downward swipe that starts on the track away from the thumb
        // scrolls the list back toward the top and leaves the gain alone.
        let thumbFraction = equalizerThumbFraction(forGain: movedGain, sliderHeight: band.frame.height)
        let startMinY = band.frame.minY
        band.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: thumbFraction > 0.5 ? 0.1 : 0.9))
            .press(
                forDuration: 0.05,
                thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
            )
        XCTAssertEqual(equalizerGain(of: band), movedGain, "A swipe off the thumb changed the gain")
        XCTAssertGreaterThan(band.frame.minY, startMinY + 20, "A swipe on the bands did not scroll the list")
    }

    func testReopeningTheEqualizerKeepsADisabledPresetOff() throws {
        let app = launchPreviewApp()
        _ = openEqualizerBand(in: app)
        let enableSwitch = app.switches["Enable Equalizer"]
        XCTAssertTrue(enableSwitch.waitForExistence(timeout: 5), "Equalizer enable switch not found")
        addTeardownBlock {
            self.restoreFlatDisabledEqualizer(enableSwitch, in: app)
        }
        setSwitch(enableSwitch, enabled: true)

        let preset = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Preset")).firstMatch
        XCTAssertTrue(preset.waitForExistence(timeout: 5), "Preset picker not found")
        preset.tap()
        let rock = app.buttons["Rock"]
        XCTAssertTrue(rock.waitForExistence(timeout: 3), "Rock preset not offered")
        rock.tap()
        setSwitch(enableSwitch, enabled: false)
        XCTAssertEqual(enableSwitch.value as? String, "0")

        // Leave and reopen: showing the saved Rock preset must not switch the DSP back on.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let equalizerLink = app.staticTexts["Equalizer"]
        XCTAssertTrue(equalizerLink.waitForExistence(timeout: 5))
        equalizerLink.tap()
        XCTAssertTrue(enableSwitch.waitForExistence(timeout: 5))
        XCTAssertEqual(enableSwitch.value as? String, "0", "Opening the Equalizer turned a disabled preset back on")
        XCTAssertFalse(app.staticTexts["DSP Active"].exists)
    }

    func testAudioSettingsExposeOnlyAppliedPlaybackControls() throws {
        let app = launchPreviewApp()

        app.buttons["Settings"].tap()
        XCTAssertFalse(app.switches["Bit-Perfect Mode"].exists)
        let audioSettingsLink = app.staticTexts["Audio Settings"]
        XCTAssertTrue(audioSettingsLink.waitForExistence(timeout: 5))
        audioSettingsLink.tap()
        let engineExplanation = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "software eligibility do not verify physical output quality")
        ).firstMatch
        XCTAssertTrue(engineExplanation.waitForExistence(timeout: 5))
        attachScreenshot(of: app, named: "audio-settings-engine-eligibility")
        app.swipeUp()

        XCTAssertFalse(app.switches["Enable Bit-Perfect Playback"].exists)
        XCTAssertFalse(app.sliders["BufferSizeSlider"].exists)
        XCTAssertFalse(app.buttons["Sample Rate"].exists)

        // The slider starts on the first screen, so after one swipe it is on
        // screen or above it.
        let crossfade = app.sliders["CrossfadeDurationSlider"]
        revealSetting(crossfade, in: app, searchingUp: false)
        XCTAssertTrue(crossfade.waitForExistence(timeout: 5), "Crossfade slider is not labeled")
        XCTAssertEqual(crossfade.label, "Crossfade Duration")
        let crossfadeValue = crossfade.value as? String
        XCTAssertTrue(crossfadeValue == "Off" || crossfadeValue?.contains("seconds") == true)
        let transitionExplanation = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "AudioKit uses a preloaded stop/start fallback")
        ).firstMatch
        revealSetting(transitionExplanation, in: app)
        XCTAssertTrue(transitionExplanation.exists)
        attachScreenshot(of: app, named: "audio-settings-transition-contract")
    }

    private func openAudioSettings(in app: XCUIApplication) {
        let settingsTab = tabButton("Settings", in: app)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Settings tab not found")
        settingsTab.tap()
        let audioSettingsLink = app.staticTexts["Audio Settings"]
        XCTAssertTrue(audioSettingsLink.waitForExistence(timeout: 5), "Audio settings link not found")
        audioSettingsLink.tap()
        XCTAssertTrue(app.navigationBars["Audio Settings"].waitForExistence(timeout: 5))
    }

    /// Scrolls a settings list until `element` sits between the navigation bar
    /// and the bottom bars, which would otherwise take the tap.
    ///
    /// A swipe flings the list about as far as that gap is tall, so a row just
    /// above the gap was thrown below it and back again, swipe after swipe.
    /// Each step here measures how far the row is from the middle of the gap
    /// and drags the list that far, so the row lands inside it. Rows the list
    /// has not created yet are looked for further down first, or further up
    /// first when `searchingUp` is false, and the other way once the list stops
    /// moving at an end. At the largest accessibility size the Volume footer
    /// alone runs several screens, more on a smaller phone.
    private func revealSetting(
        _ element: XCUIElement,
        in app: XCUIApplication,
        searchingUp: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let maximumDrags = 30
        var searchingUp = searchingUp
        for _ in 0..<maximumDrags {
            let top = app.navigationBars.firstMatch.frame.maxY
            let bottom = app.bottomBarsMinY
            if element.exists {
                let frame = element.frame
                if frame.minY >= top, frame.maxY <= bottom { return }
                dragList(in: app, by: frame.midY - (top + bottom) / 2, between: top, and: bottom)
            } else {
                let textsBefore = textFrames(in: app, between: top, and: bottom)
                dragList(in: app, by: searchingUp ? bottom - top : top - bottom, between: top, and: bottom)
                if let textsBefore, textsBefore == textFrames(in: app, between: top, and: bottom) {
                    searchingUp.toggle()
                }
            }
        }
        XCTFail(
            "\(element) is not between the navigation bar and the bottom bars after \(maximumDrags) drags",
            file: file,
            line: line
        )
    }

    /// Drags the list up by `distance` points, or down when it is negative, at
    /// most the height of the gap between `top` and `bottom` and within it.
    /// The finger runs down the margin beside the inset rows, clear of every
    /// control, and holds still before it lifts, so the list stops where the
    /// finger does instead of coasting on.
    private func dragList(in app: XCUIApplication, by distance: CGFloat, between top: CGFloat, and bottom: CGFloat) {
        let inset: CGFloat = 20
        let travel = min(abs(distance), bottom - top - 2 * inset)
        let halfTravel = distance < 0 ? -travel / 2 : travel / 2
        let middle = (top + bottom) / 2
        let margin = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 10, dy: middle))
        margin.withOffset(CGVector(dx: 0, dy: halfTravel)).press(
            forDuration: 0.05,
            thenDragTo: margin.withOffset(CGVector(dx: 0, dy: -halfTravel)),
            withVelocity: .default,
            thenHoldForDuration: 0.3
        )
    }

    /// The frames of the texts that reach between `top` and `bottom`, even
    /// a footer taller than the gap. They change whenever the list moves and
    /// stay put once it rests at an end. `nil` when the app cannot be read.
    private func textFrames(in app: XCUIApplication, between top: CGFloat, and bottom: CGFloat) -> [CGRect]? {
        guard let root = try? app.snapshot() else { return nil }
        var frames: [CGRect] = []
        var pending = [root]
        while let node = pending.popLast() {
            if node.elementType == .staticText, node.frame.maxY > top, node.frame.minY < bottom {
                frames.append(node.frame)
            }
            pending.append(contentsOf: node.children)
        }
        return frames
    }

    /// The menu picker announces its label and the current choice, such as
    /// "Replay Gain, Off".
    private func replayGainMode(shownBy picker: XCUIElement) -> String? {
        let prefix = "Replay Gain, "
        guard picker.label.hasPrefix(prefix) else { return nil }
        return String(picker.label.dropFirst(prefix.count))
    }

    private func selectReplayGainMode(_ mode: String, in app: XCUIApplication) {
        let picker = app.buttons["ReplayGainModePicker"]
        revealSetting(picker, in: app)
        XCTAssertTrue(picker.isHittable, "Replay Gain picker is not reachable")
        picker.tap()
        let option = app.buttons.matching(NSPredicate(format: "label == %@", mode)).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 3), "Replay Gain option \(mode) not found")
        option.tap()
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Replay Gain, \(mode)"),
            object: picker
        )
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 3), .completed, "Replay Gain did not change to \(mode)")
    }

    func testAudioSettingsShowRaiseQuietTracksOnlyWithReplayGain() throws {
        let app = launchPreviewApp()
        openAudioSettings(in: app)

        let picker = app.buttons["ReplayGainModePicker"]
        revealSetting(picker, in: app)
        let startingMode = try XCTUnwrap(replayGainMode(shownBy: picker), "Replay Gain picker does not show its mode")
        // Audio settings persist between launches; leave the mode as found.
        addTeardownBlock {
            self.selectReplayGainMode(startingMode, in: app)
        }

        let raiseQuietTracks = app.switches["RaiseQuietTracksToggle"]
        let headroom = app.switches["HeadroomToggle"]
        for (mode, showsRaiseQuietTracks) in [("Off", false), ("Track", true), ("Album", true), ("Off", false)] {
            selectReplayGainMode(mode, in: app)
            if showsRaiseQuietTracks {
                XCTAssertTrue(
                    raiseQuietTracks.waitForExistence(timeout: 3),
                    "Raise Quiet Tracks is hidden with Replay Gain \(mode)"
                )
            } else {
                XCTAssertTrue(
                    raiseQuietTracks.waitForNonExistence(timeout: 3),
                    "Raise Quiet Tracks is shown with Replay Gain \(mode)"
                )
            }
            XCTAssertTrue(headroom.exists, "Headroom is hidden with Replay Gain \(mode)")
        }

        selectReplayGainMode("Track", in: app)
        revealSetting(headroom, in: app)
        XCTAssertEqual(raiseQuietTracks.label, "Raise Quiet Tracks")
        XCTAssertEqual(headroom.label, "Headroom")
        assertMinimumTouchTarget(raiseQuietTracks)
        assertMinimumTouchTarget(headroom)
        let headroomExplanation = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "never peaks above the louder track")
        ).firstMatch
        XCTAssertTrue(headroomExplanation.exists, "Volume footer does not explain headroom")
        attachScreenshot(of: app, named: "audio-settings-volume")
    }

    func testAudioSettingsVolumeControlsAtAccessibilityTextSize() throws {
        let app = launchPreviewApp(arguments: ["-UITestAccessibilityText"])
        openAudioSettings(in: app)

        let picker = app.buttons["ReplayGainModePicker"]
        revealSetting(picker, in: app)
        let startingMode = try XCTUnwrap(replayGainMode(shownBy: picker), "Replay Gain picker does not show its mode")
        addTeardownBlock {
            self.selectReplayGainMode(startingMode, in: app)
        }
        selectReplayGainMode("Track", in: app)

        for identifier in ["RaiseQuietTracksToggle", "HeadroomToggle"] {
            let toggle = app.switches[identifier]
            revealSetting(toggle, in: app)
            XCTAssertTrue(toggle.isHittable, "\(identifier) is not reachable at the largest text size")
            assertMinimumTouchTarget(toggle)
            attachScreenshot(of: app, named: "audio-settings-volume-ax5-\(identifier)")
        }
    }

    func testAudioSettingsVolumeTogglesSpeakTheirNameAndState() throws {
        let app = launchPreviewApp()
        openAudioSettings(in: app)
        let picker = app.buttons["ReplayGainModePicker"]
        revealSetting(picker, in: app)
        let startingMode = try XCTUnwrap(replayGainMode(shownBy: picker), "Replay Gain picker does not show its mode")
        addTeardownBlock {
            self.selectReplayGainMode(startingMode, in: app)
        }
        selectReplayGainMode("Track", in: app)
        let headroom = app.switches["HeadroomToggle"]
        revealSetting(headroom, in: app)
        let raiseQuietTracksIsOn = app.switches["RaiseQuietTracksToggle"].value as? String == "1"
        let headroomIsOn = headroom.value as? String == "1"

        let voiceOver = XCUIDevice.shared.voiceOverService
        try voiceOver.enable()
        // Registered last, so VoiceOver is off before the mode is restored.
        addTeardownBlock {
            try? voiceOver.disable()
        }
        // Footers mention both settings too, but only the toggles start with
        // their names.
        var raiseQuietTracksSpeech: String?
        var headroomSpeech: String?
        for _ in 0..<60 where headroomSpeech == nil {
            let utterance = try voiceOver.moveForward().utterance
            if utterance.hasPrefix("Raise Quiet Tracks") { raiseQuietTracksSpeech = utterance }
            if utterance.hasPrefix("Headroom") { headroomSpeech = utterance }
        }
        let transcript = XCTAttachment(string: [raiseQuietTracksSpeech, headroomSpeech].compactMap(\.self).joined(separator: "\n"))
        transcript.name = "voiceover-volume-toggles"
        transcript.lifetime = .keepAlways
        add(transcript)

        for (speech, isOn) in [(raiseQuietTracksSpeech, raiseQuietTracksIsOn), (headroomSpeech, headroomIsOn)] {
            let spoken = try XCTUnwrap(speech, "VoiceOver did not reach a volume toggle")
            let words = Set(spoken.lowercased().split { !$0.isLetter }.map(String.init))
            XCTAssertTrue(words.contains("switch"), "VoiceOver does not announce a switch: \(spoken)")
            XCTAssertTrue(words.contains(isOn ? "on" : "off"), "VoiceOver does not announce the state: \(spoken)")
        }
    }

    /// Leaves Replay Gain, Raise Quiet Tracks and headroom off, their
    /// defaults, for the tests that follow: audio settings persist between
    /// launches. Raise Quiet Tracks shows only while Replay Gain is on, so
    /// Replay Gain goes off last.
    private func restoreDefaultVolumeSettings(in app: XCUIApplication) {
        let cancel = app.alerts.buttons["Cancel"]
        if cancel.exists { cancel.tap() }
        selectReplayGainMode("Track", in: app)
        for identifier in ["RaiseQuietTracksToggle", "HeadroomToggle"] {
            let toggle = app.switches[identifier]
            revealSetting(toggle, in: app)
            setSwitch(toggle, enabled: false)
        }
        selectReplayGainMode("Off", in: app)
    }

    func testAudioSettingsResetTurnsOffRaiseQuietTracksAndHeadroom() throws {
        let app = launchPreviewApp()
        openAudioSettings(in: app)
        // Leave all three at their defaults however the test ends.
        addTeardownBlock {
            self.restoreDefaultVolumeSettings(in: app)
        }
        selectReplayGainMode("Track", in: app)

        let raiseQuietTracks = app.switches["RaiseQuietTracksToggle"]
        let headroom = app.switches["HeadroomToggle"]
        XCTAssertTrue(raiseQuietTracks.waitForExistence(timeout: 3), "Raise Quiet Tracks is hidden with Replay Gain Track")
        // Each toggle is brought between the bars before it is tapped: with
        // only its neighbor revealed it can sit under the navigation bar.
        for toggle in [raiseQuietTracks, headroom] {
            revealSetting(toggle, in: app)
            setSwitch(toggle, enabled: true)
        }

        let resetButton = app.buttons["Reset to Defaults"]
        revealSetting(resetButton, in: app)
        resetButton.tap()
        XCTAssertTrue(
            app.staticTexts["Reset audio settings?"].waitForExistence(timeout: 3),
            "Reset confirmation title was not presented"
        )
        let resetScope = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Replay Gain, Raise Quiet Tracks, and headroom return to their defaults")
        ).firstMatch
        XCTAssertTrue(resetScope.exists, "Reset confirmation does not name Raise Quiet Tracks and headroom")
        app.buttons["Cancel"].tap()
        revealSetting(headroom, in: app, searchingUp: false)
        XCTAssertEqual(headroom.value as? String, "1", "Cancel changed headroom")
        XCTAssertEqual(raiseQuietTracks.value as? String, "1", "Cancel changed Raise Quiet Tracks")

        revealSetting(resetButton, in: app)
        resetButton.tap()
        app.buttons["Reset Audio Settings"].tap()
        revealSetting(headroom, in: app, searchingUp: false)
        let headroomOff = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0"), object: headroom)
        XCTAssertEqual(XCTWaiter.wait(for: [headroomOff], timeout: 5), .completed, "Reset did not turn headroom off")
        XCTAssertTrue(raiseQuietTracks.waitForNonExistence(timeout: 5), "Reset did not turn Replay Gain off")

        // Raise Quiet Tracks is off, not just hidden with Replay Gain.
        selectReplayGainMode("Track", in: app)
        XCTAssertTrue(raiseQuietTracks.waitForExistence(timeout: 3))
        XCTAssertEqual(raiseQuietTracks.value as? String, "0", "Reset did not turn Raise Quiet Tracks off")
    }

    func testNowPlayingSlidersExposeLabelsAndUnits() throws {
        let app = launchPreviewApp()

        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
        miniPlayer.tap()

        let volumeControl = app.otherElements["PlaybackVolumeControl"]
        XCTAssertTrue(volumeControl.waitForExistence(timeout: 5), "Playback volume control is not labeled")
        let volume = volumeControl.sliders.firstMatch
        XCTAssertTrue(volume.waitForExistence(timeout: 5), "Native system volume slider is unavailable")
        XCTAssertFalse(volume.label.isEmpty)
        XCTAssertNotNil(volume.value)

        app.buttons["More options"].tap()
        let sleepTimer = app.buttons["Sleep Timer"]
        XCTAssertTrue(sleepTimer.waitForExistence(timeout: 3))
        sleepTimer.tap()
        app.swipeUp()

        let fadeDuration = app.sliders["FadeOutDurationSlider"]
        XCTAssertTrue(fadeDuration.waitForExistence(timeout: 5), "Fade duration slider is not labeled")
        XCTAssertEqual(fadeDuration.label, "Fade Out Duration")
        XCTAssertTrue((fadeDuration.value as? String)?.contains("seconds") == true)
    }

    func testFavoriteAndLoopControlsMeetMinimumTargetSize() throws {
        let app = launchPreviewApp()
        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
        miniPlayer.tap()

        let favorite = app.buttons["Add to favorites"]
        XCTAssertTrue(favorite.waitForExistence(timeout: 5))
        assertMinimumTouchTarget(favorite)

        let loop = app.buttons["Set loop point A"]
        XCTAssertTrue(loop.waitForExistence(timeout: 5))
        assertMinimumTouchTarget(loop)
    }

    func testShuffleAndRepeatExposeStateValues() throws {
        let app = launchPreviewApp()
        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
        miniPlayer.tap()

        let shuffle = app.buttons["ShuffleButton"]
        XCTAssertTrue(shuffle.waitForExistence(timeout: 5))
        XCTAssertEqual(shuffle.label, "Shuffle")
        if shuffle.value as? String == "On" { shuffle.tap() }
        XCTAssertEqual(shuffle.value as? String, "Off")
        shuffle.tap()
        XCTAssertEqual(shuffle.value as? String, "On")

        let repeatButton = app.buttons["RepeatButton"]
        XCTAssertTrue(repeatButton.waitForExistence(timeout: 5))
        XCTAssertEqual(repeatButton.label, "Repeat")
        for _ in 0..<3 where repeatButton.value as? String != "Off" { repeatButton.tap() }
        XCTAssertEqual(repeatButton.value as? String, "Off")
        repeatButton.tap()
        XCTAssertEqual(repeatButton.value as? String, "All")
    }

    func testLyricsReplaceArtworkAndKeepTransportAvailable() throws {
        let app = launchPreviewApp()
        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10))
        miniPlayer.tap()

        app.buttons["More options"].tap()
        let lyrics = app.buttons["Lyrics"]
        XCTAssertTrue(lyrics.waitForExistence(timeout: 3))
        XCTAssertTrue(lyrics.isEnabled)
        lyrics.tap()

        let lyricsPanel = app.descendants(matching: .any)["LyricsPanel"]
        XCTAssertTrue(lyricsPanel.waitForExistence(timeout: 3))
        let closeLyrics = app.buttons["Close lyrics"]
        XCTAssertTrue(closeLyrics.waitForExistence(timeout: 3))
        XCTAssertTrue(closeLyrics.isHittable)
        XCTAssertEqual(closeLyrics.frame.width, 44, accuracy: 0.01)
        XCTAssertEqual(closeLyrics.frame.height, 44, accuracy: 0.01)
        XCTAssertTrue(app.staticTexts["Reference lyrics for accessibility testing."].exists)
        // Lyrics take the artwork's place; transport and the menu stay usable.
        XCTAssertFalse(app.buttons["NowPlayingArtwork"].exists)
        XCTAssertTrue(app.buttons["NowPlayingPlayPauseButton"].isHittable)
        XCTAssertTrue(app.buttons["More options: Lyrics showing"].exists)

        closeLyrics.tap()
        XCTAssertTrue(lyricsPanel.waitForNonExistence(timeout: 3))
        XCTAssertFalse(closeLyrics.exists)
        XCTAssertTrue(app.buttons["NowPlayingArtwork"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["More options"].waitForExistence(timeout: 3))
    }

    func testResetAllSettingsRequiresConfirmation() throws {
        let app = launchPreviewApp()
        let settingsTab = tabButton("Settings", in: app)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Settings tab not found")
        settingsTab.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "Settings did not open")

        let showExtensions = app.switches["Show File Extensions"]
        revealSetting(showExtensions, in: app)
        XCTAssertTrue(showExtensions.exists, "File extension setting not found")
        XCTAssertLessThanOrEqual(showExtensions.frame.maxY, app.otherElements["MiniPlayer"].frame.minY)
        setSwitch(showExtensions, enabled: false)
        XCTAssertEqual(showExtensions.value as? String, "0", "Test precondition did not disable file extensions")

        let resetButton = app.buttons["Reset App Preferences"]
        revealSetting(resetButton, in: app)
        XCTAssertTrue(resetButton.isHittable, "Reset button was not reachable")
        resetButton.tap()

        XCTAssertTrue(
            app.staticTexts["Reset app preferences?"].waitForExistence(timeout: 3),
            "Reset confirmation title was not presented"
        )
        let preservedDataMessage = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Your music library and imported files are not deleted.")
        ).firstMatch
        XCTAssertTrue(
            preservedDataMessage.exists,
            "Reset confirmation did not name preserved user data"
        )
        app.buttons["Cancel"].tap()

        XCTAssertEqual(showExtensions.value as? String, "0", "Cancel changed the setting")

        revealSetting(resetButton, in: app)
        resetButton.tap()
        app.buttons["Reset Preferences"].tap()
        XCTAssertEqual(showExtensions.value as? String, "1", "Confirmation did not restore the default")
    }

    func testLibraryTabsAndNowPlayingControls() throws {
        let app = launchPreviewApp()

        let libraryTab = tabButton("Library", in: app)
        XCTAssertTrue(libraryTab.waitForExistence(timeout: 10), "Library tab not found")
        libraryTab.tap()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 5), "Library screen did not appear")

        let librarySections = ["Albums", "Artists", "Playlists", "Tracks"]
        for section in librarySections {
            let sectionButton = app.buttons[section]
            XCTAssertTrue(sectionButton.waitForExistence(timeout: 5), "\(section) segment not found")
            sectionButton.tap()
        }

        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 5), "Mini player not visible")
        XCTAssertTrue(
            app.staticTexts["Impulse Response"].waitForExistence(timeout: 3),
            "Preview track was not exposed in the mini player"
        )
        miniPlayer.tap()

        XCTAssertTrue(app.staticTexts["Now Playing"].waitForExistence(timeout: 5), "Now Playing did not present")

        let controlLabels = ["Previous track", "Next track"]
        for label in controlLabels {
            let control = app.buttons[label]
            XCTAssertTrue(control.waitForExistence(timeout: 3), "\(label) control is missing")
            control.tap()
        }
        XCTAssertTrue(app.buttons["Show queue"].waitForExistence(timeout: 3), "Show queue control is missing")
    }

    func testFileManagerExposesTouchSelectionMode() throws {
        let app = launchPreviewApp(arguments: ["-UITestFileManagerData"])
        let settingsTab = tabButton("Settings", in: app)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10))
        settingsTab.tap()

        let fileManager = app.staticTexts["File Manager"]
        reveal(fileManager, in: app)
        XCTAssertTrue(fileManager.waitForExistence(timeout: 5))
        fileManager.tap()

        let edit = app.buttons["Edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 3))

        let fixtures = [
            app.staticTexts["UI Test Track.mp3"],
            app.staticTexts["UI Test Album.flac"],
            app.staticTexts["UI Test Folder"],
        ]
        for fixture in fixtures {
            XCTAssertTrue(fixture.waitForExistence(timeout: 5))
            fixture.tap()
        }

        let importSelected = app.buttons["Import Selected"]
        XCTAssertTrue(importSelected.waitForExistence(timeout: 3))
        XCTAssertTrue(importSelected.isEnabled)
        let deleteSelected = app.buttons["DeleteSelectedFilesButton"]
        XCTAssertTrue(deleteSelected.waitForExistence(timeout: 3))
        XCTAssertEqual(deleteSelected.label, "Delete 3 files")
        deleteSelected.tap()
        XCTAssertTrue(app.staticTexts["Delete Files"].waitForExistence(timeout: 3))
        app.buttons["Cancel"].tap()

        importSelected.tap()
        let importOverlay = app.otherElements["ImportStatusOverlay"]
        XCTAssertTrue(importOverlay.waitForExistence(timeout: 5))
        let overlayDone = app.buttons["ImportStatusOverlayDoneButton"]
        XCTAssertTrue(overlayDone.waitForExistence(timeout: 10))
        assertMinimumTouchTarget(overlayDone)
        overlayDone.tap()

        let finishEditing = app.buttons["Done"]
        XCTAssertTrue(finishEditing.waitForExistence(timeout: 3))
        finishEditing.tap()
        XCTAssertTrue(app.buttons["Edit"].waitForExistence(timeout: 3))
    }

    func testFileDetailsImportShowsObservedProgress() throws {
        let app = launchPreviewApp(arguments: ["-UITestFileManagerData"])
        let settingsTab = tabButton("Settings", in: app)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10))
        settingsTab.tap()

        let fileManager = app.staticTexts["File Manager"]
        reveal(fileManager, in: app)
        XCTAssertTrue(fileManager.waitForExistence(timeout: 5))
        fileManager.tap()

        let track = app.staticTexts["UI Test Track.mp3"]
        XCTAssertTrue(track.waitForExistence(timeout: 5))
        track.tap()

        let importButton = app.buttons["Import to Library"]
        XCTAssertTrue(importButton.waitForExistence(timeout: 5))
        importButton.tap()

        XCTAssertFalse(app.navigationBars["File Details"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.navigationBars["File Manager"].waitForExistence(timeout: 5))
        let importOverlay = app.otherElements["ImportStatusOverlay"]
        XCTAssertTrue(importOverlay.waitForExistence(timeout: 5))
        let overlayDone = app.buttons["ImportStatusOverlayDoneButton"]
        XCTAssertTrue(overlayDone.waitForExistence(timeout: 10))
        overlayDone.tap()
    }

    func testMiniPlayerExposesSeparateSemanticActions() throws {
        let app = launchPreviewApp()

        let openNowPlaying = app.buttons["Open Now Playing"]
        XCTAssertTrue(openNowPlaying.waitForExistence(timeout: 10))
        let pause = app.buttons["Pause"]
        let next = app.buttons["Next Track"]
        XCTAssertTrue(pause.exists)
        XCTAssertTrue(next.exists)

        openNowPlaying.tap()
        let nowPlaying = app.staticTexts["Now Playing"]
        XCTAssertTrue(nowPlaying.waitForExistence(timeout: 5))
        app.buttons["DismissNowPlayingButton"].tap()
        XCTAssertFalse(nowPlaying.waitForExistence(timeout: 1))

        pause.tap()
        XCTAssertFalse(nowPlaying.exists)
        next.tap()
        XCTAssertFalse(nowPlaying.exists)
    }

    func testLibraryTrackExposesSeparatePlayAndInformationActions() throws {
        let app = launchPreviewApp(arguments: ["-UITestLibraryData"])
        let libraryTab = tabButton("Library", in: app)
        XCTAssertTrue(libraryTab.waitForExistence(timeout: 10))
        libraryTab.tap()

        XCTAssertTrue(app.staticTexts["Semantic Track"].waitForExistence(timeout: 5))
        let play = app.buttons["Play Semantic Track by Semantic Artist"]
        let information = app.buttons["Track information for Semantic Track"]
        XCTAssertTrue(play.exists)
        XCTAssertTrue(information.exists)

        information.tap()
        XCTAssertTrue(app.navigationBars["Track Details"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()

        play.tap()
        waitForMiniPlayer("Semantic Track", in: app)
    }

    func testRelaunchRestoresLatestTrackInMiniPlayer() throws {
        let app = launchPreviewApp(arguments: [
            "-UITestLibraryData",
            "-UITestNoCurrentTrack",
            "-UITestResetQueuePersistence",
        ])

        let libraryTab = tabButton("Library", in: app)
        XCTAssertTrue(libraryTab.waitForExistence(timeout: 10))
        libraryTab.tap()

        let play = app.buttons["Play Semantic Track by Semantic Artist"]
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        play.tap()
        waitForMiniPlayer("Semantic Track", in: app)

        XCUIDevice.shared.press(.home)
        let backgrounded = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "state == %d", XCUIApplication.State.runningBackground.rawValue),
            object: app
        )
        XCTAssertEqual(XCTWaiter.wait(for: [backgrounded], timeout: 5), .completed)
        app.terminate()

        app.launchArguments = [
            "-UITestPreviewData",
            "-UITestLibraryData",
            "-UITestNoCurrentTrack",
        ]
        app.launch()

        // The latest persisted track is the launch playback surface. It is
        // paused, so the mini player exposes Play until the user resumes it.
        XCTAssertTrue(tabButton("Home", in: app).waitForExistence(timeout: 10))
        let restoredMiniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(restoredMiniPlayer.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Semantic Track"].exists)
        let restoredPlay = app.buttons["Play"]
        XCTAssertTrue(restoredPlay.exists)

        let openNowPlaying = app.buttons["Open Now Playing"]
        XCTAssertTrue(openNowPlaying.waitForExistence(timeout: 5))
        app.otherElements["MiniPlayer"].tap()
        XCTAssertTrue(app.staticTexts["Now Playing"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Semantic Track"].exists)
        let dismiss = app.buttons["DismissNowPlayingButton"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
        dismiss.tap()
        XCTAssertTrue(app.otherElements["MiniPlayer"].waitForExistence(timeout: 5))
        app.buttons["Play"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.otherElements["MiniPlayer"].waitForExistence(timeout: 5),
            "Mini player did not appear after playback resumed"
        )
    }

    func testAlbumShelfAndMosaicScrollIndependently() {
        let app = launchPreviewApp(arguments: ["-UITestLibraryData", "-UITestAlbumScrolling", "-UITestArtwork"])
        let library = tabButton("Library", in: app)
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        let shelf = app.buttons["Open album Record 47 by Semantic Artist"]
        for _ in 0..<5 where !shelf.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(shelf.isHittable)
        let start = shelf.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.4))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -220, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(app.buttons["Open album Record 45 by Semantic Artist"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        attachScreenshot(of: app, named: "Home - Album shelf after scrolling")

        library.tap()
        app.buttons["Albums"].tap()
        let menu = app.buttons["LibraryMoreMenu"]
        menu.tap()
        app.buttons["Artwork"].tap()
        let later = app.buttons["Open album Record 41 by Semantic Artist"]
        for _ in 0..<5 where !later.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(later.isHittable)
        attachScreenshot(of: app, named: "Albums - Scrolled mosaic")
        menu.tap()
        app.buttons["Default"].tap()
    }

    func testScrollingAlbumsKeepsTheNewCoverTappable() {
        let app = launchPreviewApp(arguments: ["-UITestLibraryData", "-UITestAlbumScrolling", "-UITestArtwork"])
        let library = tabButton("Library", in: app)
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        library.tap()
        app.buttons["Albums"].tap()
        let first = app.buttons["Open album Record 01 by Semantic Artist"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        let later = app.buttons["Open album Record 11 by Semantic Artist"]
        for _ in 0..<5 where !later.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(later.isHittable)
        attachScreenshot(of: app, named: "Albums - After scrolling")
        later.tap()
        let detail = app.navigationBars["Record 11"]
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        detail.buttons["Library"].tap()
        XCTAssertTrue(later.wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    func testAlbumLayoutSwitchKeepsTheSelectedCoverReachable() {
        let app = launchPreviewApp(arguments: [
            "-UITestQueueData", "-UITestCollectionData", "-UITestArtwork", "-UITestResetQueuePersistence"
        ])
        let library = tabButton("Library", in: app)
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        library.tap()
        app.buttons["Albums"].tap()
        let album = app.buttons["Open album Semantic Album by Semantic Artist"]
        XCTAssertTrue(album.waitForExistence(timeout: 5))

        for mode in ["Artwork", "Default"] {
            app.buttons["LibraryMoreMenu"].tap()
            let option = app.buttons[mode]
            XCTAssertTrue(option.waitForExistence(timeout: 3))
            option.tap()
            XCTAssertTrue(album.wait(for: \.isHittable, toEqual: true, timeout: 5))
            attachScreenshot(of: app, named: "Albums - \(mode)")
            album.tap()
            let detail = app.navigationBars["Semantic Album"]
            XCTAssertTrue(detail.waitForExistence(timeout: 5))
            detail.buttons["Library"].tap()
            XCTAssertTrue(detail.waitForNonExistence(timeout: 5))
        }
    }

    func testLibraryCollectionsExposeSemanticDetailActions() throws {
        let app = launchPreviewApp(arguments: ["-UITestLibraryData"])
        let libraryTab = tabButton("Library", in: app)
        XCTAssertTrue(libraryTab.waitForExistence(timeout: 10))
        libraryTab.tap()

        app.buttons["Albums"].tap()
        let album = app.buttons.matching(
            NSPredicate(format: "label == %@", "Open album Semantic Album by Semantic Artist")
        ).firstMatch
        XCTAssertTrue(album.waitForExistence(timeout: 5))
        album.tap()
        let albumNavigation = app.navigationBars["Semantic Album"]
        XCTAssertTrue(albumNavigation.waitForExistence(timeout: 3))
        let libraryBackButton = albumNavigation.buttons["Library"]
        XCTAssertTrue(libraryBackButton.waitForExistence(timeout: 3))
        libraryBackButton.tap()

        app.buttons["Artists"].tap()
        let artist = app.buttons["Open artist Semantic Artist"]
        XCTAssertTrue(artist.waitForExistence(timeout: 5))
        artist.tap()
        // Library artists are pushed, like albums: return with the back button.
        let artistNavigation = app.navigationBars["Artist"]
        XCTAssertTrue(artistNavigation.waitForExistence(timeout: 3))
        artistNavigation.buttons["Library"].tap()

        app.buttons["Playlists"].tap()
        let playlist = app.buttons["Open playlist Semantic Playlist"]
        XCTAssertTrue(playlist.waitForExistence(timeout: 5))
        playlist.tap()
        XCTAssertTrue(app.navigationBars["Semantic Playlist"].waitForExistence(timeout: 3))
    }

    func testStandardSearchResultsExposeSemanticActions() throws {
        let app = launchPreviewApp(arguments: ["-UITestLibraryData"])
        let searchTab = tabButton("Search", in: app)
        XCTAssertTrue(searchTab.waitForExistence(timeout: 10))
        searchTab.tap()

        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 5))
        searchField.tap()
        // Return submits the search whether or not the software keyboard is on
        // screen (it is hidden while a hardware keyboard is connected).
        searchField.typeText("Semantic\n")

        XCTAssertTrue(app.buttons["Play Semantic Track by Semantic Artist"].waitForExistence(timeout: 5))
        let album = app.buttons["Open album Semantic Album by Semantic Artist"]
        let artist = app.buttons["Open artist Semantic Artist"]
        let playlist = app.buttons["Open playlist Semantic Playlist"]
        XCTAssertTrue(album.exists)
        XCTAssertTrue(artist.exists)
        XCTAssertTrue(playlist.exists)

        // Each sheet finishes closing before the next result opens; a tap
        // during the dismissal is dropped.
        album.tap()
        XCTAssertTrue(app.navigationBars["Semantic Album"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Semantic Album"].waitForNonExistence(timeout: 3))

        artist.tap()
        XCTAssertTrue(app.navigationBars["Artist"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Artist"].waitForNonExistence(timeout: 3))

        playlist.tap()
        XCTAssertTrue(app.navigationBars["Semantic Playlist"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Semantic Playlist"].waitForNonExistence(timeout: 3))

        let play = app.buttons["Play Semantic Track by Semantic Artist"]
        for _ in 0..<4 where !play.isHittable {
            app.swipeDown()
        }
        XCTAssertTrue(play.isHittable)
        play.tap()
        waitForMiniPlayer("Semantic Track", in: app)
    }

    func testHomeBrowseSectionsExposeWorkingSemanticActions() throws {
        let app = launchPreviewApp(arguments: ["-UITestLibraryData"])

        let playActions = app.buttons.matching(
            NSPredicate(format: "label == %@", "Play Semantic Track by Semantic Artist")
        )
        // The fixture track is both the newest addition and the latest play, so
        // the spotlight and Recently Played each expose it; return to the
        // spotlight, independent of the page container's traversal order.
        let play = app.buttons["HomeFeaturedTrack"]
        XCTAssertTrue(play.waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(playActions.count, 2)
        let artist = app.buttons["Open artist Semantic Artist"]
        let album = app.buttons.matching(
            NSPredicate(format: "label == %@", "Open album Semantic Album by Semantic Artist")
        ).firstMatch
        let genre = app.buttons["Electronic"]
        XCTAssertTrue(artist.exists)
        XCTAssertTrue(album.exists)
        XCTAssertTrue(genre.exists)

        reveal(artist, in: app)
        artist.tap()
        XCTAssertTrue(app.navigationBars["Artist"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()

        reveal(genre, in: app)
        let miniPlayer = app.otherElements["MiniPlayer"]
        for _ in 0 ..< 6 where genre.frame.maxY > miniPlayer.frame.minY {
            app.swipeUp()
        }
        XCTAssertTrue(genre.isHittable)
        XCTAssertLessThanOrEqual(genre.frame.maxY, miniPlayer.frame.minY)
        assertMinimumTouchTarget(genre)
        genre.tap()
        XCTAssertTrue(app.navigationBars["Electronic"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["1 track"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Play Semantic Track by Semantic Artist"].exists)
        app.buttons["Done"].tap()

        reveal(album, in: app)
        album.tap()
        XCTAssertTrue(app.navigationBars["Semantic Album"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()

        for _ in 0..<6 where !play.isHittable {
            app.swipeDown()
        }
        XCTAssertTrue(play.isHittable)
        play.tap()
        waitForMiniPlayer("Semantic Track", in: app)
    }

    func testEmptyLibraryImportActionOpensImporter() throws {
        let app = launchPreviewApp()
        let libraryTab = tabButton("Library", in: app)
        XCTAssertTrue(libraryTab.waitForExistence(timeout: 10))
        libraryTab.tap()

        let importMusic = app.buttons["Import Music"]
        XCTAssertTrue(importMusic.waitForExistence(timeout: 5))
        importMusic.tap()

        // The streamlined flow opens the system document picker directly.
        let pickerTabBar = app.tabBars["DOC.browsingModeTabBar"]
        XCTAssertTrue(
            pickerTabBar.waitForExistence(timeout: 5),
            "System file importer did not present"
        )
    }

    func testNowPlayingArtworkExposesTrackInformationAction() throws {
        let app = launchPreviewApp()
        let openNowPlaying = app.buttons["Open Now Playing"]
        XCTAssertTrue(openNowPlaying.waitForExistence(timeout: 10))
        openNowPlaying.tap()

        let trackInformation = app.buttons["Track information for Impulse Response"]
        XCTAssertTrue(trackInformation.waitForExistence(timeout: 5))
        trackInformation.tap()
        XCTAssertTrue(app.navigationBars["Track Details"].waitForExistence(timeout: 3))
    }
}
