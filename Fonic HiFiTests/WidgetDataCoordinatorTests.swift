import Combine
@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class WidgetDataCoordinatorTests: XCTestCase {
    /// P-WID-02: artwork refreshes and queue changes cannot publish before activation.
    func testActivationPublishesOnlyTheLastRestoredSelection() async {
        await forAll(cases: 25, { rng in
            (Int.random(in: 1 ... 5, using: &rng), Double.random(in: 1 ... 179, using: &rng))
        }) { input in
            let (count, position) = input
            let source = WidgetCoordinatorSource()
            let manager = RecordingWidgetSharedStateManager()
            let coordinator = self.makeCoordinator(
                source: source, manager: manager, cache: RecordingWidgetArtworkCache(), waitsForActivation: true
            )
            let tracks = (0 ..< count).map { self.makeTrack(title: "Restored \($0)") }
            for index in tracks.indices {
                source.sendQueue(QueueState(tracks: tracks, currentIndex: index, lastPlaybackPosition: position))
                await coordinator.syncCurrentState(refreshingArtwork: true)
                await coordinator.waitForPendingQueueUpdate()
                try require(manager.trackInfo == nil && manager.upNextTracks.isEmpty, "early queue publication")
                try require(manager.persistedPlaybackStates.isEmpty && manager.reloadCount == 0, "early playback publication")
            }
            coordinator.activate()
            await coordinator.waitForPendingQueueUpdate()
            await coordinator.waitForPendingReload()
            try require(manager.trackInfo?.id == tracks.last?.id && manager.reloadCount == 1, "stale or unpublished selection")
            try require(!manager.playbackState.isPlaying && manager.playbackState.playbackRate == 0, "restored playback advanced")
            try require(manager.persistedPlaybackStates.first?.currentTime == position, "first snapshot lost the saved position")
        }
    }

    /// P-WID-03: termination flushes both a pending reload and the final playback position.
    func testTerminationFlushesExactlyOnceAcrossPendingChanges() async {
        await forAll(cases: 25, { rng in
            (Bool.random(using: &rng), Double.random(in: 1 ... 179, using: &rng))
        }) { input in
            let (playing, position) = input
            let source = WidgetCoordinatorSource()
            let manager = RecordingWidgetSharedStateManager()
            let gate = ReloadGate()
            let termination = PassthroughSubject<Void, Never>()
            let coordinator = self.makeCoordinator(
                source: source, manager: manager, cache: RecordingWidgetArtworkCache(),
                reloadDelay: { try await gate.wait() }, terminationPublisher: termination.eraseToAnyPublisher()
            )
            await coordinator.waitForPendingQueueUpdate()
            let track = self.makeTrack(title: "Selected")
            source.playbackState = playing ? .playing(currentTime: position, duration: 180) : .paused(currentTime: position, duration: 180)
            source.sendQueue(QueueState(tracks: [track], currentIndex: 0))
            await coordinator.waitForPendingQueueUpdate()
            do {
                try await gate.waitForTotalWaitCount(1)
            } catch {
                await gate.releaseAll()
                await coordinator.waitForPendingReload()
                throw error
            }
            let before = manager.reloadCount
            termination.send(())
            let flushed = manager.reloadCount == 1 && manager.trackInfo?.id == track.id
                && !manager.playbackState.isPlaying && manager.playbackState.currentTime == position && manager.playbackState.playbackRate == 0
            await gate.releaseAll()
            await coordinator.waitForPendingReload()
            let failures = await gate.failureMessages
            try require(before == 0 && flushed && manager.reloadCount == 1 && failures.isEmpty, "missing or repeated termination flush")
        }
    }

    func testDrivenQueueStreamUpdatesCurrentTrackAndEveryUpNextSnapshot() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let cache = RecordingWidgetArtworkCache()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: cache
        )
        await coordinator.waitForPendingQueueUpdate()

        let first = makeTrack(title: "First")
        let second = makeTrack(title: "Second")
        let replacement = makeTrack(title: "Replacement")

        source.sendQueue(
            QueueState(
                tracks: [first, second],
                currentIndex: 0,
                repeatMode: .all,
                hasNext: true
            )
        )
        await coordinator.waitForPendingQueueUpdate()

        XCTAssertEqual(manager.trackInfo?.id, first.id)
        XCTAssertEqual(manager.upNextTracks.map(\.id), [second.id])
        XCTAssertEqual(manager.playbackState.repeatMode, "all")
        XCTAssertTrue(manager.playbackState.hasNext)

        // Current identity is unchanged; the queue-derived payload must still update.
        source.sendQueue(
            QueueState(
                tracks: [first, replacement],
                currentIndex: 0,
                repeatMode: .one,
                hasNext: true
            )
        )
        await coordinator.waitForPendingQueueUpdate()

        XCTAssertEqual(manager.trackInfo?.id, first.id)
        XCTAssertEqual(manager.upNextTracks.map(\.id), [replacement.id])
        XCTAssertEqual(manager.playbackState.repeatMode, "one")
    }

    func testNextIsDisabledOnTheLastTrackUnderRepeatOne() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache()
        )
        await coordinator.waitForPendingQueueUpdate()

        // The widget's Next runs SkipNextIntent, an explicit skip that escapes
        // repeat-one, so it has nowhere to go on the last track.
        source.sendQueue(
            QueueState(
                tracks: [makeTrack(title: "First"), makeTrack(title: "Last")],
                currentIndex: 1,
                repeatMode: .one,
                hasNext: true
            )
        )
        await coordinator.waitForPendingQueueUpdate()

        XCTAssertFalse(manager.playbackState.hasNext)
    }

    func testIdleCoordinatorCreatesNoPeriodicSleeps() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let cache = RecordingWidgetArtworkCache()
        let reloadGate = ReloadGate()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: cache,
            reloadDelay: { try await reloadGate.wait() }
        )

        await coordinator.waitForPendingQueueUpdate()
        for _ in 0 ..< 10 {
            await Task.yield()
        }

        let waitCount = await reloadGate.totalWaitCount
        XCTAssertEqual(waitCount, 0)
        XCTAssertEqual(manager.reloadCount, 0)
    }

    func testSupersededArtworkCannotOverwriteNewerTrack() async throws {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let cache = RecordingWidgetArtworkCache()
        let artworkGate = ArtworkDataGate()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: cache,
            artworkDataProvider: { trackId in
                await artworkGate.data(for: trackId)
            }
        )
        await coordinator.waitForPendingQueueUpdate()

        let first = makeTrack(title: "First")
        let second = makeTrack(title: "Second")

        source.sendQueue(QueueState(tracks: [first], currentIndex: 0))
        try await artworkGate.waitForRequestCount(1)

        source.sendQueue(QueueState(tracks: [second], currentIndex: 0))
        try await artworkGate.waitForRequestCount(2)

        await artworkGate.resolve(first.id, with: Data([0x01]))
        await artworkGate.resolve(second.id, with: Data([0x02]))
        await coordinator.waitForPendingQueueUpdate()
        for _ in 0 ..< 10 {
            await Task.yield()
        }

        let storedTrackIds = await cache.storedTrackIds
        let gateFailures = await artworkGate.failureMessages
        XCTAssertEqual(manager.trackInfo?.id, second.id)
        XCTAssertEqual(manager.trackInfo?.artworkKey, second.id.uuidString)
        XCTAssertEqual(storedTrackIds, [second.id])
        XCTAssertTrue(gateFailures.isEmpty, gateFailures.joined(separator: "; "))
    }

    func testReloadsAreDebouncedAndGenerationGated() async throws {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let cache = RecordingWidgetArtworkCache()
        let reloadGate = ReloadGate()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: cache,
            reloadDelay: { try await reloadGate.wait() }
        )
        await coordinator.waitForPendingQueueUpdate()

        let first = makeTrack(title: "First")
        let second = makeTrack(title: "Second")

        source.sendQueue(QueueState(tracks: [first], currentIndex: 0))
        try await reloadGate.waitForTotalWaitCount(1)

        source.sendQueue(QueueState(tracks: [second], currentIndex: 0))
        try await reloadGate.waitForTotalWaitCount(2)

        await reloadGate.releaseAll()
        await coordinator.waitForPendingReload()
        for _ in 0 ..< 10 {
            await Task.yield()
        }

        let gateFailures = await reloadGate.failureMessages
        XCTAssertEqual(manager.reloadCount, 1)
        XCTAssertTrue(gateFailures.isEmpty, gateFailures.joined(separator: "; "))
    }

    func testAwaitedSyncUsesLatestProvidersForIntentCallers() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let cache = RecordingWidgetArtworkCache()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: cache
        )
        await coordinator.waitForPendingQueueUpdate()

        let track = makeTrack(title: "Intent Track")
        source.queueState = QueueState(
            tracks: [track],
            currentIndex: 0,
            repeatMode: .all
        )
        source.playbackState = .playing(currentTime: 12, duration: 120)

        await coordinator.syncCurrentState()

        XCTAssertEqual(manager.trackInfo?.id, track.id)
        XCTAssertTrue(manager.playbackState.isPlaying)
        XCTAssertEqual(manager.playbackState.currentTime, 12)
        XCTAssertEqual(manager.playbackState.repeatMode, "all")
        XCTAssertFalse(coordinator.isSyncing)
        XCTAssertNotNil(coordinator.lastSyncDate)
    }

    func testContinuousPlaybackWritesOnlyAtSixtySecondCheckpointWithoutReload() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache()
        )
        await coordinator.waitForPendingQueueUpdate()
        await coordinator.waitForPendingReload()

        let start = Date(timeIntervalSince1970: 1_000)
        source.sendPlayback(.playing(currentTime: 0, duration: 180), timestamp: start)
        await coordinator.waitForPendingReload()
        manager.resetPlaybackRecording()
        let reloadCount = manager.reloadCount

        source.sendPlayback(.playing(currentTime: 1, duration: 180), timestamp: start.addingTimeInterval(1))
        source.sendPlayback(.playing(currentTime: 1.5, duration: 180), timestamp: start.addingTimeInterval(59))
        XCTAssertEqual(manager.playbackUpdateAttemptCount, 0)

        source.sendPlayback(.playing(currentTime: 2.5, duration: 180), timestamp: start.addingTimeInterval(60))
        XCTAssertEqual(manager.playbackUpdateAttemptCount, 1)
        XCTAssertEqual(manager.persistedPlaybackStates.map(\.currentTime), [2.5])
        XCTAssertEqual(manager.reloadCount, reloadCount)
    }

    func testStructuralPlaybackChangesWriteImmediately() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache()
        )
        await coordinator.waitForPendingQueueUpdate()
        manager.resetPlaybackRecording()

        let start = Date(timeIntervalSince1970: 2_000)
        source.sendPlayback(.playing(currentTime: 0, duration: 180), timestamp: start)
        source.sendPlayback(.paused(currentTime: 1, duration: 180), timestamp: start.addingTimeInterval(1))
        source.sendPlayback(.playing(currentTime: 1, duration: 180), timestamp: start.addingTimeInterval(2))
        source.sendPlayback(.playing(currentTime: 10, duration: 180), timestamp: start.addingTimeInterval(3))
        source.sendPlayback(.playing(currentTime: 10.5, duration: 200), timestamp: start.addingTimeInterval(4))
        source.sendPlayback(.playing(currentTime: 2, duration: 200), timestamp: start.addingTimeInterval(5))

        XCTAssertEqual(manager.persistedPlaybackStates.count, 6)
        XCTAssertEqual(manager.persistedPlaybackStates.map(\.currentTime), [0, 1, 1, 10, 10.5, 2])
        XCTAssertEqual(manager.persistedPlaybackStates.map(\.playbackRate), [1, 0, 1, 1, 1, 1])
    }

    func testPlaybackRateChangesPersistActualSlopeAndReloadImmediately() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache()
        )
        await coordinator.waitForPendingQueueUpdate()

        source.sendPlayback(
            .playing(currentTime: 12, duration: 120),
            timestamp: Date(timeIntervalSince1970: 3_000)
        )
        await coordinator.waitForPendingReload()
        manager.resetPlaybackRecording()
        let reloadCount = manager.reloadCount

        source.sendPlaybackRate(0.5)
        await coordinator.waitForPendingReload()
        source.sendPlaybackRate(1.0)
        await coordinator.waitForPendingReload()
        source.sendPlaybackRate(2.0)
        await coordinator.waitForPendingReload()

        XCTAssertEqual(manager.persistedPlaybackStates.map(\.playbackRate), [0.5, 1.0, 2.0])
        XCTAssertEqual(manager.reloadCount, reloadCount + 3)
    }

    func testTerminationPublishesPausedSnapshotAndReloadsImmediately() async throws {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let reloadGate = ReloadGate()
        let termination = PassthroughSubject<Void, Never>()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache(),
            reloadDelay: { try await reloadGate.wait() },
            terminationPublisher: termination.eraseToAnyPublisher()
        )
        await coordinator.waitForPendingQueueUpdate()

        let track = makeTrack(title: "Playing")
        source.playbackState = .playing(currentTime: 42, duration: 180)
        source.sendQueue(QueueState(tracks: [track], currentIndex: 0))
        await coordinator.waitForPendingQueueUpdate()
        try await reloadGate.waitForTotalWaitCount(1)
        XCTAssertTrue(manager.playbackState.isPlaying)
        XCTAssertEqual(manager.reloadCount, 0)

        termination.send(())

        // The process exits right after the notification, so the write and the
        // reload must both happen synchronously rather than after the debounce.
        XCTAssertFalse(manager.playbackState.isPlaying)
        XCTAssertEqual(manager.playbackState.currentTime, 42)
        XCTAssertEqual(manager.playbackState.duration, 180)
        XCTAssertEqual(manager.playbackState.playbackRate, 0)
        XCTAssertEqual(manager.trackInfo?.id, track.id)
        XCTAssertEqual(manager.reloadCount, 1)

        await reloadGate.releaseAll()
        await coordinator.waitForPendingReload()
        let gateFailures = await reloadGate.failureMessages
        XCTAssertEqual(manager.reloadCount, 1, "The cancelled debounced reload must not fire again")
        XCTAssertTrue(gateFailures.isEmpty, gateFailures.joined(separator: "; "))
    }

    func testTerminationFlushesAChangeStillWaitingOnTheReloadDebounce() async throws {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let reloadGate = ReloadGate()
        let termination = PassthroughSubject<Void, Never>()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache(),
            reloadDelay: { try await reloadGate.wait() },
            terminationPublisher: termination.eraseToAnyPublisher()
        )
        await coordinator.waitForPendingQueueUpdate()

        // A track change while paused is written, but its reload is still
        // inside the debounce when the app terminates.
        let track = makeTrack(title: "Changed Just Before Quit")
        source.playbackState = .paused(currentTime: 30, duration: 180)
        source.sendQueue(QueueState(tracks: [track], currentIndex: 0))
        await coordinator.waitForPendingQueueUpdate()
        try await reloadGate.waitForTotalWaitCount(1)
        XCTAssertEqual(manager.trackInfo?.id, track.id)
        XCTAssertEqual(manager.reloadCount, 0)

        termination.send(())

        // The playback payload is unchanged (already paused), yet the pending
        // change must still reach the widget before the process exits.
        XCTAssertEqual(manager.reloadCount, 1)

        await reloadGate.releaseAll()
        await coordinator.waitForPendingReload()
        let gateFailures = await reloadGate.failureMessages
        XCTAssertEqual(manager.reloadCount, 1)
        XCTAssertTrue(gateFailures.isEmpty, gateFailures.joined(separator: "; "))
    }

    /// Once every write has reached the widget, a paused termination has nothing
    /// to publish or reload.
    func testTerminationWithNothingPendingLeavesThePublishedStateAlone() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let termination = PassthroughSubject<Void, Never>()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache(),
            terminationPublisher: termination.eraseToAnyPublisher()
        )
        await coordinator.waitForPendingQueueUpdate()

        source.playbackState = .paused(currentTime: 30, duration: 180)
        source.sendQueue(QueueState(tracks: [makeTrack(title: "Paused")], currentIndex: 0))
        await coordinator.waitForPendingQueueUpdate()
        await coordinator.waitForPendingReload()
        manager.resetPlaybackRecording()
        let reloadCount = manager.reloadCount

        termination.send(())

        XCTAssertTrue(manager.persistedPlaybackStates.isEmpty)
        XCTAssertEqual(manager.reloadCount, reloadCount)
    }

    func testLaunchKeepsThePreviousPayloadUntilActivatedThenShowsTheSavedPosition() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let previousTrack = WidgetTrackInfo(
            id: UUID(),
            title: "Previous Session",
            artist: "Artist",
            album: "Album",
            duration: 200,
            artworkKey: nil,
            audioFormat: "FLAC",
            isLossless: true
        )
        manager.updateTrackInfo(previousTrack)
        manager.resetPlaybackRecording()

        // App.init builds the coordinator before the engine restores the queue.
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache(),
            waitsForActivation: true
        )
        await coordinator.waitForPendingQueueUpdate()
        await coordinator.waitForPendingReload()

        let restored = makeTrack(title: "Restored")
        source.sendQueue(
            QueueState(tracks: [restored], currentIndex: 0, lastPlaybackPosition: 130)
        )
        await coordinator.waitForPendingQueueUpdate()

        XCTAssertEqual(manager.trackInfo?.id, previousTrack.id, "No empty interim snapshot before activation")
        XCTAssertTrue(manager.persistedPlaybackStates.isEmpty)
        XCTAssertEqual(manager.reloadCount, 0)

        coordinator.activate()
        await coordinator.waitForPendingQueueUpdate()
        await coordinator.waitForPendingReload()

        // The restored track stays idle until its first play resumes at 130 s.
        XCTAssertEqual(manager.trackInfo?.id, restored.id)
        XCTAssertFalse(manager.playbackState.isPlaying)
        XCTAssertEqual(manager.playbackState.currentTime, 130)
        XCTAssertEqual(manager.playbackState.playbackRate, 0)
        XCTAssertEqual(manager.reloadCount, 1)

        coordinator.activate()
        await coordinator.waitForPendingQueueUpdate()
        await coordinator.waitForPendingReload()
        XCTAssertEqual(manager.reloadCount, 1)
    }

    func testOnlyAnIdleRestoredTrackUsesTheSavedQueuePosition() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache()
        )
        await coordinator.waitForPendingQueueUpdate()

        source.sendQueue(
            QueueState(tracks: [makeTrack(title: "Last")], currentIndex: 0, lastPlaybackPosition: 75)
        )
        await coordinator.waitForPendingQueueUpdate()
        XCTAssertEqual(manager.playbackState.currentTime, 75)

        // Stopped at the end of the queue: the saved position no longer applies.
        source.sendPlayback(.stopped)
        XCTAssertEqual(manager.playbackState.currentTime, 0)

        source.sendPlayback(.paused(currentTime: 12, duration: 180))
        XCTAssertEqual(manager.playbackState.currentTime, 12)
    }

    func testArtworkRefreshBeforeActivationWaitsAndIsReplayedByActivation() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let cache = RecordingWidgetArtworkCache()
        let provider = StubArtworkProvider(artworkData: Data([0x0B]))
        let previousTrack = WidgetTrackInfo(
            id: UUID(),
            title: "Previous Session",
            artist: "Artist",
            album: "Album",
            duration: 200,
            artworkKey: nil,
            audioFormat: "FLAC",
            isLossless: true
        )
        manager.updateTrackInfo(previousTrack)
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: cache,
            artworkDataProvider: { trackId in provider.artwork(for: trackId) },
            waitsForActivation: true
        )
        await coordinator.waitForPendingQueueUpdate()

        // An enrichment revision lands while the engine is still initializing
        // and the queue is not restored yet.
        await coordinator.syncCurrentState(refreshingArtwork: true)

        XCTAssertEqual(manager.trackInfo?.id, previousTrack.id, "No empty snapshot before activation")
        XCTAssertTrue(manager.persistedPlaybackStates.isEmpty)
        XCTAssertEqual(manager.reloadCount, 0)
        XCTAssertTrue(provider.requestedTrackIds.isEmpty)

        let restored = makeTrack(title: "Restored")
        await cache.seed([restored.id])
        source.sendQueue(QueueState(tracks: [restored], currentIndex: 0))
        coordinator.activate()
        await coordinator.waitForPendingQueueUpdate()
        await coordinator.waitForPendingReload()

        let storedTrackIds = await cache.storedTrackIds
        XCTAssertEqual(manager.trackInfo?.id, restored.id)
        XCTAssertEqual(manager.trackInfo?.artworkKey, restored.id.uuidString)
        XCTAssertEqual(provider.requestedTrackIds, [restored.id], "The missed refresh runs on activation")
        XCTAssertEqual(storedTrackIds, [restored.id])
    }

    func testIntentSyncBeforeTheEngineIsReadyPublishesNothing() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let readiness = EngineReadiness()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache(),
            waitsForActivation: true,
            isEngineReady: { readiness.isReady }
        )
        await coordinator.waitForPendingQueueUpdate()
        let track = makeTrack(title: "Not Yet")
        source.queueState = QueueState(tracks: [track], currentIndex: 0)

        await coordinator.syncCurrentState()
        XCTAssertNil(manager.trackInfo)
        XCTAssertEqual(manager.reloadCount, 0)

        readiness.isReady = true
        await coordinator.syncCurrentState()
        XCTAssertEqual(manager.trackInfo?.id, track.id)
    }

    func testIntentSyncPublishesBeforeTheLaunchTaskActivates() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: RecordingWidgetArtworkCache(),
            waitsForActivation: true
        )
        await coordinator.waitForPendingQueueUpdate()

        let track = makeTrack(title: "Intent Launch")
        source.queueState = QueueState(tracks: [track], currentIndex: 0)
        source.playbackState = .playing(currentTime: 3, duration: 180)

        await coordinator.syncCurrentState()

        XCTAssertEqual(manager.trackInfo?.id, track.id)
        XCTAssertTrue(manager.playbackState.isPlaying)

        source.sendPlayback(.paused(currentTime: 4, duration: 180))
        XCTAssertFalse(manager.playbackState.isPlaying)
    }

    func testArtworkRefreshReplacesAnExistingThumbnailAndRedraws() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let cache = RecordingWidgetArtworkCache()
        let provider = StubArtworkProvider(artworkData: Data([0x0A]))
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: cache,
            artworkDataProvider: { trackId in provider.artwork(for: trackId) }
        )
        await coordinator.waitForPendingQueueUpdate()

        let track = makeTrack(title: "Revised Cover")
        await cache.seed([track.id])
        source.queueState = QueueState(tracks: [track], currentIndex: 0)

        // An ordinary sync reuses the thumbnail that exists.
        await coordinator.syncCurrentState()
        await coordinator.waitForPendingReload()
        XCTAssertEqual(manager.trackInfo?.artworkKey, track.id.uuidString)
        XCTAssertTrue(provider.requestedTrackIds.isEmpty)
        let reloadCount = manager.reloadCount

        // After an artwork revision the cover behind it may have changed.
        await coordinator.syncCurrentState(refreshingArtwork: true)
        await coordinator.waitForPendingReload()

        let storedTrackIds = await cache.storedTrackIds
        XCTAssertEqual(provider.requestedTrackIds, [track.id])
        XCTAssertEqual(storedTrackIds, [track.id])
        XCTAssertEqual(manager.trackInfo?.artworkKey, track.id.uuidString)
        XCTAssertEqual(
            manager.reloadCount,
            reloadCount + 1,
            "The key is unchanged, so the widget needs an explicit redraw for the new image"
        )
    }

    func testArtworkRefreshRemovesAThumbnailWhoseArtworkIsGone() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let cache = RecordingWidgetArtworkCache()
        let provider = StubArtworkProvider(artworkData: nil)
        let coordinator = makeCoordinator(
            source: source,
            manager: manager,
            cache: cache,
            artworkDataProvider: { trackId in provider.artwork(for: trackId) }
        )
        await coordinator.waitForPendingQueueUpdate()

        let track = makeTrack(title: "Downloads Removed")
        await cache.seed([track.id])
        source.queueState = QueueState(tracks: [track], currentIndex: 0)
        await coordinator.syncCurrentState()
        XCTAssertEqual(manager.trackInfo?.artworkKey, track.id.uuidString)

        await coordinator.syncCurrentState(refreshingArtwork: true)

        let removedTrackIds = await cache.removedTrackIds
        XCTAssertEqual(removedTrackIds, [track.id])
        XCTAssertEqual(manager.trackInfo?.id, track.id)
        XCTAssertNil(manager.trackInfo?.artworkKey)
    }

    func testOrphanSweepRemovesOnlyThumbnailsOfTracksThatLeftTheLibrary() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let cache = RecordingWidgetArtworkCache()
        let coordinator = makeCoordinator(source: source, manager: manager, cache: cache)
        await coordinator.waitForPendingQueueUpdate()

        let inLibrary = (0 ..< 300).map { _ in UUID() }
        let deleted = (0 ..< 150).map { _ in UUID() }
        let shown = makeTrack(title: "Still Queued")
        await cache.seed(inLibrary + deleted + [shown.id])
        source.sendQueue(QueueState(tracks: [shown], currentIndex: 0))
        await coordinator.waitForPendingQueueUpdate()

        var batchSizes: [Int] = []
        await coordinator.removeOrphanedArtwork { trackIds in
            batchSizes.append(trackIds.count)
            return Set(trackIds).intersection(inLibrary)
        }

        let removedTrackIds = await cache.removedTrackIds
        XCTAssertEqual(removedTrackIds, Set(deleted), "A thumbnail the widget shows is kept")
        XCTAssertEqual(batchSizes.reduce(0, +), 451)
        XCTAssertLessThanOrEqual(batchSizes.max() ?? 0, 200)
    }

    func testOrphanSweepDeletesNothingWhenTheLibraryLookupFails() async {
        let source = WidgetCoordinatorSource()
        let manager = RecordingWidgetSharedStateManager()
        let cache = RecordingWidgetArtworkCache()
        let coordinator = makeCoordinator(source: source, manager: manager, cache: cache)
        await coordinator.waitForPendingQueueUpdate()
        await cache.seed((0 ..< 450).map { _ in UUID() })

        var lookupCount = 0
        await coordinator.removeOrphanedArtwork { _ in
            lookupCount += 1
            // The first batch reports nothing left; the second lookup fails.
            if lookupCount > 1 { throw ArtworkLookupFailure() }
            return []
        }

        let removedTrackIds = await cache.removedTrackIds
        XCTAssertEqual(lookupCount, 2)
        XCTAssertTrue(removedTrackIds.isEmpty)
    }

    private func makeCoordinator(
        source: WidgetCoordinatorSource,
        manager: RecordingWidgetSharedStateManager,
        cache: RecordingWidgetArtworkCache,
        artworkDataProvider: (@MainActor @Sendable (UUID) async -> Data?)? = nil,
        reloadDelay: @escaping @Sendable () async throws -> Void = {},
        terminationPublisher: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher(),
        waitsForActivation: Bool = false,
        isEngineReady: @escaping @MainActor @Sendable () -> Bool = { true }
    ) -> WidgetDataCoordinator {
        WidgetDataCoordinator(
            playbackStateProvider: { source.playbackState },
            playbackStatePublisher: source.playbackPublisher,
            playbackRateProvider: { source.playbackRate },
            playbackRatePublisher: source.playbackRatePublisher,
            queueStateProvider: { source.queueState },
            queueStatePublisher: source.queuePublisher,
            artworkDataProvider: artworkDataProvider,
            appGroupManager: manager,
            artworkCache: cache,
            reloadDelay: reloadDelay,
            terminationPublisher: terminationPublisher,
            waitsForActivation: waitsForActivation,
            isEngineReady: isEngineReady
        )
    }

    private func makeTrack(title: String) -> AudioTrack {
        AudioTrack(
            title: title,
            artist: "Artist",
            album: "Album",
            url: FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).flac"),
            duration: 180,
            audioFormat: "FLAC"
        )
    }
}

