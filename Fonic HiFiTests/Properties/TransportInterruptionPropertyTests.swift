import Combine
@testable import Fonic_HiFi
import Foundation
import XCTest

/// Property test for the interruption resume rule (P-PLY-03) through the real `StateCoordinator`,
/// with an owner that applies what the facade applies to the playback state and to the
/// coordinator, so the rule is checked against the state it reads.
private enum InterruptionEvent: CustomStringConvertible {
    case began
    case ended(shouldResume: Bool)
    case remote(RemoteCommand)
    case route(AudioRouteChangeReason)
    /// A user start through the facade (a play, a row tap).
    case userStartedPlayback

    var description: String {
        switch self {
        case .began: "began"
        case let .ended(shouldResume): "ended(shouldResume: \(shouldResume))"
        case let .remote(command): "remote(\(command))"
        case let .route(reason): "route(\(reason))"
        case .userStartedPlayback: "userStartedPlayback"
        }
    }
}

private struct InterruptionInput: CustomStringConvertible {
    var startsPlaying: Bool
    var events: [InterruptionEvent]

    var description: String {
        "starts \(startsPlaying ? "playing" : "paused"): \(events)"
    }
}

private enum InterruptionPhase {
    case playing
    case paused
    case stopped
}

private enum InterruptionSuppression {
    case user
    case route
    case notPlaying
}

/// The rule as an oracle. An interruption arms an automatic resume only when it begins on
/// playing audio that no user pause or route loss has already put on hold. Any user transport
/// command, any route loss and any end that does not recommend resuming disarm it. The end
/// that recommends resuming then resumes exactly once when armed, and does nothing otherwise.
private struct InterruptionResumeModel {
    var phase: InterruptionPhase
    var armed = false
    /// A user pause or stop, or a route loss, keeps interruptions from arming until the user starts.
    var blocked: InterruptionSuppression?
    var suppressedBy: InterruptionSuppression?
    var automaticResumes = 0

    init(startsPlaying: Bool) {
        phase = startsPlaying ? .playing : .paused
    }

    private mutating func disarm(_ cause: InterruptionSuppression) {
        if armed {
            armed = false
            suppressedBy = cause
        }
    }

    mutating func apply(_ event: InterruptionEvent) {
        switch event {
        case .began:
            if armed { return }
            if let blocked {
                suppressedBy = blocked
            } else if phase != .playing {
                suppressedBy = .notPlaying
            } else {
                armed = true
                suppressedBy = nil
                phase = .paused
            }
        case let .ended(shouldResume):
            if shouldResume, armed {
                automaticResumes += 1
                phase = .playing
            }
            armed = false
        case let .remote(command):
            switch command {
            case .pause:
                disarm(.user)
                blocked = .user
                if phase == .playing { phase = .paused }
            case .stop:
                disarm(.user)
                blocked = .user
                phase = .stopped
            case .play, .nextTrack, .previousTrack:
                disarm(.user)
                blocked = nil
                phase = .playing
            case .togglePlayPause:
                disarm(.user)
                if phase == .playing {
                    blocked = .user
                    phase = .paused
                } else {
                    blocked = nil
                    phase = .playing
                }
            case .seek:
                disarm(.user)
            default:
                break
            }
        case let .route(reason):
            if case .oldDeviceUnavailable = reason {
                disarm(.route)
                blocked = .route
                if phase == .playing { phase = .paused }
            }
        case .userStartedPlayback:
            disarm(.user)
            blocked = nil
            phase = .playing
        }
    }
}

@MainActor
final class TransportInterruptionPropertyTests: XCTestCase {
    private static func anyEvent(using generator: inout QueueSeededRandomNumberGenerator) -> InterruptionEvent {
        let events: [InterruptionEvent] = [
            .began, .ended(shouldResume: true), .ended(shouldResume: false),
            .remote(.pause), .remote(.stop), .remote(.play), .remote(.togglePlayPause),
            .remote(.nextTrack), .remote(.previousTrack), .remote(.seek(to: 12)),
            .route(.oldDeviceUnavailable), .route(.newDeviceAvailable), .route(.routeConfigurationChange),
            .userStartedPlayback,
        ]
        return events.pick(using: &generator)
    }

