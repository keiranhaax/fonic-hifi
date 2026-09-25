//
//  IntentDependencyProvider.swift
//  Fonic HiFi
//
//  Created by Claude on 11/26/25.
//

import Foundation
import OSLog

/// Provides access to app services for App Intents
/// App Intents with LiveActivityIntent run in the app process, so they can access
/// the live AudioEngineFacade instance directly via this provider.
///
/// The app configures the provider from `FonicHiFiApp.init`, before any scene
/// exists, because the system can launch the app in the background solely to run
/// an intent. Intents then initialize the engine themselves through
/// `readyAudioEngine()`; initialization is idempotent and joins an in-flight
/// launch initialization.
@MainActor
public final class IntentDependencyProvider {
    /// Restores the paused launch surface (for example the last listened track)
    /// once the engine is ready, when queue persistence had nothing to restore.
    public typealias LaunchPreparation = @MainActor @Sendable (AudioEngineFacade) async -> Void

    // MARK: - Singleton

    public static let shared = IntentDependencyProvider()

    // MARK: - Dependencies

    private weak var _audioEngine: AudioEngineFacade?
    private weak var _widgetCoordinator: WidgetDataCoordinator?
    private var launchPreparation: LaunchPreparation?
    private var launchPreparationTask: Task<Void, Never>?

    private let logger = Log.logger(.widget)

    // MARK: - Initialization

    /// Use `shared` in the app; separate instances exist for tests.
    init() {}

    // MARK: - Configuration

    /// Configure the provider with app services. Call this during app initialization.
    public func configure(
        audioEngine: AudioEngineFacade,
        widgetCoordinator: WidgetDataCoordinator?,
        launchPreparation: LaunchPreparation? = nil
    ) {
        _audioEngine = audioEngine
        _widgetCoordinator = widgetCoordinator
        self.launchPreparation = launchPreparation
        launchPreparationTask = nil
        logger.info("IntentDependencyProvider configured")
    }

    // MARK: - Access

    /// The configured engine, whether or not it has finished initializing.
    /// Intents should act through `readyAudioEngine()` instead.
    public var audioEngine: AudioEngineFacade? {
        _audioEngine
    }

    /// Returns the WidgetDataCoordinator if available
    public var widgetCoordinator: WidgetDataCoordinator? {
        _widgetCoordinator
    }

    /// Check if the provider is configured and ready
    public var isReady: Bool {
        _audioEngine?.isReady ?? false
    }

    /// Returns the configured engine once it is initialized and the one-time
    /// launch restoration has run. Throws `PlaybackIntentError` when app services
    /// are unavailable, and rethrows cancellation.
    func readyAudioEngine() async throws -> AudioEngineFacade {
        try Task.checkCancellation()
        guard let engine = _audioEngine else {
            logger.warning("Intent requested playback before app services were configured")
            throw PlaybackIntentError.appUnavailable
        }

        do {
            try await engine.initialize()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Audio engine initialization for intent failed: \(error.localizedDescription, privacy: .private)")
            throw PlaybackIntentError.engineUnavailable
        }
        guard engine.isReady else {
            logger.warning("Audio engine was not ready after initialization for intent")
            throw PlaybackIntentError.engineUnavailable
        }

        await prepareLaunchSurfaceOnce(for: engine)
        try Task.checkCancellation()
        return engine
    }

    /// Runs a playback action for an intent on the ready engine. Unexpected
    /// failures are reported the same way in-app controls report them, then
    /// surfaced as `PlaybackIntentError.playbackFailed`. Widget state is
    /// republished whether or not the action succeeded.
    func performPlaybackAction(
        _ actionName: String,
        _ action: @MainActor (AudioEngineFacade) async throws -> Void
    ) async throws {
        let engine = try await readyAudioEngine()

        do {
            try await action(engine)
        } catch {
            await _widgetCoordinator?.syncCurrentState()
            if error is CancellationError || error is PlaybackIntentError {
                throw error
            }
            logger.error(
                "\(actionName, privacy: .public) intent failed: \(error.localizedDescription, privacy: .private)"
            )
            engine.reportPlaybackControlError(error)
            throw PlaybackIntentError.playbackFailed
        }

        await _widgetCoordinator?.syncCurrentState()
    }

    // MARK: - Launch Preparation

    private func prepareLaunchSurfaceOnce(for engine: AudioEngineFacade) async {
        if let launchPreparationTask {
            await launchPreparationTask.value
            return
        }
        guard let launchPreparation else { return }

        let task = Task { @MainActor in
            await launchPreparation(engine)
        }
        launchPreparationTask = task
        await task.value
    }
}
