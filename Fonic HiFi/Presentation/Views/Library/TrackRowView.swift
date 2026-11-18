//
//  TrackRowView.swift
//  Fonic HiFi
//
//  Created by Claude on 5/29/25.
//

import OSLog
import SwiftUI

/// Individual track row component used in track lists
@MainActor
struct TrackRowView: View {
    private enum Source {
        case model(Track)
        case snapshot(TrackEntity)

        var metadata: (id: UUID, title: String, artist: String, duration: TimeInterval, trackNumber: Int?, isAvailable: Bool) {
            switch self {
            case let .model(track):
                (track.id, track.title, track.artist, track.duration, track.trackNumber, track.fileAvailability.isAvailable)
            case let .snapshot(track):
                (track.id, track.title, track.artist, track.duration, track.trackNumber, track.isAvailable)
            }
        }

        @MainActor
        func playbackTrack(using dataManager: DataManager?) throws -> Track? {
            switch self {
            case let .model(track): track
            case let .snapshot(track): try dataManager?.track(id: track.id)
            }
        }
    }

    private let source: Source
    private let onPlay: (() -> Void)?
    @EnvironmentObject private var audioService: AudioEngineFacade
    @Environment(\.dataManager) private var dataManager
    @Environment(\.themePalette) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var playlistRequest: AddToPlaylistRequest?

    private let logger = Log.logger(.library)

    /// - Parameter onPlay: Replaces single-track playback, for example so a
    ///   playlist plays from this row onward.
    init(track: Track, onPlay: (() -> Void)? = nil) {
        source = .model(track)
        self.onPlay = onPlay
    }

    init(track: TrackEntity) {
        source = .snapshot(track)
        onPlay = nil
    }

    /// The track number column's text; files without a number show a dash.
    static func trackNumberText(_ trackNumber: Int?) -> String {
        guard let trackNumber, trackNumber > 0 else { return "–" }
        return String(trackNumber)
    }

