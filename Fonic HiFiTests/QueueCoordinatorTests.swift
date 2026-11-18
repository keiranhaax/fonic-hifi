import Combine
@testable import Fonic_HiFi
import XCTest

@MainActor
final class QueueCoordinatorTests: XCTestCase {
    func testPlayNextCrossfadesWhenEnabled() async throws {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        stateManager.forceUpdateState(.playing(currentTime: 0, duration: 180))

        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 1.5,
        )

        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        _ = queueManager.setCurrentTrack(tracks[0])

        try await coordination.coordinator.playNext()

        XCTAssertEqual(coordination.playback.crossfadeCalls.count, 1)
        XCTAssertTrue(coordination.playback.playCalls.isEmpty)
        XCTAssertEqual(queueManager.currentTrack?.id, tracks[1].id)
    }

    func testPlayNextUsesPlayWhenCrossfadeDisabled() async throws {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        stateManager.forceUpdateState(.playing(currentTime: 0, duration: 200))

        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 0,
        )

        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        _ = queueManager.setCurrentTrack(tracks[0])

        try await coordination.coordinator.playNext()

        XCTAssertEqual(coordination.playback.playCalls.count, 1)
        XCTAssertTrue(coordination.playback.crossfadeCalls.isEmpty)
    }

    func testCompletionAdoptsAnArmedTransitionWhenTheControllerDeclinesACrossfade() async throws {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        stateManager.forceUpdateState(.playing(currentTime: 0, duration: 180))
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 1.5,
        )
        coordination.playback.shouldCrossfadeAtCompletion = false
        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        _ = queueManager.setCurrentTrack(tracks[0])

        try await coordination.coordinator.playNextAfterCompletion()

        XCTAssertEqual(coordination.playback.playCalls.count, 1)
        XCTAssertTrue(coordination.playback.crossfadeCalls.isEmpty)
        XCTAssertEqual(queueManager.currentTrack?.id, tracks[1].id)
    }

    func testCompletionCrossfadesWhenTheControllerAsksForIt() async throws {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        stateManager.forceUpdateState(.playing(currentTime: 0, duration: 180))
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 1.5,
        )
        coordination.playback.shouldCrossfadeAtCompletion = true
        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        _ = queueManager.setCurrentTrack(tracks[0])

        try await coordination.coordinator.playNextAfterCompletion()

        XCTAssertEqual(coordination.playback.crossfadeCalls.count, 1)
        XCTAssertTrue(coordination.playback.playCalls.isEmpty)
    }

    func testManualSkipsNeverCrossfadeWhenTransitionsAreOff() async throws {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        stateManager.forceUpdateState(.playing(currentTime: 0, duration: 180))
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 1.5,
            transitionMode: .off,
        )
        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        _ = queueManager.setCurrentTrack(tracks[0])

        try await coordination.coordinator.playNext()

        XCTAssertEqual(coordination.playback.playCalls.count, 1)
        XCTAssertTrue(coordination.playback.crossfadeCalls.isEmpty)
        XCTAssertEqual(queueManager.currentTrack?.id, tracks[1].id)
    }

    func testManualSkipsKeepTheCrossfadeUnderSmartTransitions() async throws {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        stateManager.forceUpdateState(.playing(currentTime: 0, duration: 180))
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 1.5,
            transitionMode: .smart,
        )
        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        _ = queueManager.setCurrentTrack(tracks[0])

        try await coordination.coordinator.playNext()

        XCTAssertEqual(coordination.playback.crossfadeCalls.count, 1)
    }

    func testPlayNextAdvancesUnderRepeatOne() async throws {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 0,
        )

        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        queueManager.repeatMode = .one

        try await coordination.coordinator.playNext()

        XCTAssertEqual(queueManager.currentTrack?.id, tracks[1].id)
        XCTAssertEqual(coordination.playback.playCalls.last?.queueEntry?.id, tracks[1].id)
    }

    func testPlayPreviousAdvancesUnderRepeatOne() async throws {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 0,
        )

        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[1]))
        queueManager.repeatMode = .one

        try await coordination.coordinator.playPrevious()

        XCTAssertEqual(queueManager.currentTrack?.id, tracks[0].id)
        XCTAssertEqual(coordination.playback.playCalls.last?.queueEntry?.id, tracks[0].id)
    }

    func testNaturalCompletionStillRepeatsUnderRepeatOne() async throws {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 0,
        )

        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        queueManager.repeatMode = .one

        try await coordination.coordinator.playNextAfterCompletion()

        XCTAssertEqual(queueManager.currentTrack?.id, tracks[0].id)
        XCTAssertEqual(coordination.playback.playCalls.last?.queueEntry?.id, tracks[0].id)
    }

    func testPlayNextFinishesQueueWhenNoUpcomingTrack() async {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        stateManager.forceUpdateState(.playing(currentTime: 0, duration: 120))

        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 1,
        )

        let didAdvance = try? await coordination.coordinator.playNext()

        // End of queue keeps the last track as a stopped surface instead of
        // tearing playback down.
        XCTAssertFalse(didAdvance ?? true)
        XCTAssertEqual(coordination.playback.finishQueueCalls, 1)
        XCTAssertEqual(coordination.playback.stopCalls, 0)
        XCTAssertTrue(coordination.playback.playCalls.isEmpty)
        XCTAssertTrue(coordination.playback.crossfadeCalls.isEmpty)
    }

    func testPlayNextFailureLeavesQueueAndHistoryUnchanged() async {
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            crossfadeDuration: 0,
        )

        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        coordination.playback.playError = AudioError.playbackFailed(reason: "injected")

        do {
            try await coordination.coordinator.playNext()
            XCTFail("Expected the injected playback failure")
        } catch {
            XCTAssertEqual(queueManager.currentTrack?.id, tracks[0].id)
            XCTAssertTrue(queueManager.history.isEmpty)
            XCTAssertEqual(coordination.playback.playCalls.count, 1)
        }
    }

    func testManualNextStepsPastTrackThatFailedToStart() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let tracks = makeQueue(count: 3)
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        coordination.playback.playErrorsByURL[tracks[1].url] = AudioError.fileNotFound(tracks[1].url)

        do {
            try await coordination.coordinator.playNext()
            XCTFail("Expected the broken track to fail")
        } catch {
            XCTAssertEqual(queueManager.currentTrack?.id, tracks[0].id)
        }

        try await coordination.coordinator.playNext()

        XCTAssertEqual(coordination.playback.playCalls.map(\.queueEntry?.id), [tracks[1].id, tracks[2].id])
        XCTAssertEqual(queueManager.currentTrack?.id, tracks[2].id)
        XCTAssertEqual(queueManager.history.map(\.id), [tracks[0].id])
    }

    func testTransientStartFailureRetriesTheSameTrack() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let tracks = makeQueue(count: 3)
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        coordination.playback.playErrorsByURL[tracks[1].url] =
            AudioError.sessionConfigurationFailed(reason: "injected")

        _ = try? await coordination.coordinator.playNext()
        coordination.playback.playErrorsByURL.removeAll()
        try await coordination.coordinator.playNext()

        XCTAssertEqual(coordination.playback.playCalls.map(\.queueEntry?.id), [tracks[1].id, tracks[1].id])
        XCTAssertEqual(queueManager.currentTrack?.id, tracks[1].id)
    }

    func testNavigationSkipsUnavailableEntriesWithoutAttemptingThem() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        var tracks = makeQueue(count: 3)
        tracks[1].isAvailable = false
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))

        try await coordination.coordinator.playNext()
        try await coordination.coordinator.playPrevious()

        XCTAssertEqual(coordination.playback.playCalls.map(\.queueEntry?.id), [tracks[2].id, tracks[0].id])
        XCTAssertEqual(queueManager.currentTrack?.id, tracks[0].id)
    }

    func testRepeatedNextOverBrokenTracksIsBoundedAndSurfaced() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let tracks = makeQueue(count: 3)
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        for track in tracks.dropFirst() {
            coordination.playback.playErrorsByURL[track.url] = AudioError.decodingFailed(reason: "corrupt")
        }

        for _ in 0 ..< 4 {
            do {
                try await coordination.coordinator.playNext()
                XCTFail("Every remaining track is broken")
            } catch {
                XCTAssertFalse(error is CancellationError)
            }
        }

        // One attempt per broken track, then a surfaced failure with no
        // further attempts; the audible track never changes.
        XCTAssertEqual(coordination.playback.playCalls.map(\.queueEntry?.id), [tracks[1].id, tracks[2].id])
        XCTAssertEqual(queueManager.currentTrack?.id, tracks[0].id)
        XCTAssertEqual(coordination.playback.finishQueueCalls, 0)
    }

    func testRepeatAllWalkOverUnavailableEntriesTerminates() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        var tracks = makeQueue(count: 3)
        tracks[0].isAvailable = false
        tracks[1].isAvailable = false
        tracks[2].isAvailable = false
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        queueManager.repeatMode = .all

        do {
            try await coordination.coordinator.playNextAfterCompletion()
            XCTFail("No queued track is available")
        } catch {
            XCTAssertTrue(coordination.playback.playCalls.isEmpty)
        }
    }

    func testExplicitSelectionRetriesAMarkedTrack() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let tracks = makeQueue(count: 3)
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        coordination.playback.playErrorsByURL[tracks[1].url] = AudioError.fileNotFound(tracks[1].url)
        _ = try? await coordination.coordinator.playNext()
        coordination.playback.playErrorsByURL.removeAll()

        try await coordination.coordinator.jumpToTrack(tracks[1])
        XCTAssertEqual(queueManager.currentTrack?.id, tracks[1].id)

        // A successful start clears the mark, so Previous may return to it.
        try await coordination.coordinator.playNext()
        try await coordination.coordinator.playPrevious()
        XCTAssertEqual(queueManager.currentTrack?.id, tracks[1].id)
    }

    func testPlayNextPlaysPastATrackQueuedTwice() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let tracks = makeQueue(count: 4)
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        // Play Next on the third track while the first plays.
        queueManager.enqueueNext(tracks: [tracks[2]])

        for _ in 0 ..< 4 {
            let didAdvance = try await coordination.coordinator.playNext()
            XCTAssertTrue(didAdvance)
        }
        let didAdvancePastEnd = try await coordination.coordinator.playNext()

        let played = coordination.playback.playCalls.map { $0.queueEntry?.title }
        XCTAssertEqual(played, ["Track 2", "Track 1", "Track 2", "Track 3"])
        XCTAssertEqual(queueManager.currentIndex, 4)
        XCTAssertFalse(didAdvancePastEnd)
        XCTAssertEqual(coordination.playback.finishQueueCalls, 1)
    }

    func testRepeatOneNavigationThroughATrackQueuedTwiceFollowsEntries() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let tracks = makeQueue(count: 2)
        queueManager.enqueue(tracks: [tracks[0], tracks[1], tracks[0]])
        XCTAssertTrue(queueManager.setCurrentIndex(0))
        queueManager.repeatMode = .one
        let entries = queueManager.tracks.map(\.entryID)

        // Explicit Next escapes repeat-one and reaches the second copy.
        try await coordination.coordinator.playNext()
        try await coordination.coordinator.playNext()
        XCTAssertEqual(queueManager.currentIndex, 2)

        // Completion repeats the copy that is playing, not the first one.
        try await coordination.coordinator.playNextAfterCompletion()
        XCTAssertEqual(queueManager.currentIndex, 2)
        XCTAssertEqual(coordination.playback.playCalls.last?.queueEntry?.entryID, entries[2])

        // Previous steps back from that copy, and Next on it ends the queue.
        try await coordination.coordinator.playPrevious()
        XCTAssertEqual(queueManager.currentIndex, 1)
        try await coordination.coordinator.playNext()
        let didAdvancePastEnd = try await coordination.coordinator.playNext()

        XCTAssertFalse(didAdvancePastEnd)
        XCTAssertEqual(queueManager.currentIndex, 2)
        XCTAssertEqual(coordination.playback.finishQueueCalls, 1)
        XCTAssertEqual(
            coordination.playback.playCalls.compactMap { $0.queueEntry?.entryID },
            [entries[1], entries[2], entries[2], entries[1], entries[2]]
        )
    }

    func testShuffledNavigationThroughATrackQueuedTwiceVisitsEveryEntryOnce() async throws {
        let queueManager = AudioQueueManager(
            queueStatePersister: CoordinatorTestPersister(),
            randomNumberGenerator: QueueSeededRandomNumberGenerator(seed: 21)
        )
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let tracks = makeQueue(count: 3)
        queueManager.enqueue(tracks: [tracks[0], tracks[1], tracks[2], tracks[1]])
        XCTAssertTrue(queueManager.setCurrentIndex(0))
        queueManager.shuffleMode = .random
        let traversal = queueManager.tracks.map(\.entryID)
        let start = try XCTUnwrap(queueManager.currentIndex)

        var visited: [UUID] = []
        for _ in traversal.indices {
            guard try await coordination.coordinator.playNext() else { break }
            visited.append(try XCTUnwrap(queueManager.currentTrack?.entryID))
        }

        XCTAssertEqual(visited, Array(traversal[(start + 1)...]))
        XCTAssertEqual(coordination.playback.finishQueueCalls, 1)

        // Turning shuffle off keeps the copy that ended the walk current.
        let last = try XCTUnwrap(queueManager.currentTrack?.entryID)
        queueManager.shuffleMode = .off
        XCTAssertEqual(queueManager.currentTrack?.entryID, last)
    }

    func testJumpToTheLaterCopyOfATrackSelectsThatEntry() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let tracks = makeQueue(count: 3)
        queueManager.enqueue(tracks: tracks + [tracks[1]])
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        let laterCopy = queueManager.tracks[3]

        try await coordination.coordinator.jumpToTrack(laterCopy)

        XCTAssertEqual(queueManager.currentIndex, 3)
        XCTAssertEqual(queueManager.currentTrack?.entryID, laterCopy.entryID)
    }

    func testQueueNavigationPresentsTheEntrySourceFormatAndFavorite() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        var tracks = makeQueue(count: 2)
        tracks[1].sampleRate = 96_000
        tracks[1].bitDepth = 24
        tracks[1].channels = 2
        tracks[1].isLossless = true
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))
        queueManager.setFavorite(true, forTrackID: tracks[1].id)

        try await coordination.coordinator.playNext()

        let displayed = try XCTUnwrap(coordination.playback.playCalls.last?.track)
        XCTAssertEqual(displayed.sampleRate, 96_000)
        XCTAssertEqual(displayed.bitDepth, 24)
        XCTAssertTrue(displayed.isLossless)
        XCTAssertTrue(displayed.isFavorite)
    }

    func testAddToQueueWithNothingSelectedSelectsTheFirstEntryWithoutPlaying() {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let snapshots = QueueCoordinatorSnapshotCounter(queueManager.queueStatePublisher)
        let first = makeLibraryTrack(title: "First")
        let second = makeLibraryTrack(title: "Second")

        coordination.coordinator.enqueue([first, second])

        XCTAssertEqual(queueManager.currentIndex, 0)
        XCTAssertEqual(queueManager.currentTrack?.id, first.id)
        XCTAssertEqual(queueManager.queueState.remainingTracks.map(\.id), [second.id])
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertTrue(coordination.playback.playCalls.isEmpty)
        XCTAssertTrue(coordination.playback.crossfadeCalls.isEmpty)

        coordination.coordinator.enqueue([makeLibraryTrack(title: "Third")])
        XCTAssertEqual(queueManager.currentTrack?.id, first.id)
    }

    func testPlayNextWithNothingSelectedQueuesFirstAndSelectsIt() {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let waiting = makeQueue(count: 1)
        queueManager.enqueue(tracks: waiting)
        XCTAssertNil(queueManager.currentIndex)
        let next = makeLibraryTrack(title: "Next")

        coordination.coordinator.enqueueNext(next)

        XCTAssertEqual(queueManager.tracks.map(\.id), [next.id, waiting[0].id])
        XCTAssertEqual(queueManager.currentTrack?.id, next.id)
        XCTAssertTrue(coordination.playback.playCalls.isEmpty)
    }

    func testQueueingKeepsAnExistingSelection() {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let tracks = makeQueue(count: 2)
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentIndex(1))

        coordination.coordinator.enqueue([makeLibraryTrack(title: "Later")])
        coordination.coordinator.enqueueNext(makeLibraryTrack(title: "Sooner"))

        XCTAssertEqual(queueManager.currentIndex, 1)
        XCTAssertEqual(queueManager.currentTrack?.id, tracks[1].id)
        XCTAssertEqual(queueManager.tracks.map(\.title), ["Track 0", "Track 1", "Sooner", "Later"])
    }

    func testPlayPreviousReportsNoMoveAtQueueStart() async throws {
        let queueManager = AudioQueueManager()
        let coordination = makeCoordinator(
            queueManager: queueManager,
            stateManager: PlaybackStateManager(),
            crossfadeDuration: 0,
        )
        let tracks = makeQueue()
        queueManager.enqueue(tracks: tracks)
        XCTAssertTrue(queueManager.setCurrentTrack(tracks[0]))

        let didMove = try await coordination.coordinator.playPrevious()

        XCTAssertFalse(didMove)
        XCTAssertFalse(coordination.coordinator.hasPlayablePrevious)
        XCTAssertTrue(coordination.playback.playCalls.isEmpty)
    }

    func testSnapshotRoundTripPreservesIdentityAndReplayGain() {
        let id = UUID()
        let track = LegacyTrack(
            id: id,
            title: "Stable",
            artist: "Artist",
            album: "Album",
            url: URL(fileURLWithPath: "/tmp/stable.flac"),
            duration: 120,
            format: .flac,
        )
        var source = track
        source.replayGainTrack = -3
        source.replayGainAlbum = -2

        let snapshot = PlayableTrackSnapshot(audioTrack: source)
        let roundTrip = snapshot.audioTrack

        XCTAssertEqual(snapshot.id, id)
        XCTAssertEqual(roundTrip.id, id)
        XCTAssertEqual(roundTrip.replayGainTrack, -3)
        XCTAssertEqual(roundTrip.replayGainAlbum, -2)
    }

    // MARK: - Helpers

    private func makeCoordinator(
        queueManager: AudioQueueManager,
        stateManager: PlaybackStateManager,
        crossfadeDuration: TimeInterval,
        transitionMode: TransitionMode = .crossfade,
    ) -> (coordinator: QueueCoordinator, playback: MockPlaybackQueueHandler) {
        let playback = MockPlaybackQueueHandler()
        let factory = AudioEngineFactory()
        let monitor = AudioMonitor()
        let configuration = AudioEngineConfiguration.default
            .with(crossfadeDuration: crossfadeDuration)
            .with(transitionMode: transitionMode)
        let engineManager = AudioEngineManager(
            configuration: configuration,
            engineFactory: factory,
            monitor: monitor,
        )

        let coordinator = QueueCoordinator(
            queueManager: queueManager,
            stateManager: stateManager,
            engineManager: engineManager,
            playbackController: playback,
        )

        return (coordinator, playback)
    }

    private func makeLibraryTrack(title: String) -> Track {
        Track(
            url: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("flac"),
            title: title,
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 180
        )
    }

    private func makeQueue(count: Int) -> [AudioTrack] {
        let baseURL = URL(fileURLWithPath: NSTemporaryDirectory())
        return (0 ..< count).map { index in
            LegacyTrack(
                title: "Track \(index)",
                artist: "Artist",
                album: "Album",
                url: baseURL.appendingPathComponent(UUID().uuidString).appendingPathExtension("flac"),
                duration: 180,
                format: .flac,
            )
        }
    }

    private func makeQueue() -> [AudioTrack] {
        let baseURL = URL(fileURLWithPath: NSTemporaryDirectory())
        let first = LegacyTrack(
            title: "First",
            artist: "Artist",
            album: "Album",
            url: baseURL.appendingPathComponent(UUID().uuidString).appendingPathExtension("flac"),
            duration: 180,
            format: .flac,
        )
        let second = LegacyTrack(
            title: "Second",
            artist: "Artist",
            album: "Album",
            url: baseURL.appendingPathComponent(UUID().uuidString).appendingPathExtension("flac"),
            duration: 200,
            format: .flac,
        )
        return [first, second]
    }
}