@MainActor
private final class WidgetCoordinatorSource {
    var playbackState: PlaybackState = .idle
    var playbackRate = 1.0
    var queueState = QueueState()

    private let playbackSubject = PassthroughSubject<PlaybackStateChange, Never>()
    private let playbackRateSubject = PassthroughSubject<Double, Never>()
    private let queueSubject = PassthroughSubject<QueueState, Never>()

    var playbackPublisher: AnyPublisher<PlaybackStateChange, Never> {
        playbackSubject.eraseToAnyPublisher()
    }

    var queuePublisher: AnyPublisher<QueueState, Never> {
        queueSubject.eraseToAnyPublisher()
    }

    var playbackRatePublisher: AnyPublisher<Double, Never> {
        playbackRateSubject.eraseToAnyPublisher()
    }

    func sendPlayback(_ state: PlaybackState, timestamp: Date = Date()) {
        let previous = playbackState
        playbackState = state
        playbackSubject.send(
            PlaybackStateChange(from: previous, to: state, timestamp: timestamp)
        )
    }

    func sendPlaybackRate(_ rate: Double) {
        playbackRate = rate
        playbackRateSubject.send(rate)
    }

    func sendQueue(_ state: QueueState) {
        queueState = state
        queueSubject.send(state)
    }
}

