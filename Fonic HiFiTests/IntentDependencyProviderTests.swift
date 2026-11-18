import AppIntents
import Foundation
import Testing

@testable import Fonic_HiFi

/// Availability semantics for the provider that widget and Live Activity intents use.
/// The system can launch the app in the background only to run an intent, so the
/// provider must work before any view task has initialized the engine.
@Suite("IntentDependencyProvider")
@MainActor
struct IntentDependencyProviderTests {
    @Test("Unconfigured provider fails instead of reporting success")
    func unconfiguredProviderFails() async {
        let provider = IntentDependencyProvider()

        #expect(provider.audioEngine == nil)
        await #expect(throws: PlaybackIntentError.appUnavailable) {
            _ = try await provider.readyAudioEngine()
        }
    }

    @Test("Configured engine is available before initialization and initialized on demand")
    func configuredEngineInitializesOnDemand() async throws {
        let fixture = IntentFacadeFixture()
        let provider = IntentDependencyProvider()
        provider.configure(audioEngine: fixture.facade, widgetCoordinator: nil)

        #expect(provider.audioEngine === fixture.facade)
        #expect(provider.isReady == false)

        let engine = try await provider.readyAudioEngine()

        #expect(engine === fixture.facade)
        #expect(engine.isReady)
        #expect(provider.isReady)
        await fixture.tearDown()
    }

    @Test("Launch preparation runs once, after the engine is ready")
    func launchPreparationRunsOnce() async throws {
        let fixture = IntentFacadeFixture()
        let provider = IntentDependencyProvider()
        let recorder = LaunchPreparationRecorder()
        provider.configure(
            audioEngine: fixture.facade,
            widgetCoordinator: nil,
            launchPreparation: { engine in
                recorder.record(engineWasReady: engine.isReady)
            }
        )

        async let first = provider.readyAudioEngine()
        async let second = provider.readyAudioEngine()
        _ = try await (first, second)
        _ = try await provider.readyAudioEngine()

        #expect(recorder.readiness == [true])
        await fixture.tearDown()
    }

    @Test("Cancelled request does not initialize the engine")
    func cancelledRequestDoesNotInitialize() async {
        let fixture = IntentFacadeFixture()
        let provider = IntentDependencyProvider()
        provider.configure(audioEngine: fixture.facade, widgetCoordinator: nil)

        // Both the test and the task run on the main actor, so the task cannot
        // start before it is cancelled.
        let request = Task { @MainActor in
            try await provider.readyAudioEngine()
        }
        request.cancel()
        let result = await request.result

        #expect(throws: CancellationError.self) { _ = try result.get() }
        #expect(fixture.facade.isReady == false)
        await fixture.tearDown()
    }

    @Test("Provider does not keep the engine alive")
    func providerHoldsEngineWeakly() async {
        let provider = IntentDependencyProvider()
        do {
            let fixture = IntentFacadeFixture()
            provider.configure(audioEngine: fixture.facade, widgetCoordinator: nil)
            #expect(provider.audioEngine != nil)
            fixture.removePersistence()
        }

        #expect(provider.audioEngine == nil)
        await #expect(throws: PlaybackIntentError.appUnavailable) {
            _ = try await provider.readyAudioEngine()
        }
    }
}

/// End-to-end intent behavior through the shared provider on an isolated, empty
/// queue. Serialized because every intent reads `IntentDependencyProvider.shared`.
@Suite("Playback intents", .serialized)
@MainActor
struct IntentPlaybackActionTests {
    @Test("Play/Pause initializes the engine and reports that nothing can play")
    func playPauseWithoutTrack() async {
        let fixture = IntentFacadeFixture()
        IntentDependencyProvider.shared.configure(audioEngine: fixture.facade, widgetCoordinator: nil)
        #expect(fixture.facade.isReady == false)

        await #expect(throws: PlaybackIntentError.nothingToPlay) {
            _ = try await PlayPauseIntent().perform()
        }

        #expect(fixture.facade.isReady)
        await fixture.tearDown()
    }

    @Test("Skip intents on an empty queue report failure instead of succeeding")
    func skipOnEmptyQueue() async {
        let fixture = IntentFacadeFixture()
        IntentDependencyProvider.shared.configure(audioEngine: fixture.facade, widgetCoordinator: nil)

        await #expect(throws: PlaybackIntentError.noNextTrack) {
            _ = try await SkipNextIntent().perform()
        }
        // Previous defers to the facade (previous item or restart), so only the
        // absence of any current item is an intent failure.
        await #expect(throws: PlaybackIntentError.nothingToPlay) {
            _ = try await SkipPreviousIntent().perform()
        }

        #expect(fixture.facade.isReady)
        await fixture.tearDown()
    }

    @Test("Skip Next on the last track under repeat-one reports no next track")
    func skipNextOnLastTrackUnderRepeatOne() async throws {
        let fixture = IntentFacadeFixture()
        IntentDependencyProvider.shared.configure(audioEngine: fixture.facade, widgetCoordinator: nil)
        let queueManager = fixture.facade.queueManager
        let tracks = ["First", "Last"].map { title in
            AudioTrack(
                title: title,
                url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac"),
                duration: 180,
                audioFormat: "FLAC"
            )
        }
        queueManager.replaceQueue(with: tracks, startIndex: 1)
        queueManager.repeatMode = .one
        // Natural completion would repeat the track, so the repeating flag is true.
        #expect(fixture.facade.queueState.hasNext)

        await #expect(throws: PlaybackIntentError.noNextTrack) {
            _ = try await SkipNextIntent().perform()
        }

        #expect(queueManager.currentIndex == 1)
        await fixture.tearDown()
    }

    @Test("Toggle Shuffle initializes the engine, then toggles shuffle")
    func toggleShuffle() async throws {
        let fixture = IntentFacadeFixture()
        IntentDependencyProvider.shared.configure(audioEngine: fixture.facade, widgetCoordinator: nil)

        _ = try await ToggleShuffleIntent().perform()
        #expect(fixture.facade.isReady)
        #expect(fixture.facade.queueState.shuffleMode == .random)

        _ = try await ToggleShuffleIntent().perform()
        #expect(fixture.facade.queueState.shuffleMode == .off)
        await fixture.tearDown()
    }

    @Test("Intents fail when app services were never configured")
    func unavailableServices() async {
        do {
            let fixture = IntentFacadeFixture()
            IntentDependencyProvider.shared.configure(audioEngine: fixture.facade, widgetCoordinator: nil)
            fixture.removePersistence()
        }

        await #expect(throws: PlaybackIntentError.appUnavailable) {
            _ = try await PlayPauseIntent().perform()
        }
    }
}

// MARK: - Fixtures

/// A facade with isolated queue and settings persistence, so the engine restores
/// no queue and never touches the app's stored state.
@MainActor
private struct IntentFacadeFixture {
    let suiteName: String
    let facade: AudioEngineFacade

    init() {
        let suiteName = "IntentDependencyProviderTests.\(UUID().uuidString)"
        self.suiteName = suiteName
        facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(notificationCenter: NotificationCenter()),
            queueManager: AudioQueueManager(queueStateSuiteName: suiteName),
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )
    }

    func tearDown() async {
        await facade.shutdown()
        removePersistence()
    }

    func removePersistence() {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }
}

@MainActor
private final class LaunchPreparationRecorder {
    private(set) var readiness: [Bool] = []

    func record(engineWasReady: Bool) {
        readiness.append(engineWasReady)
    }
}