// MARK: - Test Doubles

@MainActor
private final class CoordinatorTestPersister: QueueStatePersisting {
    func requestSave(_: QueueState) {}
    func save(_: QueueState) async {}
    func load() async -> QueueState? { nil }
    func clear() async {}
    func flush() async {}
}

private final class QueueCoordinatorSnapshotCounter {
    private(set) var count = 0
    private var cancellable: AnyCancellable?

    init(_ publisher: AnyPublisher<QueueState, Never>) {
        cancellable = publisher.sink { [weak self] _ in
            self?.count += 1
        }
    }
}

@MainActor
private final class MockPlaybackQueueHandler: PlaybackQueueHandling {
    struct PlayCall {
        let track: Track
        let queueEntry: AudioTrack?
    }

    struct CrossfadeCall {
        let audioTrack: AudioTrack
        let displayTrack: Track
    }

    private(set) var playCalls: [PlayCall] = []
    private(set) var crossfadeCalls: [CrossfadeCall] = []
    private(set) var stopCalls = 0
    private(set) var finishQueueCalls = 0
    var shouldCrossfadeAtCompletion = true
    var playError: (any Error)?
    var playErrorsByURL: [URL: any Error] = [:]
    var crossfadeError: (any Error)?

    func play(track: Track, queueEntry: AudioTrack?) async throws {
        playCalls.append(PlayCall(track: track, queueEntry: queueEntry))
        if let playError {
            throw playError
        }
        if let url = queueEntry?.url, let error = playErrorsByURL[url] {
            throw error
        }
    }

    func crossfade(to audioTrack: AudioTrack, displayTrack: Track) async throws {
        crossfadeCalls.append(CrossfadeCall(audioTrack: audioTrack, displayTrack: displayTrack))
        if let crossfadeError {
            throw crossfadeError
        }
    }

    func prepareUpcomingTrackForCurrentPlayback() async {
    }

    func stop() async {
        stopCalls += 1
    }

    func finishQueuePlayback() async {
        finishQueueCalls += 1
    }
}