@MainActor
private final class RecordingWidgetSharedStateManager: WidgetSharedStateManaging {
    private(set) var playbackState = WidgetPlaybackState.idle
    private(set) var trackInfo: WidgetTrackInfo?
    private(set) var upNextTracks: [WidgetTrackInfo] = []
    private(set) var reloadCount = 0
    private(set) var playbackUpdateAttemptCount = 0
    private(set) var persistedPlaybackStates: [WidgetPlaybackState] = []

    @discardableResult
    func updatePlaybackState(_ state: WidgetPlaybackState) -> Bool {
        playbackUpdateAttemptCount += 1
        guard !isMeaningfullyEqual(playbackState, state) else { return false }
        playbackState = state
        persistedPlaybackStates.append(state)
        return true
    }

    @discardableResult
    func updateTrackInfo(_ track: WidgetTrackInfo?) -> Bool {
        guard track != trackInfo else { return false }
        trackInfo = track
        return true
    }

    @discardableResult
    func updateUpNextTracks(_ tracks: [WidgetTrackInfo]) -> Bool {
        guard tracks != upNextTracks else { return false }
        upNextTracks = tracks
        return true
    }

    func loadTrackInfo() -> WidgetTrackInfo? {
        trackInfo
    }

    func loadUpNextTracks() -> [WidgetTrackInfo] {
        upNextTracks
    }

