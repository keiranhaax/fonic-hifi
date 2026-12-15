import Combine
@testable import Fonic_HiFi
import Foundation
import Testing

@Suite("State Coordinator Interruption and Route Safety")
struct StateCoordinatorInterruptionTests {
    @Test(
        "Interruption resumes only when playback was active and the system permits it",
        arguments: [
            (PlaybackState.playing(currentTime: 10, duration: 120), true, 1, 1),
            (PlaybackState.playing(currentTime: 10, duration: 120), false, 1, 0),
            (PlaybackState.paused(currentTime: 10, duration: 120), true, 0, 0),
            (PlaybackState.paused(currentTime: 10, duration: 120), false, 0, 0),
        ]
    )
    @MainActor
    func interruptionIntentMatrix(
        initialState: PlaybackState,
        systemShouldResume: Bool,
        expectedPauseCount: Int,
        expectedResumeCount: Int
    ) async {
        let harness = makeHarness(initialState: initialState)

        await harness.coordinator.handleSessionInterruption(.began)
        await harness.coordinator.handleSessionInterruption(
            .ended(shouldResume: systemShouldResume)
        )

        #expect(harness.owner.pauseCallCount == expectedPauseCount)
        #expect(harness.owner.resumeCallCount == expectedResumeCount)
    }

    @Test("A resumption recommendation waits for the interruption pause to finish")
    @MainActor
    func earlyRecommendationWaitsForPause() async {
        let harness = makeHarness(initialState: .playing(currentTime: 10, duration: 120))
        harness.owner.duringPause = { [weak coordinator = harness.coordinator] in
            await coordinator?.handleSessionInterruption(.ended(shouldResume: true))
        }

        await harness.coordinator.handleSessionInterruption(.began)

        #expect(!harness.owner.resumedDuringPause)
        #expect(harness.owner.resumeCallCount == 1)
    }

    @Test("A remote Pause or Stop overrides a later system recommendation")
    @MainActor
    func explicitPauseOrStopCancelsResume() async {
        for command in [RemoteCommand.pause, .stop] {
            let harness = makeHarness(initialState: .playing(currentTime: 10, duration: 120))
            await harness.coordinator.handleSessionInterruption(.began)
            await harness.coordinator.handleRemoteCommand(command)
            await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
            #expect(harness.owner.resumeCallCount == 0)
        }
    }

    @Test("An automatic priority denial waits for a fresh recommendation and retries at most once")
    @MainActor
    func priorityDenialRequiresFreshRecommendation() async {
        let harness = makeHarness(initialState: .playing(currentTime: 30, duration: 180))
        harness.owner.resumeError = .sessionPriorityDenied(code: 560557684)
        await harness.coordinator.handleSessionInterruption(.began)
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        #expect(harness.owner.resumeCallCount == 1)
        #expect(harness.owner.reportedErrors.isEmpty)

        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        #expect(harness.owner.resumeCallCount == 2)
        #expect(harness.owner.reportedErrors.count == 1)
    }

    @Test("A new recommendation can recover after competing audio gives up priority")
    @MainActor
    func laterPermissionCanResumeOnce() async {
        let harness = makeHarness(initialState: .playing(currentTime: 30, duration: 180))
        harness.owner.resumeError = .sessionPriorityDenied(code: 560557684)
        await harness.coordinator.handleSessionInterruption(.began)
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        harness.owner.resumeError = nil
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        #expect(harness.owner.resumeCallCount == 2)
        #expect(harness.owner.reportedErrors.isEmpty)
    }

