//
//  SkipNextIntent.swift
//  Fonic HiFi
//
//  Created by Claude on 11/26/25.
//

import AppIntents
import Foundation
import OSLog

/// App Intent for skipping to the next track
/// Conforms to AudioPlaybackIntent + LiveActivityIntent so it runs in the app process
struct SkipNextIntent: AudioPlaybackIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Skip to Next Track"
    static let description = IntentDescription("Skip to the next track in the queue.")

    static let openAppWhenRun: Bool = false

    private static let logger = Log.logger(.widget)

    @MainActor
    func perform() async throws -> some IntentResult {
        Self.logger.debug("SkipNextIntent perform() called")

        try await IntentDependencyProvider.shared.performPlaybackAction("SkipNext") { engine in
            // Without a next track the queue coordinator would stop playback.
            // An explicit skip escapes repeat-one, so ask the manual question:
            // on the last track the repeating `hasNext` is still true.
            guard engine.queueState.hasManualNext else {
                Self.logger.info("SkipNextIntent: No next track available")
                throw PlaybackIntentError.noNextTrack
            }

            try await engine.playNext()
            Self.logger.info("SkipNextIntent: Skipped to next track")
        }

        return .result()
    }
}
