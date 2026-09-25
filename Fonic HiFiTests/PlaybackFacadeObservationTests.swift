import Combine
import Foundation
import Testing
import UIKit

@testable import Fonic_HiFi

/// Facade invalidation and cadence wiring. The sleep timer runs on a
/// controlled clock; activity changes are delivered through an injected
/// notification center, so no wall-clock timing is involved.
@Suite("Playback Facade Observation Tests")
struct PlaybackFacadeObservationTests {
    @Test("Sleep-timer ticks update the timer without invalidating the facade")
    @MainActor
    func sleepTimerTicksDoNotInvalidateFacade() async throws {
        let clock = ControlledTestClock()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        let timer = SleepTimerManager(clock: clock, now: { now })
        let facade = AudioEngineFacade(
            runtimeMonitoringEnabled: false,
            sleepTimerManager: timer,
            applicationNotificationCenter: NotificationCenter()
        )
        var facadeChanges = 0
        var timerChanges = 0
        let facadeCancellable = facade.objectWillChange.sink { facadeChanges += 1 }
        let timerCancellable = timer.objectWillChange.sink { timerChanges += 1 }

        timer.start(seconds: 60, currentVolume: 1)
        try await clock.waitUntilSleeperCount()
        now.addTimeInterval(1)
        clock.advance(by: .seconds(1))
        try await clock.waitUntilSleeperCount()

        #expect(timer.remainingSeconds == 59)
        #expect(timerChanges > 0)
        #expect(facadeChanges == 0)

        timer.cancel(restoreVolume: false)
        withExtendedLifetime((facadeCancellable, timerCancellable)) {}
    }

    @Test("Application activity and A-B loops select the progress cadence")
    @MainActor
    func activityAndLoopSelectProgressCadence() {
        let notificationCenter = NotificationCenter()
        let facade = AudioEngineFacade(
            runtimeMonitoringEnabled: false,
            applicationNotificationCenter: notificationCenter
        )
        let foreground = PlaybackController.foregroundProgressPollInterval
        let background = PlaybackController.backgroundProgressPollInterval

        notificationCenter.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(facade.progressPollInterval == foreground)

        notificationCenter.post(name: UIApplication.willResignActiveNotification, object: nil)
        #expect(facade.progressPollInterval == background)

        facade.abLoopState = ABLoopState(isEnabled: true, pointA: 1, pointB: 2)
        #expect(facade.progressPollInterval == foreground)

        facade.clearLoop()
        #expect(facade.progressPollInterval == background)

        notificationCenter.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(facade.progressPollInterval == foreground)
    }

    @Test("Shutdown removes the activity observers it owns")
    @MainActor
    func shutdownRemovesActivityObservers() async {
        let notificationCenter = NotificationCenter()
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(notificationCenter: notificationCenter),
            runtimeMonitoringEnabled: false,
            applicationNotificationCenter: notificationCenter
        )
        notificationCenter.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        await facade.shutdown()
        notificationCenter.post(name: UIApplication.willResignActiveNotification, object: nil)

        #expect(facade.progressPollInterval == PlaybackController.foregroundProgressPollInterval)
    }
}
