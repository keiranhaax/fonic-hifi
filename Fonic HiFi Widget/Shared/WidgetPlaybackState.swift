//
//  WidgetPlaybackState.swift
//  Fonic HiFi Widget
//
//  Standalone copy for widget extension (no main app dependencies)
//

import Foundation

/// Lightweight playback state for widget consumption
/// Designed to be compact for UserDefaults storage
public struct WidgetPlaybackState: Codable, Sendable, Hashable {
    /// Whether audio is currently playing
    public let isPlaying: Bool

    /// Current playback time in seconds
    public let currentTime: TimeInterval

    /// Total duration in seconds
    public let duration: TimeInterval

    /// Whether shuffle mode is enabled
    public let shuffleEnabled: Bool

    /// Repeat mode as string ("none", "one", "all")
    public let repeatMode: String

    /// Whether there's a next track available
    public let hasNext: Bool

    /// Whether there's a previous track available
    public let hasPrevious: Bool

    /// Timestamp when this state was captured
    public let timestamp: Date

    /// Playback rate for Live Activity interpolation (1.0 = normal speed)
    public let playbackRate: Float

    // MARK: - Initialization

    public init(
        isPlaying: Bool,
        currentTime: TimeInterval,
        duration: TimeInterval,
        shuffleEnabled: Bool,
        repeatMode: String,
        hasNext: Bool,
        hasPrevious: Bool,
        timestamp: Date = Date(),
        playbackRate: Float = 1.0
    ) {
        self.isPlaying = isPlaying
        self.currentTime = currentTime
        self.duration = duration
        self.shuffleEnabled = shuffleEnabled
        self.repeatMode = repeatMode
        self.hasNext = hasNext
        self.hasPrevious = hasPrevious
        self.timestamp = timestamp
        self.playbackRate = playbackRate
    }

    // MARK: - Computed Properties

    /// Progress as a value from 0.0 to 1.0
    public var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(projectedCurrentTime / duration, 0), 1)
    }

    /// Remaining time in seconds
    public var remainingTime: TimeInterval {
        max(duration - projectedCurrentTime, 0)
    }

    /// Current position projected from the last app update while playing.
    /// A stale snapshot never advances after the app has been force-quit.
    public var projectedCurrentTime: TimeInterval {
        guard duration > 0 else { return currentTime }
        guard isPlaying, !isStale else { return min(max(currentTime, 0), duration) }
        let elapsed = max(Date().timeIntervalSince(timestamp), 0) * TimeInterval(playbackRate)
        return min(max(currentTime + elapsed, 0), duration)
    }

    /// Whether the track is at the beginning
    public var isAtBeginning: Bool {
        currentTime < 1.0
    }

    /// Whether the track is near the end
    public var isNearEnd: Bool {
        remainingTime < 5.0
    }

    /// Age of this state snapshot
    public var age: TimeInterval {
        Date().timeIntervalSince(timestamp)
    }

    /// Whether this state is stale (older than 5 minutes)
    public var isStale: Bool {
        age > 300
    }

    // MARK: - Static

    /// Empty/idle state
    public static let idle = WidgetPlaybackState(
        isPlaying: false,
        currentTime: 0,
        duration: 0,
        shuffleEnabled: false,
        repeatMode: "none",
        hasNext: false,
        hasPrevious: false,
        playbackRate: 0
    )
}

// MARK: - Persistence

public extension WidgetPlaybackState {
    /// Save to App Group UserDefaults
    func save() {
        guard let defaults = UserDefaults.appGroup else { return }
        save(to: defaults)
    }

    /// Save to an explicitly provided store.
    func save(to defaults: UserDefaults) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        if let data = try? encoder.encode(self) {
            defaults.set(data, forKey: WidgetConstants.Keys.playbackState)
            defaults.set(Date(), forKey: WidgetConstants.Keys.lastUpdated)
        }
    }

    /// Load from App Group UserDefaults
    static func load() -> WidgetPlaybackState? {
        guard let defaults = UserDefaults.appGroup else { return nil }
        return load(from: defaults)
    }

    /// Load from an explicitly provided store.
    static func load(from defaults: UserDefaults) -> WidgetPlaybackState? {
        guard let data = defaults.data(forKey: WidgetConstants.Keys.playbackState) else {
            return nil
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        return try? decoder.decode(WidgetPlaybackState.self, from: data)
    }

    /// Load or return idle state
    static func loadOrIdle() -> WidgetPlaybackState {
        load() ?? .idle
    }

    /// Load from an explicitly provided store or return idle state.
    static func loadOrIdle(from defaults: UserDefaults) -> WidgetPlaybackState {
        load(from: defaults) ?? .idle
    }
}

// MARK: - Playback Progress