    func reloadWidgetTimelines() {
        reloadCount += 1
    }

    func resetPlaybackRecording() {
        playbackUpdateAttemptCount = 0
        persistedPlaybackStates.removeAll()
    }

    private func isMeaningfullyEqual(
        _ lhs: WidgetPlaybackState,
        _ rhs: WidgetPlaybackState
    ) -> Bool {
        lhs.isPlaying == rhs.isPlaying
            && lhs.currentTime == rhs.currentTime
            && lhs.hasNext == rhs.hasNext
            && lhs.hasPrevious == rhs.hasPrevious
            && lhs.shuffleEnabled == rhs.shuffleEnabled
            && lhs.repeatMode == rhs.repeatMode
            && abs(lhs.duration - rhs.duration) < 0.1
            && lhs.playbackRate == rhs.playbackRate
    }
}

private actor RecordingWidgetArtworkCache: WidgetArtworkCaching {
    private var keys = Set<String>()
    private(set) var storedTrackIds: [UUID] = []
    private(set) var removedTrackIds = Set<UUID>()

    func seed(_ trackIds: [UUID]) {
        keys.formUnion(trackIds.map(\.uuidString))
    }

    func existingArtworkKeys(for trackIds: [UUID]) async -> Set<String> {
        keys.intersection(trackIds.map(\.uuidString))
    }

    func storeArtworkData(_: Data, forTrackId trackId: UUID) async throws -> String? {
        try Task.checkCancellation()
        storedTrackIds.append(trackId)
        keys.insert(trackId.uuidString)
        return trackId.uuidString
    }

    func cachedTrackIds() async -> [UUID] {
        keys.compactMap(UUID.init(uuidString:))
    }

    func removeArtwork(forTrackIds trackIds: Set<UUID>) async {
        removedTrackIds.formUnion(trackIds)
        keys.subtract(trackIds.map(\.uuidString))
    }
}

