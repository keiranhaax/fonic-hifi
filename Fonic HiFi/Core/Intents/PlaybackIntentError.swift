//
//  PlaybackIntentError.swift
//  Fonic HiFi
//

import AppIntents
import Foundation

/// Failures reported to Shortcuts, Siri, widgets, and Live Activities when a
/// playback intent could not complete its action. Throwing, rather than returning
/// an empty result, keeps an intent from implying that playback changed.
enum PlaybackIntentError: Error, Equatable, CustomLocalizedStringResourceConvertible {
    /// App services were never configured or have been released.
    case appUnavailable
    /// The audio engine could not be initialized.
    case engineUnavailable
    /// There is no current track to resume or restart.
    case nothingToPlay
    /// The queue has no next track to skip to.
    case noNextTrack
    /// The playback command failed after the engine was ready.
    case playbackFailed

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .appUnavailable:
            "Fonic HiFi isn't ready. Open the app and try again."
        case .engineUnavailable:
            "Audio playback couldn't start. Open Fonic HiFi and try again."
        case .nothingToPlay:
            "Nothing is ready to play. Choose music in Fonic HiFi first."
        case .noNextTrack:
            "There's no next track in the queue."
        case .playbackFailed:
            "Fonic HiFi couldn't complete that playback action."
        }
    }
}
