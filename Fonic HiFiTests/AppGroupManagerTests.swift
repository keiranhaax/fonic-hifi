@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class AppGroupManagerTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var manager: AppGroupManager!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "AppGroupManagerTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        manager = AppGroupManager(defaults: defaults)
    }

    override func tearDown() async throws {
        defaults?.removePersistentDomain(forName: suiteName)
        manager = nil
        defaults = nil
        suiteName = ""
        try await super.tearDown()
    }

    func testUpdatePlaybackStatePersistsStateAndSyncDate() {
        let state = WidgetPlaybackState(
            isPlaying: true,
            currentTime: 30,
            duration: 180,
            shuffleEnabled: true,
            repeatMode: "all",
            hasNext: true,
            hasPrevious: true
        )

        manager.updatePlaybackState(state)

        let loaded = storedPlaybackState()
        XCTAssertEqual(loaded.isPlaying, state.isPlaying)
        XCTAssertEqual(loaded.currentTime, state.currentTime, accuracy: 0.0001)
        XCTAssertEqual(loaded.duration, state.duration, accuracy: 0.0001)
        XCTAssertEqual(loaded.shuffleEnabled, state.shuffleEnabled)
        XCTAssertEqual(loaded.repeatMode, state.repeatMode)
        XCTAssertEqual(loaded.hasNext, state.hasNext)
        XCTAssertEqual(loaded.hasPrevious, state.hasPrevious)
        XCTAssertEqual(loaded.playbackRate, state.playbackRate, accuracy: 0.0001)
        XCTAssertEqual(manager.loadLastUpdated(), defaults.object(forKey: WidgetConstants.Keys.lastUpdated) as? Date)
        XCTAssertNotNil(manager.lastSyncDate)
    }

    func testUpdatePlaybackStatePersistsProgressOnlyChanges() {
        let baseline = WidgetPlaybackState(
            isPlaying: true,
            currentTime: 10,
            duration: 200,
            shuffleEnabled: false,
            repeatMode: "none",
            hasNext: true,
            hasPrevious: false
        )
        manager.updatePlaybackState(baseline)

        let progressOnly = WidgetPlaybackState(
            isPlaying: true,
            currentTime: 90,
            duration: 200,
            shuffleEnabled: false,
            repeatMode: "none",
            hasNext: true,
            hasPrevious: false
        )
        XCTAssertTrue(manager.updatePlaybackState(progressOnly))

        let loaded = storedPlaybackState()
        XCTAssertEqual(loaded.currentTime, progressOnly.currentTime, accuracy: 0.0001)
        XCTAssertEqual(loaded.duration, baseline.duration, accuracy: 0.0001)
    }

    func testTimestampOnlyPlaybackStateChangeDoesNotWriteOrAdvanceSyncDate() throws {
        let baseline = makePlaybackState(timestamp: Date(timeIntervalSince1970: 100))
        XCTAssertTrue(manager.updatePlaybackState(baseline))
        let syncDate = try XCTUnwrap(manager.lastSyncDate)

        let timestampOnly = makePlaybackState(timestamp: Date(timeIntervalSince1970: 200))
        XCTAssertFalse(manager.updatePlaybackState(timestampOnly))
        XCTAssertEqual(manager.lastSyncDate, syncDate)
        XCTAssertEqual(manager.loadLastUpdated(), syncDate)
    }

    func testPlaybackRateChangeWrites() {
        XCTAssertTrue(manager.updatePlaybackState(makePlaybackState(playbackRate: 1.0)))
        XCTAssertTrue(manager.updatePlaybackState(makePlaybackState(playbackRate: 2.0)))
        XCTAssertEqual(storedPlaybackState().playbackRate, 2.0, accuracy: 0.0001)
    }

    func testEveryStructuralPlaybackFieldRemainsSignificant() {
        let baseline = makePlaybackState()
        let variants = [
            makePlaybackState(isPlaying: false),
            makePlaybackState(duration: 240),
            makePlaybackState(shuffleEnabled: true),
            makePlaybackState(repeatMode: "all"),
            makePlaybackState(hasNext: false),
            makePlaybackState(hasPrevious: true),
        ]

        XCTAssertTrue(manager.updatePlaybackState(baseline))
        for variant in variants {
            XCTAssertTrue(manager.updatePlaybackState(variant))
            XCTAssertTrue(manager.updatePlaybackState(baseline))
        }
    }

    func testUpdateTrackInfoSavesAndClearsData() {
        let track = makeTrackInfo(title: "One", artist: "Artist")
        manager.updateTrackInfo(track)
        XCTAssertEqual(manager.loadTrackInfo(), track)

        // Same track should be ignored and not break state.
        manager.updateTrackInfo(track)
        XCTAssertEqual(manager.loadTrackInfo(), track)

        manager.updateTrackInfo(nil)
        XCTAssertNil(manager.loadTrackInfo())
    }

    func testRepeatedUpNextPayloadLeavesTheSyncDateUntouched() async {
        await forAll({ rng in Int.random(in: 1 ... 10, using: &rng) }) { count in
            let suite = "UpNextProperty.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let manager = AppGroupManager(defaults: defaults)
            let tracks = (0 ..< count).map { self.makeTrackInfo(title: "Track \($0)", artist: "Artist") }
            try require(manager.updateUpNextTracks(tracks), "new queue ignored")
            defaults.removeObject(forKey: WidgetConstants.Keys.lastUpdated)
            let visible = Array(tracks.prefix(5))
            try require(!manager.updateUpNextTracks(visible), "unchanged payload written twice")
            try require(defaults.object(forKey: WidgetConstants.Keys.lastUpdated) == nil, "sync date changed")
            try require(manager.loadUpNextTracks() == visible, "stored entries differ")
        }
    }

    func testUpdateUpNextTracksTruncatesToFive() {
        let tracks = (0 ..< 7).map { index in
            makeTrackInfo(title: "Track-\(index)", artist: "Artist-\(index)")
        }

        manager.updateUpNextTracks(tracks)
        let loaded = manager.loadUpNextTracks()

        XCTAssertEqual(loaded.count, 5)
        XCTAssertEqual(loaded.map(\.title), tracks.prefix(5).map(\.title))
    }

    func testRelaunchedManagerClearsPriorProcessTrackAndUpNext() throws {
        let suiteName = "AppGroupManagerTests.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let priorProcess = AppGroupManager(defaults: isolatedDefaults)
        let current = makeTrackInfo(title: "Prior", artist: "Artist")
        let upcoming = makeTrackInfo(title: "Upcoming", artist: "Artist")
        priorProcess.updateTrackInfo(current)
        priorProcess.updateUpNextTracks([upcoming])

        let relaunched = AppGroupManager(defaults: isolatedDefaults)
        XCTAssertEqual(relaunched.loadTrackInfo(), current)
        XCTAssertEqual(relaunched.loadUpNextTracks(), [upcoming])

        XCTAssertTrue(relaunched.updateTrackInfo(nil))
        XCTAssertTrue(relaunched.updateUpNextTracks([]))
        XCTAssertNil(relaunched.loadTrackInfo())
        XCTAssertTrue(relaunched.loadUpNextTracks().isEmpty)
    }

    func testSameTrackCanGainArtworkWithoutChangingIdentity() throws {
        let suiteName = "AppGroupManagerTests.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let isolatedManager = AppGroupManager(defaults: isolatedDefaults)
        let trackId = UUID()
        let placeholder = makeTrackInfo(
            id: trackId,
            title: "Track",
            artist: "Artist",
            artworkKey: nil
        )
        let resolved = makeTrackInfo(
            id: trackId,
            title: "Track",
            artist: "Artist",
            artworkKey: trackId.uuidString
        )

        XCTAssertTrue(isolatedManager.updateTrackInfo(placeholder))
        XCTAssertTrue(isolatedManager.updateTrackInfo(resolved))
        XCTAssertEqual(isolatedManager.loadTrackInfo(), resolved)
    }

    func testQueuePayloadWritesAdvancePersistedSyncDate() throws {
        let suiteName = "AppGroupManagerTests.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let isolatedManager = AppGroupManager(defaults: isolatedDefaults)
        XCTAssertTrue(
            isolatedManager.updateTrackInfo(
                makeTrackInfo(title: "Current", artist: "Artist")
            )
        )
        XCTAssertNotNil(
            isolatedDefaults.object(forKey: WidgetConstants.Keys.lastUpdated) as? Date
        )

        isolatedDefaults.removeObject(forKey: WidgetConstants.Keys.lastUpdated)
        XCTAssertTrue(
            isolatedManager.updateUpNextTracks([
                makeTrackInfo(title: "Next", artist: "Artist"),
            ])
        )
        XCTAssertNotNil(
            isolatedDefaults.object(forKey: WidgetConstants.Keys.lastUpdated) as? Date
        )
    }

    /// Reads the App Group store the way the widget does.
    private func storedPlaybackState() -> WidgetPlaybackState {
        WidgetPlaybackState.loadOrIdle(from: defaults)
    }

    private func makeTrackInfo(
        id: UUID = UUID(),
        title: String,
        artist: String,
        artworkKey: String? = UUID().uuidString
    ) -> WidgetTrackInfo {
        WidgetTrackInfo(
            id: id,
            title: title,
            artist: artist,
            album: "Album",
            duration: 180,
            artworkKey: artworkKey,
            audioFormat: "FLAC",
            isLossless: true
        )
    }

    private func makePlaybackState(
        isPlaying: Bool = true,
        currentTime: TimeInterval = 30,
        duration: TimeInterval = 180,
        shuffleEnabled: Bool = false,
        repeatMode: String = "none",
        hasNext: Bool = true,
        hasPrevious: Bool = false,
        timestamp: Date = Date(timeIntervalSince1970: 100),
        playbackRate: Float = 1.0
    ) -> WidgetPlaybackState {
        WidgetPlaybackState(
            isPlaying: isPlaying,
            currentTime: currentTime,
            duration: duration,
            shuffleEnabled: shuffleEnabled,
            repeatMode: repeatMode,
            hasNext: hasNext,
            hasPrevious: hasPrevious,
            timestamp: timestamp,
            playbackRate: playbackRate
        )
    }
}