@MainActor
private final class StubArtworkProvider {
    var artworkData: Data?
    private(set) var requestedTrackIds: [UUID] = []

    init(artworkData: Data?) {
        self.artworkData = artworkData
    }

    func artwork(for trackId: UUID) -> Data? {
        requestedTrackIds.append(trackId)
        return artworkData
    }
}

private struct ArtworkLookupFailure: Error {}

@MainActor
private final class EngineReadiness {
    var isReady = false
}

private actor ArtworkDataGate {
    private struct DataWaiter {
        let trackId: UUID
        let continuation: CheckedContinuation<Data?, Error>
    }

    private struct CountWaiter {
        let expectedCount: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private var dataWaiters: [UUID: DataWaiter] = [:]
    private var requestCount = 0
    private var countWaiters: [UUID: CountWaiter] = [:]
    private(set) var failureMessages: [String] = []

    func data(for trackId: UUID) async -> Data? {
        requestCount += 1
        resumeSatisfiedCountWaiters()

        let waiterId = UUID()
        do {
            return try await withAsyncGateTimeout("artwork data request") {
                try await self.suspendForData(trackId: trackId, waiterId: waiterId)
            }
        } catch is CancellationError {
            return nil
        } catch {
            failureMessages.append(String(describing: error))
            return nil
        }
    }

    func waitForRequestCount(_ expectedCount: Int) async throws {
        guard requestCount < expectedCount else { return }

        let waiterId = UUID()
        try await withAsyncGateTimeout("artwork request count \(expectedCount)") {
            try await self.suspendForRequestCount(
                expectedCount,
                waiterId: waiterId
            )
        }
    }

    func resolve(_ trackId: UUID, with data: Data?) {
        let waiterIds = dataWaiters.compactMap { waiterId, waiter in
            waiter.trackId == trackId ? waiterId : nil
        }
        for waiterId in waiterIds {
            dataWaiters.removeValue(forKey: waiterId)?.continuation.resume(returning: data)
        }
    }

    private func suspendForData(trackId: UUID, waiterId: UUID) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    dataWaiters[waiterId] = DataWaiter(
                        trackId: trackId,
                        continuation: continuation
                    )
                }
            }
        } onCancel: {
            Task { await self.cancelDataWaiter(waiterId) }
        }
    }

    private func suspendForRequestCount(
        _ expectedCount: Int,
        waiterId: UUID
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if requestCount >= expectedCount {
                    continuation.resume(returning: ())
                } else {
                    countWaiters[waiterId] = CountWaiter(
                        expectedCount: expectedCount,
                        continuation: continuation
                    )
                }
            }
        } onCancel: {
            Task { await self.cancelCountWaiter(waiterId) }
        }
    }

    private func cancelDataWaiter(_ waiterId: UUID) {
        dataWaiters.removeValue(forKey: waiterId)?.continuation.resume(
            throwing: CancellationError()
        )
    }

    private func cancelCountWaiter(_ waiterId: UUID) {
        countWaiters.removeValue(forKey: waiterId)?.continuation.resume(
            throwing: CancellationError()
        )
    }

    private func resumeSatisfiedCountWaiters() {
        let waiterIds = countWaiters.compactMap { waiterId, waiter in
            waiter.expectedCount <= requestCount ? waiterId : nil
        }
        for waiterId in waiterIds {
            countWaiters.removeValue(forKey: waiterId)?.continuation.resume(returning: ())
        }
    }
}

