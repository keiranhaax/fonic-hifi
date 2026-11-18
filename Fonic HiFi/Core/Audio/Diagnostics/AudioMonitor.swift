//
//  AudioMonitor.swift
//  Fonic HiFi
//
//  Created by Claude on 5/27/25.
//

import Combine
import Foundation
import OSLog

/// Runtime diagnostics owner for the audio stack: it tells the attached
/// engine whether render-path measurement is active, reports the engine's
/// available metrics, and keeps the session's playback-health timeline.
///
/// Nothing samples the host (CPU, network, battery) or polls on a timer.
@MainActor
public final class AudioMonitor: AudioPerformanceMonitoring, PlaybackHealthEventLogging {
    private var currentEngine: AudioEngineService?
    private let playbackHealthEventLog = PlaybackHealthEventLog()
    private let engineHooks: any AudioMonitorEngineHooking
    private let logger = Log.logger(.diagnosticsMonitor)

    /// The app's composition root passes its performance monitor, which
    /// records launch and search timing; runtime monitoring records nothing
    /// into it, so the argument is not retained.
    public convenience init(performanceMonitor _: PerformanceMonitor? = nil) {
        self.init(engineHookController: nil)
    }

    init(engineHookController: (any AudioMonitorEngineHooking)?) {
        engineHooks = engineHookController ?? AudioMonitorEngineHooks()
    }

    // MARK: - Monitoring Control

    /// Nothing polls, so the interval has no effect; monitoring only turns
    /// the engine's render-path measurement on.
    public func startMonitoring(updateInterval _: TimeInterval = 1.0) async {
        logger.info("Starting runtime monitoring")
        engineHooks.startMonitoring()
    }

    public func stopMonitoring() async {
        engineHooks.stopMonitoring()
    }

    /// Nothing polls, so there is no interval to change.
    public func updateMonitoringInterval(_: TimeInterval) async {}

    // MARK: - Metrics Retrieval

    /// The attached engine's measured metrics, or `.empty` (marked
    /// unavailable) when there is no engine or it measures nothing.
    public func getCurrentMetrics() async -> AudioMetrics {
        await currentEngine?.availableMetrics() ?? .empty
    }

    // MARK: - Engine Integration

    public func attachToEngine(_ engine: AudioEngineService) async {
        logger.info("Attaching to audio engine: \(type(of: engine), privacy: .public)")
        currentEngine = engine
        engineHooks.setEngine(engine)
    }

    public func detachFromEngine() async {
        logger.info("Detaching from current audio engine")
        engineHooks.setEngine(nil)
        currentEngine = nil
    }
}

// MARK: - PlaybackHealthEventLogging

extension AudioMonitor {
    public var playbackHealthEvents: [PlaybackHealthEvent] {
        playbackHealthEventLog.events
    }

    public var playbackHealthEventsPublisher: AnyPublisher<[PlaybackHealthEvent], Never> {
        playbackHealthEventLog.eventsPublisher
    }

    public func recordPlaybackHealthEvent(_ kind: PlaybackHealthEvent.Kind, detail: String?) {
        playbackHealthEventLog.record(kind, detail: detail)
    }
}
