//
//  ToggleShuffleIntent.swift
//  Fonic HiFi
//
//  Created by Claude on 11/26/25.
//

import AppIntents
import Foundation
import OSLog

/// App Intent for toggling shuffle mode
/// Conforms to LiveActivityIntent so it runs in the app process
struct ToggleShuffleIntent: AppIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Toggle Shuffle"
    static let description = IntentDescription("Toggle shuffle mode for the playback queue.")

    static let openAppWhenRun: Bool = false

    private static let logger = Log.logger(.widget)

    @MainActor
    func perform() async throws -> some IntentResult {
        Self.logger.debug("ToggleShuffleIntent perform() called")

        // Initialization restores the persisted queue first, so the toggle applies
        // to the restored queue instead of being overwritten by it.
        try await IntentDependencyProvider.shared.performPlaybackAction("ToggleShuffle") { engine in
            // Any active shuffle mode turns off; off turns on random shuffle.
            let currentMode = engine.queueState.shuffleMode
            let newMode: QueueShuffleMode = currentMode.isActive ? .off : .random

            engine.setShuffleMode(newMode)

            Self.logger.info("ToggleShuffleIntent: Shuffle mode set to \(newMode.isActive ? "on" : "off", privacy: .public)")
        }

        return .result()
    }
}