    @Test("A remote Play denial and a non-priority failure both reach the listener")
    @MainActor
    func explicitAndUnexpectedFailuresStayVisible() async {
        let harness = makeHarness(initialState: .playing(currentTime: 30, duration: 180))
        harness.owner.resumeError = .sessionConfigurationFailed(reason: "configuration")
        await harness.coordinator.handleSessionInterruption(.began)
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        harness.owner.resumeError = .sessionPriorityDenied(code: 560557684)
        await harness.coordinator.handleRemoteCommand(.play)
        #expect(harness.owner.reportedErrors == [
            .sessionConfigurationFailed(reason: "configuration"), .sessionPriorityDenied(code: 560557684)
        ])
    }

    @Test("Route loss while pause is pending revokes an early recommendation")
    @MainActor
    func routeLossDuringPauseWins() async {
        let harness = makeHarness(initialState: .playing(currentTime: 30, duration: 180))
        harness.owner.duringPause = { [weak coordinator = harness.coordinator] in
            await coordinator?.handleSessionInterruption(.ended(shouldResume: true))
            await coordinator?.handleRouteChange(AudioRouteChange(
                reason: .oldDeviceUnavailable, previousRoute: "Headphones", currentRoute: "Speaker"
            ))
        }
        await harness.coordinator.handleSessionInterruption(.began)
        #expect(harness.owner.resumeCallCount == 0)
    }

    @Test("An unplug cannot arm resume while its pause is still settling")
    @MainActor
    func unplugBeforeInterruptionDoesNotResumeOnSpeaker() async {
        let harness = makeHarness(initialState: .playing(currentTime: 30, duration: 180))
        harness.owner.duringPause = { [weak coordinator = harness.coordinator] in
            await coordinator?.handleSessionInterruption(.began)
        }
        await harness.coordinator.handleRouteChange(AudioRouteChange(
            reason: .oldDeviceUnavailable, previousRoute: "Headphones", currentRoute: "Speaker"
        ))
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        #expect(harness.owner.pauseCallCount == 1)
        #expect(harness.owner.resumeCallCount == 0)
        harness.coordinator.userRequestedPlayback()
        await harness.coordinator.handleSessionInterruption(.began)
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        #expect(harness.owner.resumeCallCount == 1)
    }

    @Test("A negative recommendation during activation stops the automatic start")
    @MainActor
    func permissionRevokedDuringActivation() async {
        let harness = makeHarness(initialState: .playing(currentTime: 30, duration: 180))
        harness.owner.duringResume = { [weak coordinator = harness.coordinator] in
            await coordinator?.handleSessionInterruption(.ended(shouldResume: false))
        }
        await harness.coordinator.handleSessionInterruption(.began)
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        #expect(harness.owner.resumeCallCount == 1)
        #expect(harness.owner.pauseCallCount == 2)
    }

    @Test("A new interruption discards a denied resume from the prior interruption")
    @MainActor
    func newInterruptionAfterDenialDoesNotRevivePlayback() async {
        let harness = makeHarness(initialState: .playing(currentTime: 30, duration: 180))
        harness.owner.resumeError = .sessionPriorityDenied(code: 560557684)
        await harness.coordinator.handleSessionInterruption(.began)
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        await harness.coordinator.handleSessionInterruption(.began)
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
        #expect(harness.owner.resumeCallCount == 1)
    }

    @Test("A second recommendation during activation only retries a priority denial")
    @MainActor
    func recommendationDuringActivation() async {
        for isDenied in [false, true] {
            let harness = makeHarness(initialState: .playing(currentTime: 30, duration: 180))
            harness.owner.resumeError = isDenied ? .sessionPriorityDenied(code: 560557684) : nil
            harness.owner.duringResume = { [weak coordinator = harness.coordinator] in
                await coordinator?.handleSessionInterruption(.ended(shouldResume: true))
            }
            await harness.coordinator.handleSessionInterruption(.began)
            await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))
            #expect(harness.owner.resumeCallCount == (isDenied ? 2 : 1))
            #expect(harness.owner.reportedErrors.count == (isDenied ? 1 : 0))
        }
    }

    @Test("Unplug cancels a pending start even when the last published state is paused")
    @MainActor
    func unplugDuringPendingStart() async {
        let harness = makeHarness(initialState: .paused(currentTime: 30, duration: 180))
        harness.owner.hasPendingPlaybackStart = true
        await harness.coordinator.handleRouteChange(AudioRouteChange(
            reason: .oldDeviceUnavailable, previousRoute: "Headphones", currentRoute: "Speaker"
        ))
        #expect(harness.owner.pauseCallCount == 1)
    }

    @Test("Route loss pauses active playback and cancels interruption resume intent")
    @MainActor
    func routeLossPausesActivePlayback() async {
        let harness = makeHarness(
            initialState: .playing(currentTime: 30, duration: 180)
        )

        await harness.coordinator.handleSessionInterruption(.began)
        await harness.coordinator.handleRouteChange(
            AudioRouteChange(
                reason: .oldDeviceUnavailable,
                previousRoute: "Headphones",
                currentRoute: "Speaker"
            )
        )
        await harness.coordinator.handleSessionInterruption(.ended(shouldResume: true))

        #expect(harness.owner.pauseCallCount == 2)
        #expect(harness.owner.resumeCallCount == 0)
    }

    @Test("Route loss does not issue a redundant pause while already paused")
    @MainActor
    func routeLossDoesNotPauseInactivePlayback() async {
        let harness = makeHarness(
            initialState: .paused(currentTime: 30, duration: 180)
        )

        await harness.coordinator.handleRouteChange(
            AudioRouteChange(
                reason: .oldDeviceUnavailable,
                previousRoute: "Headphones",
                currentRoute: "Speaker"
            )
        )

        #expect(harness.owner.pauseCallCount == 0)
    }

    @MainActor
    private func makeHarness(initialState: PlaybackState) -> Harness {
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        stateManager.forceUpdateState(initialState)
        let queueManager = AudioQueueManager()
        let monitor = StateCoordinatorMonitorStub()
        let owner = StateCoordinatorOwnerSpy(monitor: monitor)
        let coordinator = StateCoordinator(
            stateManager: stateManager,
            queueManager: queueManager,
            sessionManager: AudioSessionManager(
                notificationCenter: NotificationCenter()
            ),
            uiStateStore: AudioUIState(),
            facade: owner,
            monitor: monitor
        )
        return Harness(coordinator: coordinator, owner: owner)
    }
}