    /// What can arrive between the start of an interruption and its end.
    private static func interference(using generator: inout QueueSeededRandomNumberGenerator) -> InterruptionEvent {
        let events: [InterruptionEvent] = [
            .began,
            .remote(.pause), .remote(.stop), .remote(.play), .remote(.togglePlayPause),
            .remote(.nextTrack), .remote(.previousTrack), .remote(.seek(to: 12)),
            .route(.oldDeviceUnavailable), .route(.newDeviceAvailable), .route(.routeConfigurationChange),
            .userStartedPlayback,
        ]
        return events.pick(using: &generator)
    }

    private static func input(using generator: inout QueueSeededRandomNumberGenerator) -> InterruptionInput {
        var events: [InterruptionEvent] = []
        for _ in 0 ..< Int.random(in: 1 ... 3, using: &generator) {
            events.append(.began)
            for _ in 0 ..< Int.random(in: 0 ... 2, using: &generator) {
                events.append(interference(using: &generator))
            }
            events.append(.ended(shouldResume: Int.random(in: 0 ..< 5, using: &generator) != 0))
            for _ in 0 ..< Int.random(in: 0 ... 2, using: &generator) {
                events.append(anyEvent(using: &generator))
            }
        }
        return InterruptionInput(startsPlaying: Int.random(in: 0 ..< 5, using: &generator) != 0, events: events)
    }

    /// P-PLY-03: after an interruption ends, playback resumes only when the system asked for it and
    /// no user pause, stop, start or seek and no route loss came after the interruption began.
    /// An interruption that began on paused or stopped audio, or while a user pause or route loss
    /// held playback, never resumes; one that began on playing audio resumes exactly once, at the
    /// end that recommends it, and never again at a repeated end.
    func testInterruptionResumesOnlyWhenTheSystemAsksAndNothingCameAfterItBegan() async {
        let rates = PropertyHitRates(
            ["resumed", "cancelledByTheUser", "cancelledByARouteLoss", "beganWithoutPlayback"],
            minimumShare: 0.15,
            relaxed: ["cancelledByARouteLoss": 0.08]
        )
        await forAll(cases: 150, { generator in Self.input(using: &generator) }, { input in
            let harness = Self.makeHarness(startsPlaying: input.startsPlaying)
            var model = InterruptionResumeModel(startsPlaying: input.startsPlaying)
            var sawResume = false
            var sawUser = false
            var sawRoute = false
            var sawNotPlaying = false
            for event in input.events {
                let wasArmed = model.armed
                switch event {
                case .began:
                    await harness.coordinator.handleSessionInterruption(.began)
                case let .ended(shouldResume):
                    await harness.coordinator.handleSessionInterruption(.ended(shouldResume: shouldResume))
                case let .remote(command):
                    await harness.coordinator.handleRemoteCommand(command)
                case let .route(reason):
                    await harness.coordinator.handleRouteChange(
                        AudioRouteChange(reason: reason, previousRoute: "Headphones", currentRoute: "Speaker")
                    )
                case .userStartedPlayback:
                    harness.owner.userStarted()
                }
                model.apply(event)

                try require(
                    harness.owner.interruptionResumes == model.automaticResumes,
                    "\(harness.owner.interruptionResumes) automatic resumes after \(event), the rule allows \(model.automaticResumes)"
                )
                let state = harness.stateManager.currentState
                let matches = switch model.phase {
                case .playing: state.isPlaying
                case .paused: state.isPaused
                case .stopped: state.isIdle
                }
                try require(matches, "the transport is \(state) after \(event), the rule leaves it \(model.phase)")

                if case .ended(shouldResume: true) = event {
                    sawResume = sawResume || wasArmed
                    if !wasArmed {
                        sawUser = sawUser || model.suppressedBy == .user
                        sawRoute = sawRoute || model.suppressedBy == .route
                    }
                }
                if case .began = event, model.suppressedBy == .notPlaying { sawNotPlaying = true }
            }
            rates.beginCase()
            rates.hit("resumed", when: sawResume)
            rates.hit("cancelledByTheUser", when: sawUser)
            rates.hit("cancelledByARouteLoss", when: sawRoute)
            rates.hit("beganWithoutPlayback", when: sawNotPlaying)
        })
        rates.assertReached()
    }

