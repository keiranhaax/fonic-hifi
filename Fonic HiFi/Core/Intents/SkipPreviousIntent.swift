//
//  SkipPreviousIntent.swift
//  Fonic HiFi
//
//  Created by Claude on 11/26/25.
//

import AppIntents
import Foundation
import OSLog

/// App Intent for skipping to the previous track
/// Conforms to AudioPlaybackIntent + LiveActivityIntent so it runs in the app process
struct SkipPreviousIntent: AudioPlaybackIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Skip to Previous Track"
    static let description = IntentDescription("Skip to the previous track in the queue.")

    static let openAppWhenRun: Bool = false

    private static let logger = Log.logger(.widget)

    @MainActor
    func perform() async throws -> some IntentResult {
        Self.logger.debug("SkipPreviousIntent perform() called")

        try await IntentDependencyProvider.shared.performPlaybackAction("SkipPrevious") { engine in
            // The facade decides between the previous item and restarting the
            // current track, exactly as in-app and lock-screen Previous do. It
            // does nothing without any current item, so report that instead.
            guard engine.currentTrack != nil || engine.queueState.currentTrack != nil else {
                Self.logger.info("SkipPreviousIntent: No current track")
                throw PlaybackIntentError.nothingToPlay
            }

            do {
                try await engine.playPrevious()
            } catch AudioError.queueEmpty {
                throw PlaybackIntentError.nothingToPlay
            }
            Self.logger.info("SkipPreviousIntent: Moved to previous track or restarted current track")
        }

        return .result()
    }
}