@MainActor
private struct Harness {
    let coordinator: StateCoordinator
    let owner: StateCoordinatorOwnerSpy
}

@MainActor
private final class StateCoordinatorOwnerSpy: AudioStateCoordinatorOwner {
    let stateCoordinatorMonitor: any AudioPerformanceMonitoring
    var hasPendingPlaybackStart = false
    var isRuntimeMonitoringEnabled = false
    private(set) var resumeCallCount = 0
    private(set) var pauseCallCount = 0
    var resumeError: AudioError?
    private(set) var reportedErrors: [AudioError] = []
    var duringPause: (@MainActor () async -> Void)?
    var duringResume: (@MainActor () async -> Void)?
    private var isPausing = false
    private(set) var resumedDuringPause = false

    init(monitor: any AudioPerformanceMonitoring) {
        stateCoordinatorMonitor = monitor
    }

    func resume(afterInterruption _: Bool) async throws {
        resumeCallCount += 1
        if isPausing { resumedDuringPause = true }
        let callback = duringResume
        duringResume = nil
        await callback?()
        if let resumeError { throw resumeError }
    }

    func pause(forInterruption _: Bool) async {
        pauseCallCount += 1
        isPausing = true
        let callback = duringPause
        duringPause = nil
        await callback?()
        isPausing = false
    }

    func stopFromRemoteCommand() async {}
    func playNext() async throws {}
    func playPrevious() async throws {}
    func seek(to _: TimeInterval) async throws {}
    func renegotiateOutput() async {}
    func reportPlaybackControlError(_ error: Error) {
        if let error = error as? AudioError { reportedErrors.append(error) }
    }
    func scheduleDiagnosticsRefresh() {}
}

@MainActor
private final class StateCoordinatorMonitorStub: AudioPerformanceMonitoring {
    var metricsPublisher: AnyPublisher<AudioMetrics, Never> {
        Empty(completeImmediately: false).eraseToAnyPublisher()
    }

    var isMonitoring: Bool {
        get async { false }
    }

    var currentEngine: AudioEngineService? {
        get async { nil }
    }

    var isProfiling: Bool {
        get async { false }
    }

    func startMonitoring(updateInterval _: TimeInterval) async {}
    func stopMonitoring() async {}
    func updateMonitoringInterval(_: TimeInterval) async {}
    func getCurrentMetrics() async -> AudioMetrics {
        .empty
    }

    func getSystemAudioMetrics() async -> SystemAudioMetrics {
        SystemAudioMetrics(
            systemAudioCPU: 0,
            activeAudioSessions: 0,
            systemAudioMemory: 0,
            deviceInfo: AudioDeviceInfo(
                deviceID: "state-coordinator-test",
                name: "State Coordinator Test",
                sampleRate: 44100,
                bitDepth: 16,
                channels: 2,
                bufferSize: 512,
                latency: 0
            ),
            interruptionCount: 0,
            audioUnitLoad: 0
        )
    }

    func attachToEngine(_: AudioEngineService) async {}
    func detachFromEngine() async {}
    func startProfiling(duration _: TimeInterval?) async {}
    func stopProfiling() async {}
}