    var body: some View {
        let track = source.metadata
        let isCurrent = audioService.currentTrack?.id == track.id
        let playback = TrackRowPlaybackState(isCurrent: isCurrent, isPlaying: audioService.isPlaying)
        let availabilityPresentation = TrackRowAvailabilityPresentation(isAvailable: track.isAvailable)
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize
        return Button(action: play) {
            HStack(alignment: isAccessibilitySize ? .top : .center, spacing: 12) {
                // Track number, or the current-track marker: a waveform that
                // moves while playing and rests when paused, so the current
                // row is not marked by its tint alone.
                ZStack {
                    if let unavailableSymbol = availabilityPresentation.systemImage {
                        Image(systemName: unavailableSymbol)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if playback != .notCurrent {
                        Image(systemName: "waveform")
                            .font(.caption)
                            .symbolEffect(.variableColor.iterative, isActive: playback == .playing && !reduceMotion)
                            .foregroundStyle(theme.legibleAccent)
                    } else {
                        Text(verbatim: Self.trackNumberText(track.trackNumber))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 24)

                // Track info. Accessibility text sizes wrap rather than
                // truncate, and the duration moves under the title.
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.body)
                        .lineLimit(isAccessibilitySize ? nil : 1)

                    Text(track.artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(isAccessibilitySize ? 3 : 1)

                    if let statusText = availabilityPresentation.statusText {
                        Text(statusText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(isAccessibilitySize ? nil : 1)
                    }

                    if isAccessibilitySize {
                        durationText(track.duration)
                    }
                }

                Spacer(minLength: 0)

                if !isAccessibilitySize {
                    durationText(track.duration)
                }
            }
            .contentShape(Rectangle())
            .background(isCurrent ? theme.subtle : Color.clear)
        }
        .buttonStyle(.plain)
        .disabled(!availabilityPresentation.isPlaybackEnabled)
        .contextMenu {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                queue(playNext: true)
            }
            Button("Add to Queue", systemImage: "text.badge.plus") {
                queue(playNext: false)
            }
            Button("Add to Playlist…", systemImage: "music.note.list") {
                playlistRequest = AddToPlaylistRequest(trackIDs: [track.id])
            }
            .disabled(dataManager?.mutationPolicy != .normal)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(availabilityPresentation.accessibilityLabel(
            title: track.title,
            artist: track.artist
        ))
        // The label replaces the combined children, so the playing state and
        // the duration are spoken through the value.
        .accessibilityValue(TrackRowPlaybackState.accessibilityValue(playback, duration: track.duration))
        .accessibilityHint(availabilityPresentation.accessibilityHint)
        // Only an unavailable file dims; a row whose engine is still starting
        // stays fully legible because tapping it already works.
        .opacity(availabilityPresentation.isPlaybackEnabled ? 1.0 : 0.6)
        .sheet(item: $playlistRequest) { request in
            AddToPlaylistSheet(trackIDs: request.trackIDs)
        }
    }

    private func durationText(_ duration: TimeInterval) -> some View {
        Text(formatDuration(duration))
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    private func play() {
        if let onPlay {
            onPlay()
        } else {
            playTrack()
        }
    }

    private func resolvedTrack() throws -> Track {
        guard let selected = try source.playbackTrack(using: dataManager) else {
            throw AudioError.playbackFailed(reason: "The selected track is no longer in your library.")
        }
        return selected
    }

    private func queue(playNext: Bool) {
        do {
            let track = try resolvedTrack()
            if playNext {
                audioService.enqueueNext(track)
            } else {
                audioService.enqueue([track])
            }
        } catch {
            logger.error("Selected track could not be queued: \(error.localizedDescription, privacy: .private)")
            audioService.reportPlaybackControlError(error)
        }
    }

    /// Plays in place: the mini player picks up the new track, and the
    /// listener stays in the list they were browsing.
    private func playTrack() {
        let track: Track
        do {
            track = try resolvedTrack()
        } catch {
            logger.error("Selected track could not be loaded: \(error.localizedDescription, privacy: .private)")
            audioService.reportPlaybackControlError(error)
            return
        }
        guard track.fileAvailability.isAvailable else {
            logger.info("Unavailable track selection ignored")
            return
        }

        // Diagnostic logging for debugging controls issue
        let serviceID = String(describing: ObjectIdentifier(audioService))
        logger.info("""
            Track selected for playback
            - audioService ID: \(serviceID, privacy: .private(mask: .hash))
            - isReady: \(audioService.isReady, privacy: .public)
            - isPlaying: \(audioService.isPlaying, privacy: .public)
            """)

        Task {
            do {
                try await audioService.play(track: track)
                logger.info("play(track:) succeeded")
            } catch is CancellationError {
                // A newer playback request superseded this one.
                return
            } catch {
                logger.error("play(track:) FAILED: \(error.localizedDescription, privacy: .private)")
                audioService.reportPlaybackControlError(error)
            }
        }
    }
}

/// Whether a track row is the current track, and whether it is playing.
enum TrackRowPlaybackState: Equatable {
    case notCurrent
    case playing
    case paused

    init(isCurrent: Bool, isPlaying: Bool) {
        self = isCurrent ? (isPlaying ? .playing : .paused) : .notCurrent
    }

    /// What VoiceOver reads after a row's label: the playing state, any
    /// extra details such as the quality badge, then the duration in words
    /// ("3 minutes, 5 seconds") rather than the clock text.
    static func accessibilityValue(_ state: Self, details: [String] = [], duration: TimeInterval) -> String {
        let seconds = duration.isFinite ? max(0, duration) : 0
        let spokenDuration = Duration.seconds(seconds)
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        let playback: String? = switch state {
        case .notCurrent: nil
        case .playing: String(localized: "Now playing")
        case .paused: String(localized: "Paused")
        }
        return ([playback].compactMap(\.self) + details + [spokenDuration]).joined(separator: ", ")
    }
}

struct TrackRowAvailabilityPresentation: Equatable {
    let isPlaybackEnabled: Bool
    let statusText: String?
    let systemImage: String?
    let accessibilityHint: String

    init(availability: TrackFileAvailability) {
        self.init(isAvailable: availability.isAvailable)
    }

    init(isAvailable: Bool) {
        if isAvailable {
            isPlaybackEnabled = true
            statusText = nil
            systemImage = nil
            accessibilityHint = "Plays this track"
        } else {
            isPlaybackEnabled = false
            statusText = "File unavailable"
            systemImage = "exclamationmark.triangle"
            accessibilityHint = "The file is temporarily unavailable. Fonic HiFi will check again later."
        }
    }

    func accessibilityLabel(title: String, artist: String) -> String {
        if isPlaybackEnabled {
            "Play \(title) by \(artist)"
        } else {
            "Unavailable: \(title) by \(artist)"
        }
    }
}

private func makePreviewTrack() -> Track {
    let track = Track(
        url: URL(fileURLWithPath: "/Music/Electronic/SynthwaveArtist/electric_dreams.mp3"),
        title: "Electric Dreams",
        artist: "Synthwave Artist",
        album: "Neon Nights",
        audioFormat: "MP3",
        duration: 245.0,
        sampleRate: 48000,
        bitDepth: 24,
        channels: 2,
        isLossless: false,
    )
    track.trackNumber = 3
    return track
}

#Preview {
    TrackRowView(track: makePreviewTrack())
        .audioEngine(AudioEngineFacade())
}
