@testable import Fonic_HiFi
import Combine
import XCTest

@MainActor
final class SleepTimerManagerTests: XCTestCase {

    func testStartTimerSetsActiveState() async {
        let clock = ControlledTestClock()
        let manager = SleepTimerManager(clock: clock)

        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(manager.remainingSeconds, 0)

        manager.start(seconds: 60, currentVolume: 0.8)

        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.remainingSeconds, 60)
    }

    func testTimerCountsDown() async throws {
        let clock = ControlledTestClock()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        let manager = SleepTimerManager(clock: clock, now: { now })

        manager.start(seconds: 3, currentVolume: 0.8)
        try await clock.waitUntilSleeperCount()

        now.addTimeInterval(1)
        clock.advance(by: .seconds(1))
        try await clock.waitUntilSleeperCount()

        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.remainingSeconds, 2)

        manager.stop()
    }

    func testTimerTriggersOnComplete() async throws {
        let clock = ControlledTestClock()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        let manager = SleepTimerManager(clock: clock, now: { now })
        var didComplete = false
        let (completionEvents, completionContinuation) = AsyncStream<Void>.makeStream()

        manager.onComplete = {
            didComplete = true
            completionContinuation.yield()
            completionContinuation.finish()
        }

        manager.start(seconds: 1, currentVolume: 0.8)
        try await clock.waitUntilSleeperCount()

        now.addTimeInterval(1)
        clock.advance(by: .seconds(1))
        for await _ in completionEvents {
            break
        }

        XCTAssertTrue(didComplete, "onComplete should have been called")
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(manager.remainingSeconds, 0)

        // Finish the post-completion volume-restoration sleep before teardown.
        try await clock.waitUntilSleeperCount()
        clock.advance(by: .milliseconds(500))
    }

    func testFadeOutCallsVolumeCallback() async throws {
        let clock = ControlledTestClock()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        let manager = SleepTimerManager(clock: clock, now: { now })
        var volumeChanges: [Float] = []

        manager.onVolumeChange = { volume in
            volumeChanges.append(volume)
        }
        manager.fadeOutDuration = 2  // 2 second fade

        manager.start(seconds: 3, currentVolume: 0.4)
        try await clock.waitUntilSleeperCount()

        now.addTimeInterval(1)
        clock.advance(by: .seconds(1))
        try await clock.waitUntilSleeperCount()

        now.addTimeInterval(1)
        clock.advance(by: .seconds(1))
        try await clock.waitUntilSleeperCount()

        XCTAssertEqual(volumeChanges, [0.4, 0.2])

        manager.stop()
        XCTAssertEqual(volumeChanges, [0.4, 0.2, 0.4])
    }

    func testElapsedBackgroundTimeIsReflectedOnNextTick() async throws {
        let clock = ControlledTestClock()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        let manager = SleepTimerManager(clock: clock, now: { now })
        var volumeChanges: [Float] = []
        manager.onVolumeChange = { volumeChanges.append($0) }
        manager.fadeOutDuration = 10

        manager.start(seconds: 60, currentVolume: 0.4)
        try await clock.waitUntilSleeperCount()

        now.addTimeInterval(55)
        clock.advance(by: .seconds(1))
        try await clock.waitUntilSleeperCount()

        XCTAssertEqual(manager.remainingSeconds, 5)
        XCTAssertEqual(volumeChanges, [0.2])

        manager.stop()
    }

    func testExpiryWhileNothingPlaysLapsesWithoutPausingOrFading() async throws {
        let clock = ControlledTestClock()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        let manager = SleepTimerManager(clock: clock, now: { now })
        var isPlaying = true
        manager.isPlaybackActive = { isPlaying }
        var didComplete = false
        var volumeChanges: [Float] = []
        manager.onComplete = { didComplete = true }
        manager.onVolumeChange = { volumeChanges.append($0) }
        manager.fadeOutDuration = 2

        manager.start(seconds: 3, currentVolume: 0.4)
        try await clock.waitUntilSleeperCount()
        now.addTimeInterval(1)
        clock.advance(by: .seconds(1))
        try await clock.waitUntilSleeperCount()
        XCTAssertEqual(volumeChanges, [0.4])

        // Paused before the fade ends, and still paused at expiry.
        isPlaying = false
        now.addTimeInterval(1)
        clock.advance(by: .seconds(1))
        try await clock.waitUntilSleeperCount()
        now.addTimeInterval(1)
        clock.advance(by: .seconds(1))
        await waitUntil { !manager.isActive }

        XCTAssertFalse(didComplete, "nothing was playing, so nothing is paused")
        XCTAssertEqual(volumeChanges, [0.4, 0.4], "no fade step while paused; the lowered volume is put back")
        XCTAssertEqual(manager.remainingSeconds, 0)
    }

    func testExpiryNoticedLongAfterTheDeadlineLapsesEvenIfPlaybackResumed() async throws {
        let clock = ControlledTestClock()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        let manager = SleepTimerManager(clock: clock, now: { now })
        // A Lock Screen Play that woke the app has already resumed playback.
        manager.isPlaybackActive = { true }
        var didComplete = false
        var volumeChanges: [Float] = []
        manager.onComplete = { didComplete = true }
        manager.onVolumeChange = { volumeChanges.append($0) }
        manager.fadeOutDuration = 10

        manager.start(seconds: 60, currentVolume: 0.8)
        try await clock.waitUntilSleeperCount()
        // The app was suspended through the deadline.
        now.addTimeInterval(600)
        clock.advance(by: .seconds(1))
        await waitUntil { !manager.isActive }

        XCTAssertFalse(didComplete, "a stale expiry must not pause the resumed playback")
        XCTAssertEqual(volumeChanges, [])
    }

    func testExpiryWhilePlayingFadesToSilenceThenPauses() async throws {
        let clock = ControlledTestClock()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        let manager = SleepTimerManager(clock: clock, now: { now })
        manager.isPlaybackActive = { true }
        var volumeChanges: [Float] = []
        var volumesAtCompletion: [Float] = []
        manager.onVolumeChange = { volumeChanges.append($0) }
        manager.onComplete = { volumesAtCompletion = volumeChanges }
        manager.fadeOutDuration = 2

        manager.start(seconds: 2, currentVolume: 0.4)
        for _ in 0 ..< 2 {
            try await clock.waitUntilSleeperCount()
            now.addTimeInterval(1)
            clock.advance(by: .seconds(1))
        }
        await waitUntil { !manager.isActive }

        XCTAssertEqual(volumesAtCompletion, [0.2, 0], "the fade reaches silence before the pause")
        try await clock.waitUntilSleeperCount()
        clock.advance(by: .milliseconds(500))
        await waitUntil { volumeChanges.count == 3 }
        XCTAssertEqual(volumeChanges, [0.2, 0, 0.4], "the volume returns for the next play")
    }

    func testFacadeCountsATransportAboutToPlayAsActive() throws {
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        let manager = SleepTimerManager()
        let facade = AudioEngineFacade(
            stateManager: stateManager,
            runtimeMonitoringEnabled: false,
            sleepTimerManager: manager
        )
        let isPlaybackActive = try XCTUnwrap(manager.isPlaybackActive)
        let expectations: [(PlaybackState, Bool)] = [
            (.playing(currentTime: 5, duration: 120), true),
            (.loading(), true),
            (.seeking(targetTime: 30, currentTime: 5), true),
            (.buffering(progress: 0.5, currentTime: 5), true),
            (.paused(currentTime: 5, duration: 120), false),
            (.stopped, false),
            (.idle, false),
            (.error(.playbackFailed(reason: "test"), lastKnownTime: 5), false),
        ]
        for (state, expected) in expectations {
            stateManager.forceUpdateState(state)
            XCTAssertEqual(isPlaybackActive(), expected, "\(state)")
        }
        withExtendedLifetime(facade) {}
    }

    func testFacadeStartsTheTimerWithoutALoadedEngine() async {
        let manager = SleepTimerManager()
        let facade = AudioEngineFacade(
            runtimeMonitoringEnabled: false,
            sleepTimerManager: manager
        )

        let started = await facade.startSleepTimer(seconds: 60, fadeOutDuration: 5)

        XCTAssertTrue(started)
        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.fadeOutDuration, 5)
        manager.cancel(restoreVolume: false)
    }

    private func waitUntil(_ predicate: () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !predicate(), clock.now < deadline { await Task.yield() }
        XCTAssertTrue(predicate(), "Expected sleep timer state before deadline")
    }

    func testFacadeOwnsInjectedTimerAcrossPresentations() {
        let manager = SleepTimerManager()
        let facade = AudioEngineFacade(
            runtimeMonitoringEnabled: false,
            sleepTimerManager: manager
        )

        let firstPresentation = facade.sleepTimerManager
        firstPresentation.start(seconds: 60, currentVolume: 0.8)
        let reopenedPresentation = facade.sleepTimerManager

        XCTAssertTrue(firstPresentation === reopenedPresentation)
        XCTAssertTrue(reopenedPresentation.isActive)

        reopenedPresentation.cancel(restoreVolume: false)
    }
}
