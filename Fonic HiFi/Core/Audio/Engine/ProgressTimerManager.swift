//
//  ProgressTimerManager.swift
//  Fonic HiFi
//
//  Created by Claude on 5/29/25.
//

import Foundation

/// Handles periodic playback-time updates on the MainActor without mixing queues.
@MainActor
final class ProgressTimerManager {
    private var task: Task<Void, Never>?
    private var update: (@MainActor () async -> Void)?

    /// Interval of the running poll loop; `nil` while stopped.
    private(set) var pollInterval: TimeInterval?

    var isRunning: Bool {
        task != nil
    }

    deinit {
        task?.cancel()
    }

    func start(pollInterval: TimeInterval = 0.5, update: @escaping @MainActor () async -> Void) {
        task?.cancel()
        self.update = update
        self.pollInterval = pollInterval
        task = Task { @MainActor [pollInterval] in
            let interval = UInt64(pollInterval * 1_000_000_000)

            while !Task.isCancelled {
                await update()
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }

    /// Restarts the running loop at a new cadence with the same update.
    /// No-op while stopped, so a cadence change never revives stopped polling.
    func updatePollInterval(_ newInterval: TimeInterval) {
        guard let update, task != nil, pollInterval != newInterval else { return }
        start(pollInterval: newInterval, update: update)
    }

    func stop() {
        task?.cancel()
        task = nil
        update = nil
        pollInterval = nil
    }
}
