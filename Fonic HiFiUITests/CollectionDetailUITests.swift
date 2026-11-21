import XCTest

@MainActor
final class CollectionDetailUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func launch(artwork: Bool = true, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestPreviewData", "-UITestQueueData", "-UITestCollectionData", "-UITestResetQueuePersistence",
            "-appearanceMode", "dark",
            "-automaticMetadataEnrichment", "NO", "-musicBrainzMetadataEnrichment", "NO",
            "-musicKitMetadataEnrichment", "NO",
        ] + (artwork ? ["-UITestArtwork"] : []) + extra
        app.launch()
        addTeardownBlock { app.terminate() }
        XCTAssertTrue(app.buttons["Open artist Semantic Artist"].waitForExistence(timeout: 10))
        return app
    }

    private func capture(_ name: String, app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let layout = XCTAttachment(string: app.debugDescription)
        layout.name = name + " - Layout"
        layout.lifetime = .keepAlways
        add(layout)
    }

    private func openAlbum(_ app: XCUIApplication) {
        app.buttons["Open artist Semantic Artist"].tap()
        let release = app.scrollViews["ArtistDetailScroll"].buttons["Open album Semantic Album by Semantic Artist"]
        XCTAssertTrue(release.waitForExistence(timeout: 5))
        capture("Artist - Hero and latest release", app: app)
        release.tap()
        XCTAssertTrue(app.buttons["PlayAlbum"].waitForExistence(timeout: 5))
    }

    func testAlbumArtworkExpandsAndCollapsesWithSheet() {
        let app = launch()
        openAlbum(app)
        let artwork = app.otherElements["AlbumHeroArtwork"]
        XCTAssertTrue(artwork.waitForExistence(timeout: 5))
        let compactWidth = artwork.frame.width
        XCTAssertLessThan(compactWidth, app.windows.firstMatch.frame.width * 0.65)
        XCTAssertTrue(app.buttons["PlayAlbum"].isHittable)
        capture("Album - Compact", app: app)

        let scroll = app.scrollViews["AlbumDetailScroll"]
        scroll.swipeUp(velocity: .slow)
        let expanded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in artwork.frame.width > compactWidth * 1.6 }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expanded], timeout: 5), .completed)
        capture("Album - Expanded", app: app)
        scroll.swipeDown(velocity: .slow)
        let collapsed = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in artwork.frame.width < compactWidth * 1.1 }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [collapsed], timeout: 5), .completed)
        capture("Album - Collapsed again", app: app)
        XCTAssertTrue(app.navigationBars["Semantic Album"].buttons["Done"].isHittable)
    }

    func testArtworkReviewIsAvailableWithEnrichmentDisabled() {
        let app = launch()
        app.tabBars.buttons["Settings"].tap()
        let review = app.buttons["Review Artwork & Details"]
        for _ in 0 ..< 6 where !review.isHittable { app.swipeUp() }
        XCTAssertTrue(review.isHittable)
        review.tap()
        XCTAssertTrue(app.navigationBars["Artwork & Details"].waitForExistence(timeout: 5))
        let guidance = """
        Check the artist and edition before accepting a match. Existing information and embedded artwork are preserved.
        Removing downloads keeps any values you edited afterward.
        """
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == %@", guidance)).firstMatch.exists)
        XCTAssertTrue(app.buttons["Check Again"].firstMatch.waitForExistence(timeout: 5))
        for button in app.buttons.matching(identifier: "Check Again").allElementsBoundByIndex {
            XCTAssertFalse(button.isEnabled)
        }
        capture("Artwork review - Offline", app: app)
    }

    func testAlbumDescriptionQueueActionAndPlayback() {
        let app = launch()
        openAlbum(app)
        app.buttons["Show full album description"].tap()
        XCTAssertTrue(app.buttons["Show less album description"].waitForExistence(timeout: 3))
        app.buttons["Show less album description"].tap()
        let menu = app.buttons["More actions for Semantic Track"]
        if !menu.isHittable { app.scrollViews["AlbumDetailScroll"].swipeUp() }
        XCTAssertTrue(menu.isHittable)
        menu.tap()
        let enqueue = app.buttons["Add to Queue"]
        XCTAssertTrue(enqueue.waitForExistence(timeout: 3))
        enqueue.tap()
        capture("Album - Track actions", app: app)
        // Playback starts in place: the row reports it and the player stays closed.
        let track = app.buttons["Play Semantic Track"]
        track.tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Playing"), object: track)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["DismissNowPlayingButton"].exists)
    }

    func testAlbumRowPlaysTheAlbumFromThatTrack() {
        let app = launch()
        openAlbum(app)
        let mirrors = app.buttons["Play Mirrors"]
        for _ in 0 ..< 4 where !mirrors.isHittable { app.scrollViews["AlbumDetailScroll"].swipeUp() }
        mirrors.tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Playing"), object: mirrors)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 5), .completed)

        // Close the album and artist sheets, then skip ahead in Now Playing:
        // the next track is the album's next track, not the earlier queue.
        while app.buttons["Done"].firstMatch.exists {
            app.buttons["Done"].firstMatch.tap()
        }
        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 5))
        miniPlayer.tap()
        let title = app.staticTexts["NowPlayingTrackTitle"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Mirrors")
        app.buttons["Next track"].tap()
        let advanced = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Lost in Between"),
            object: title
        )
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 5), .completed)
    }

    func testHomeArtistRowPlaysTheArtistsTracksFromThatRow() {
        let app = launch()
        app.buttons["Open artist Semantic Artist"].tap()
        let scroll = app.scrollViews["ArtistDetailScroll"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 5))
        // Track rows show under All Tracks, listed by title: Here Again, Lost in Between, Mirrors, ...
        scroll.buttons["All Tracks"].tap()
        let lost = scroll.buttons["Play Lost in Between"]
        for _ in 0 ..< 4 where !lost.isHittable { scroll.swipeUp() }
        XCTAssertTrue(lost.isHittable)
        lost.tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Playing"), object: lost)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 5), .completed)

        while app.buttons["Done"].firstMatch.exists {
            app.buttons["Done"].firstMatch.tap()
        }
        let miniPlayer = app.otherElements["MiniPlayer"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 5))
        miniPlayer.tap()
        let title = app.staticTexts["NowPlayingTrackTitle"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        app.buttons["Next track"].tap()
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Mirrors"), object: title)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 5), .completed, "Next must follow the artist's list")
    }

    func testLibraryArtistAlbumsAndTracksUseTheSameDesign() {
        let app = launch()
        app.tabBars.buttons["Library"].tap()
        app.buttons["Artists"].tap()
        let artist = app.buttons["Open artist Semantic Artist"]
        XCTAssertTrue(artist.waitForExistence(timeout: 5))
        artist.tap()
        let release = app.scrollViews["ArtistDetailScroll"].buttons["Open album Semantic Album by Semantic Artist"]
        XCTAssertTrue(release.waitForExistence(timeout: 5))
        capture("Library - Artist", app: app)
        let artistScroll = app.scrollViews["ArtistDetailScroll"]
        artistScroll.buttons["All Tracks"].tap()
        let song = artistScroll.buttons["Play Semantic Track"]
        for _ in 0 ..< 4 where !song.isHittable { artistScroll.swipeUp() }
        XCTAssertTrue(song.isHittable)
        let albumsTab = artistScroll.buttons["Albums"]
        for _ in 0 ..< 4 where !albumsTab.isHittable { artistScroll.swipeDown() }
        albumsTab.tap()
        release.tap()
        XCTAssertTrue(app.buttons["PlayAlbum"].waitForExistence(timeout: 5))
        capture("Library - Album", app: app)
        let related = app.buttons["Open album After Hours by Semantic Artist"]
        app.scrollViews["AlbumDetailScroll"].swipeUp()
        XCTAssertTrue(related.waitForExistence(timeout: 3))
        if !related.isHittable { app.scrollViews["AlbumDetailScroll"].swipeUp() }
        related.tap()
        XCTAssertTrue(app.navigationBars["After Hours"].waitForExistence(timeout: 3))
    }

    func testMissingArtworkAndAccessibilityTextRemainUsable() {
        for (name, artwork, extra) in [
            ("Missing artwork", false, [String]()),
            ("Accessibility text", true, ["-UITestAccessibilityText"]),
            ("Light appearance", true, ["-appearanceMode", "light"]),
        ] {
            let app = launch(artwork: artwork, extra: extra)
            app.buttons["Open artist Semantic Artist"].tap()
            let release = app.scrollViews["ArtistDetailScroll"].buttons["Open album Semantic Album by Semantic Artist"]
            XCTAssertTrue(release.waitForExistence(timeout: 5))
            if !release.isHittable { app.scrollViews["ArtistDetailScroll"].swipeUp() }
            release.tap()
            XCTAssertTrue(app.scrollViews["AlbumDetailScroll"].waitForExistence(timeout: 5))
            capture("Album - " + name, app: app)
            XCTAssertTrue(app.navigationBars["Semantic Album"].buttons["Done"].isHittable)
            let play = app.buttons["PlayAlbum"]
            for _ in 0 ..< 4 where !play.isHittable { app.scrollViews["AlbumDetailScroll"].swipeUp() }
            XCTAssertTrue(play.isHittable)
            XCTAssertGreaterThanOrEqual(play.frame.height, 44)
            XCTAssertLessThanOrEqual(play.frame.maxX, app.windows.firstMatch.frame.maxX)
            app.terminate()
        }
    }
}