/// Playback position for one timeline entry, fixed at the entry's date.
///
/// While playback runs at normal speed the widget hands the system a wall-clock
/// interval (`liveInterval`) and `ProgressView`/`Text(timerInterval:)` advance on
/// their own, so progress needs no timeline reloads. Other states draw the static
/// position projected to the entry date.
struct WidgetPlaybackProgress: Equatable {
    /// Mirrors `WidgetPlaybackState.isStale`: a snapshot the app has not refreshed
    /// for five minutes never counts as playing (the app may have been terminated).
    static let staleSnapshotAge: TimeInterval = 300
    /// Grace after the projected track end before the fallback reload, so the
    /// app's own reload for the next track normally arrives first.
    static let trackEndReloadGrace: TimeInterval = 30
    /// Longest a live timeline runs before re-reading the checkpoint the app
    /// writes while playing, which bounds drift on very long tracks.
    static let maximumLiveTimelineSpan: TimeInterval = 15 * 60
    /// Shortest fallback reload delay; keeps a misbehaving snapshot from polling.
    static let minimumReloadDelay: TimeInterval = 60
    private static let normalRateTolerance = 0.001
    private static let minimumLiveRemaining: TimeInterval = 1

    /// Playback is advancing at the entry date.
    let isPlaying: Bool
    /// Track position at the entry date.
    let elapsed: TimeInterval
    /// Track duration, or zero when unknown.
    let duration: TimeInterval
    /// Wall-clock span from the (projected) track start to its end. Set only while
    /// playing at normal speed with a known duration.
    let liveInterval: ClosedRange<Date>?
    /// Wall-clock time the track is projected to end, while playing.
    let projectedEnd: Date?
    /// First wall-clock time at which the snapshot counts as stale, while playing.
    let staleDate: Date?

    /// - Parameter trackDuration: The current track's own duration, used when the
    ///   playback state carries none. At the end of the queue playback is stopped
    ///   with the last track still current; it then renders like a paused track.
    init(state: WidgetPlaybackState, trackDuration: TimeInterval, at date: Date) {
        let reportedDuration = state.duration.isFinite ? max(state.duration, 0) : 0
        let fallbackDuration = trackDuration.isFinite ? max(trackDuration, 0) : 0
        let duration = reportedDuration > 0 ? reportedDuration : fallbackDuration
        let currentTime = state.currentTime.isFinite ? max(state.currentTime, 0) : 0
        let age = date.timeIntervalSince(state.timestamp)
        let rate = Double(state.playbackRate)
        let advances = rate.isFinite && rate > 0
        let isPlaying = state.isPlaying && age <= Self.staleSnapshotAge

        var elapsed = duration > 0 ? min(currentTime, duration) : currentTime
        if isPlaying, advances, duration > 0 {
            elapsed = min(currentTime + max(age, 0) * rate, duration)
        }
        let remaining = max(duration - elapsed, 0)

        self.isPlaying = isPlaying
        self.elapsed = elapsed
        self.duration = duration

        if isPlaying, advances, duration > 0 {
            projectedEnd = date.addingTimeInterval(remaining / rate)
            staleDate = state.timestamp.addingTimeInterval(Self.staleSnapshotAge + 1)
        } else {
            projectedEnd = nil
            staleDate = nil
        }

        if isPlaying, duration > 0, abs(rate - 1) < Self.normalRateTolerance,
           remaining > Self.minimumLiveRemaining {
            let start = date.addingTimeInterval(-elapsed)
            liveInterval = start ... start.addingTimeInterval(duration)
        } else {
            // Timer views count wall-clock time, which would misstate the track
            // position at any other rate; those states keep static progress.
            liveInterval = nil
        }
    }

    /// Progress as 0.0-1.0 value
    var fraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(elapsed / duration, 0), 1)
    }

    /// Remaining track time at the entry date.
    var remaining: TimeInterval {
        max(duration - elapsed, 0)
    }

    /// When a playing entry must be re-read even if the app reports nothing, or
    /// `nil` when only the app can change what the widget shows. The app reloads
    /// timelines on every real playback change and WidgetKit reloads after each
    /// widget intent, so this only corrects a widget whose app stopped reporting.
    func fallbackReloadDate(after date: Date) -> Date? {
        guard let projectedEnd, let staleDate else { return nil }

        let earliest = date.addingTimeInterval(Self.minimumReloadDelay)
        guard projectedEnd > date else {
            // Playback reached the projected end without a newer snapshot; wait
            // for the snapshot to turn stale rather than polling for the next track.
            return max(staleDate, earliest)
        }
        let afterTrackEnd = projectedEnd.addingTimeInterval(Self.trackEndReloadGrace)
        let liveSpanEnd = date.addingTimeInterval(Self.maximumLiveTimelineSpan)
        return max(min(afterTrackEnd, liveSpanEnd), earliest)
    }
}