    private static func makeHarness(startsPlaying: Bool) -> InterruptionHarness {
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        stateManager.forceUpdateState(
            startsPlaying ? .playing(currentTime: 10, duration: 120) : .paused(currentTime: 10, duration: 120)
        )
        let monitor = InterruptionMonitorStub()
        let owner = InterruptionOwnerSpy(monitor: monitor, stateManager: stateManager)
        let coordinator = StateCoordinator(
            stateManager: stateManager,
            queueManager: AudioQueueManager(),
            sessionManager: AudioSessionManager(notificationCenter: NotificationCenter()),
            uiStateStore: AudioUIState(),
            facade: owner,
            monitor: monitor
        )
        owner.coordinator = coordinator
        return InterruptionHarness(coordinator: coordinator, owner: owner, stateManager: stateManager)
    }
}

@MainActor
private struct InterruptionHarness {
    let coordinator: StateCoordinator
    let owner: InterruptionOwnerSpy
    let stateManager: PlaybackStateManager
}

/// Applies to the playback state and to the coordinator what the facade applies for each command,
/// so the coordinator reads the state a real transport would be in.
@MainActor
private final class InterruptionOwnerSpy: AudioStateCoordinatorOwner {
    let stateCoordinatorMonitor: any AudioPerformanceMonitoring
    var hasPendingPlaybackStart = false
    var isRuntimeMonitoringEnabled = false
    weak var coordinator: StateCoordinator?
    private let stateManager: PlaybackStateManager
    /// Resumes the coordinator issued for an interruption's end.
    private(set) var interruptionResumes = 0

    init(monitor: any AudioPerformanceMonitoring, stateManager: PlaybackStateManager) {
        stateCoordinatorMonitor = monitor
        self.stateManager = stateManager
    }

    func userStarted() {
        coordinator?.userRequestedPlayback()
        stateManager.forceUpdateState(.playing(currentTime: 10, duration: 120))
    }

    func resume(afterInterruption: Bool) async throws {
        if afterInterruption {
            interruptionResumes += 1
        } else {
            coordinator?.userRequestedPlayback()
        }
        stateManager.forceUpdateState(.playing(currentTime: 10, duration: 120))
    }

    func pause(forInterruption: Bool) async {
        if !forInterruption { coordinator?.requireUserStart() }
        if stateManager.currentState.isPlayingOrStarting {
            stateManager.forceUpdateState(.paused(currentTime: 10, duration: 120))
        }
    }

    func stopFromRemoteCommand() async {
        coordinator?.requireUserStart()
        stateManager.forceUpdateState(.stopped)
    }

    func playNext() async throws {
        coordinator?.userRequestedPlayback()
        stateManager.forceUpdateState(.playing(currentTime: 0, duration: 120))
    }

    func playPrevious() async throws {
        coordinator?.userRequestedPlayback()
        stateManager.forceUpdateState(.playing(currentTime: 0, duration: 120))
    }

    func seek(to _: TimeInterval) async throws {
        coordinator?.cancelInterruptionResume()
    }

    func renegotiateOutput() async {}
    func reportPlaybackControlError(_: Error) {}
    func scheduleDiagnosticsRefresh() {}
}

@MainActor
private final class InterruptionMonitorStub: AudioPerformanceMonitoring {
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
                deviceID: "interruption-property-test",
                name: "Interruption Property Test",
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
