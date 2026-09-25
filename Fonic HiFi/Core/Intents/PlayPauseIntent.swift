//
//  PlayPauseIntent.swift
//  Fonic HiFi
//
//  Created by Claude on 11/26/25.
//

import AppIntents
import Foundation
import OSLog

/// App Intent for toggling playback state
/// Conforms to AudioPlaybackIntent + LiveActivityIntent so it runs in the app process
/// and can directly access AudioEngineFacade [Verified-Apple]
struct PlayPauseIntent: AudioPlaybackIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Play or Pause"
    static let description = IntentDescription("Toggle playback of the current track.")

    static let openAppWhenRun: Bool = false

    private static let logger = Log.logger(.widget)

    @MainActor
    func perform() async throws -> some IntentResult {
        Self.logger.debug("PlayPauseIntent perform() called")

        // The provider initializes the engine first; a background launch for this
        // intent may run before any scene or view task exists.
        try await IntentDependencyProvider.shared.performPlaybackAction("PlayPause") { engine in
            if engine.isPlaying {
                await engine.pause()
                Self.logger.info("PlayPauseIntent: Paused playback")
                return
            }

            guard engine.currentTrack != nil || engine.queueState.currentTrack != nil else {
                Self.logger.info("PlayPauseIntent: No current track to resume")
                throw PlaybackIntentError.nothingToPlay
            }
            do {
                try await engine.resume()
            } catch AudioError.queueEmpty {
                throw PlaybackIntentError.nothingToPlay
            }
            Self.logger.info("PlayPauseIntent: Resumed playback")
        }

        return .result()
    }
}
