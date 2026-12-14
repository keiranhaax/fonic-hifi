@testable import Fonic_HiFi
import SwiftData
import SwiftUI
import XCTest

@MainActor
final class NowPlayingAccessibilityTests: XCTestCase {
    func testCustomTransitionsRespectBothMotionSettings() {
        for preference in [false, true] {
            XCTAssertNil(NowPlayingContent.transitionAnimation(
                reduceMotion: true,
                animationEnabled: preference
            ))
        }
        XCTAssertNil(NowPlayingContent.transitionAnimation(reduceMotion: false, animationEnabled: false))
        XCTAssertNotNil(NowPlayingContent.transitionAnimation(reduceMotion: false, animationEnabled: true))
    }

    func testArtworkUsesAvailableHeightAndAccessibilityTextSize() {
        let portrait = NowPlayingContent.adaptiveArtworkSize(
            for: CGSize(width: 390, height: 844),
            accessibilityText: false
        )
        let landscape = NowPlayingContent.adaptiveArtworkSize(
            for: CGSize(width: 844, height: 390),
            accessibilityText: false
        )
        let accessibility = NowPlayingContent.adaptiveArtworkSize(
            for: CGSize(width: 390, height: 844),
            accessibilityText: true
        )

        XCTAssertGreaterThan(portrait, landscape)
        XCTAssertLessThan(accessibility, portrait)
        XCTAssertGreaterThanOrEqual(landscape, 120)
        XCTAssertEqual(portrait, 390 - DesignTokens.Spacing.medium * 2)
    }

    func testArtworkNeverExceedsNarrowContainerContentWidth() {
        let containerWidth: CGFloat = 140
        let artwork = NowPlayingContent.adaptiveArtworkSize(
            for: CGSize(width: containerWidth, height: 300),
            accessibilityText: true
        )
        let availableWidth = containerWidth - (DesignTokens.Spacing.medium * 2)

        XCTAssertGreaterThanOrEqual(artwork, 0)
        XCTAssertLessThanOrEqual(artwork, availableWidth)
    }

    func testArtworkBoundsOnWideAndTinyContainers() {
        XCTAssertEqual(NowPlayingContent.adaptiveArtworkSize(
            for: CGSize(width: 1024, height: 1366),
            accessibilityText: false
        ), 448)
        XCTAssertEqual(NowPlayingContent.adaptiveArtworkSize(
            for: CGSize(width: 20, height: 300),
            accessibilityText: false
        ), 0)
    }

    func testSameCoverKeepsItsPresentationIdentity() async throws {
        let presentation = ArtworkPresentation()
        let data = artworkData(.systemOrange)
        await presentation.load { data }
        let first = try XCTUnwrap(presentation.artwork)

        await presentation.load { data }

        XCTAssertEqual(presentation.artwork?.id, first.id)
        XCTAssertTrue(presentation.artwork?.image === first.image)
    }

    func testQueueTrackIdentityLoadsLocalArtwork() async throws {
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let track = Track(
            url: URL(fileURLWithPath: "/artwork-lookup-only"),
            title: "Local Sleeve",
            artist: "Test Artist",
            album: "Test Album",
            audioFormat: "WAV",
            duration: 60
        )
        track.artwork = artworkData(.systemOrange)
        container.mainContext.insert(track)
        try container.mainContext.save()
        let service = ArtworkService(container: container)
        let presentation = ArtworkPresentation()
        let queueTrack = track.toAudioTrack()

        await presentation.load { await service.artwork(for: queueTrack.id) }
        XCTAssertNotNil(presentation.artwork)
        await presentation.load { await service.artwork(for: UUID()) }
        XCTAssertNil(presentation.artwork)
    }

    func testQueueSeparatesCurrentAndUpcomingAccessibilityStates() {
        XCTAssertTrue(QueueRowPlaybackState.playing.isCurrent)
        XCTAssertTrue(QueueRowPlaybackState.paused.isCurrent)
        XCTAssertFalse(QueueRowPlaybackState.upNext.isCurrent)
        XCTAssertNotEqual(QueueRowPlaybackState.upNext.title, QueueRowPlaybackState.paused.title)
        XCTAssertNotEqual(QueueRowPlaybackState.playing.title, QueueRowPlaybackState.paused.title)
    }

    func testSleeveRestsOnPauseAndHoldsThroughSeekAndLoad() {
        let paused = PlaybackState.paused(currentTime: 10, duration: 60)
        let playing = PlaybackState.playing(currentTime: 10, duration: 60)
        let seeking = PlaybackState.seeking(targetTime: 30, currentTime: 10)

        XCTAssertTrue(NowPlayingContent.sleeveRests(after: paused, resting: false))
        XCTAssertFalse(NowPlayingContent.sleeveRests(after: playing, resting: true))
        // A scrub while paused and a skip while playing pass through these.
        XCTAssertTrue(NowPlayingContent.sleeveRests(after: seeking, resting: true))
        XCTAssertFalse(NowPlayingContent.sleeveRests(after: seeking, resting: false))
        XCTAssertFalse(NowPlayingContent.sleeveRests(after: .loading(), resting: false))
        XCTAssertTrue(NowPlayingContent.sleeveRests(after: .stopped, resting: true))
    }