private actor ReloadGate {
    private struct CountWaiter {
        let expectedCount: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private var waitContinuations: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var countWaiters: [UUID: CountWaiter] = [:]
    private(set) var totalWaitCount = 0
    private(set) var failureMessages: [String] = []

    func wait() async throws {
        totalWaitCount += 1
        resumeSatisfiedCountWaiters()

        let waiterId = UUID()
        do {
            try await withAsyncGateTimeout("widget reload delay") {
                try await self.suspendForRelease(waiterId: waiterId)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            failureMessages.append(String(describing: error))
            throw error
        }
    }

    func waitForTotalWaitCount(_ expectedCount: Int) async throws {
        guard totalWaitCount < expectedCount else { return }

        let waiterId = UUID()
        try await withAsyncGateTimeout("reload wait count \(expectedCount)") {
            try await self.suspendForWaitCount(
                expectedCount,
                waiterId: waiterId
            )
        }
    }

    func releaseAll() {
        let continuations = Array(waitContinuations.values)
        waitContinuations.removeAll()
        continuations.forEach { $0.resume(returning: ()) }
    }

    private func suspendForRelease(waiterId: UUID) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waitContinuations[waiterId] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelReleaseWaiter(waiterId) }
        }
    }

    private func suspendForWaitCount(
        _ expectedCount: Int,
        waiterId: UUID
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if totalWaitCount >= expectedCount {
                    continuation.resume(returning: ())
                } else {
                    countWaiters[waiterId] = CountWaiter(
                        expectedCount: expectedCount,
                        continuation: continuation
                    )
                }
            }
        } onCancel: {
            Task { await self.cancelCountWaiter(waiterId) }
        }
    }

    private func cancelReleaseWaiter(_ waiterId: UUID) {
        waitContinuations.removeValue(forKey: waiterId)?.resume(
            throwing: CancellationError()
        )
    }

    private func cancelCountWaiter(_ waiterId: UUID) {
        countWaiters.removeValue(forKey: waiterId)?.continuation.resume(
            throwing: CancellationError()
        )
    }

    private func resumeSatisfiedCountWaiters() {
        let waiterIds = countWaiters.compactMap { waiterId, waiter in
            waiter.expectedCount <= totalWaitCount ? waiterId : nil
        }
        for waiterId in waiterIds {
            countWaiters.removeValue(forKey: waiterId)?.continuation.resume(returning: ())
        }
    }
}

private enum AsyncGateError: Error, CustomStringConvertible {
    case timedOut(String)

    var description: String {
        switch self {
        case let .timedOut(operation):
            "Timed out waiting for \(operation)"
        }
    }
}

private func withAsyncGateTimeout<Value: Sendable>(
    _ operationDescription: String,
    timeout: Duration = .seconds(2),
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        defer { group.cancelAll() }

        group.addTask {
            try await operation()
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw AsyncGateError.timedOut(operationDescription)
        }

        guard let value = try await group.next() else {
            throw AsyncGateError.timedOut(operationDescription)
        }
        return value
    }
}