    func testCoverStaysVisibleUntilReplacementIsReady() async throws {
        let presentation = ArtworkPresentation()
        await presentation.load { self.artworkData(.systemOrange) }
        let firstID = try XCTUnwrap(presentation.artwork?.id)
        let started = expectation(description: "Replacement fetch started")
        var reply: CheckedContinuation<Data?, Never>?
        let loading = Task {
            await presentation.load {
                await withCheckedContinuation { continuation in
                    reply = continuation
                    started.fulfill()
                }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(presentation.artwork?.id, firstID)

        reply?.resume(returning: artworkData(.systemBlue))
        await loading.value
        XCTAssertNotNil(presentation.artwork)
        XCTAssertNotEqual(presentation.artwork?.id, firstID)
    }

    func testRapidReturnToSameCoverDiscardsLateReplacement() async throws {
        let presentation = ArtworkPresentation()
        let original = artworkData(.systemOrange)
        await presentation.load { original }
        let firstID = try XCTUnwrap(presentation.artwork?.id)
        let started = expectation(description: "Intermediate cover fetch started")
        var reply: CheckedContinuation<Data?, Never>?
        let loading = Task {
            await presentation.load {
                await withCheckedContinuation { continuation in
                    reply = continuation
                    started.fulfill()
                }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        await presentation.load { original }
        reply?.resume(returning: artworkData(.systemBlue))
        await loading.value

        XCTAssertEqual(presentation.artwork?.id, firstID)
    }

    func testCancelledReplacementDoesNotPublish() async throws {
        let presentation = ArtworkPresentation()
        await presentation.load { self.artworkData(.systemOrange) }
        let firstID = try XCTUnwrap(presentation.artwork?.id)
        let started = expectation(description: "Cancelled fetch started")
        var reply: CheckedContinuation<Data?, Never>?
        let loading = Task {
            await presentation.load {
                await withCheckedContinuation { continuation in
                    reply = continuation
                    started.fulfill()
                }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        loading.cancel()
        reply?.resume(returning: artworkData(.systemBlue))
        await loading.value

        XCTAssertEqual(presentation.artwork?.id, firstID)
    }

    func testMissingAndInvalidCoversClearStaleArtwork() async {
        let presentation = ArtworkPresentation()
        let valid = artworkData(.systemOrange)
        let unavailableCovers: [Data?] = [nil, Data([0, 1, 2])]
        for unavailable in unavailableCovers {
            await presentation.load { valid }
            XCTAssertNotNil(presentation.artwork)
            await presentation.load { unavailable }
            XCTAssertNil(presentation.artwork)
        }
    }

    private func artworkData(_ color: UIColor) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
            .pngData { context in
                color.setFill()
                context.fill(context.format.bounds)
            }
    }

    func testAirPlayActiveTintStaysDistinctFromWhiteIdleGlyph() {
        let saturated = Color(red: 0.9, green: 0.3, blue: 0.1)
        let nearlyWhite = Color(red: 0.97, green: 0.95, blue: 0.9)

        XCTAssertEqual(AirPlayRouteButton.distinctActiveTint(for: saturated), saturated)
        XCTAssertEqual(AirPlayRouteButton.distinctActiveTint(for: nearlyWhite), .accentColor)
        XCTAssertEqual(AirPlayRouteButton.distinctActiveTint(for: .white), .accentColor)
    }

    func testLyricsDimTheImmersiveCoverAndHideItWithReducedTransparency() {
        XCTAssertGreaterThan(NowPlayingContent.lyricsScrimOpacity(reduceTransparency: false), 0.5)
        XCTAssertLessThan(NowPlayingContent.lyricsScrimOpacity(reduceTransparency: false), 1)
        XCTAssertEqual(NowPlayingContent.lyricsScrimOpacity(reduceTransparency: true), 1)
    }

    func testActivePlaybackModesHaveNonColorCue() {
        let active = NowPlayingContent.playbackModeVisualState(
            isActive: true,
            differentiateWithoutColor: false
        )
        let inactive = NowPlayingContent.playbackModeVisualState(
            isActive: false,
            differentiateWithoutColor: false
        )
        let differentiatedInactive = NowPlayingContent.playbackModeVisualState(
            isActive: false,
            differentiateWithoutColor: true
        )

        XCTAssertTrue(active.showsBadge)
        XCTAssertTrue(active.showsOutline)
        XCTAssertGreaterThan(active.outlineWidth, inactive.outlineWidth)
        XCTAssertFalse(inactive.showsBadge)
        XCTAssertFalse(inactive.showsOutline)
        XCTAssertTrue(differentiatedInactive.showsOutline)
    }
}
