//
//  AppGroupManager.swift
//  Fonic HiFi
//
//  Created by Claude on 11/26/25.
//

import Foundation
import OSLog
import WidgetKit

/// Thread-safe manager for App Group shared state
/// Provides a centralized interface for reading/writing widget data
@MainActor
public final class AppGroupManager: ObservableObject {
    // MARK: - Singleton

    public static let shared = AppGroupManager()

    // MARK: - Published State

    @Published public private(set) var lastSyncDate: Date?
    @Published public private(set) var isAvailable: Bool = false

    // MARK: - Private Properties

    private let defaults: UserDefaults?
    private let reloadTimeline: @MainActor () -> Void
    private let logger = Log.logger(.widgetData)
    private var lastPlaybackState: WidgetPlaybackState?
    private var lastTrackInfo: WidgetTrackInfo?
    private var lastUpNextTracks: [WidgetTrackInfo] = []

    // MARK: - Initialization

    private convenience init() {
        self.init(
            defaults: UserDefaults.appGroup,
            reloadTimeline: {
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetConstants.WidgetKind.nowPlaying)
            }
        )
    }

    init(
        defaults: UserDefaults?,
        reloadTimeline: @escaping @MainActor () -> Void = {}
    ) {
        self.defaults = defaults
        self.reloadTimeline = reloadTimeline
        isAvailable = defaults != nil

        // Encoding and decoding live in the mirrored contract types, which the
        // widget-contract verifier checks against frozen payloads.
        lastPlaybackState = defaults.flatMap(WidgetPlaybackState.load(from:))
        lastTrackInfo = defaults.flatMap(WidgetTrackInfo.load(from:))
        lastUpNextTracks = defaults.map([WidgetTrackInfo].loadUpNext(from:)) ?? []
        lastSyncDate = defaults?.object(forKey: WidgetConstants.Keys.lastUpdated) as? Date

        if !isAvailable {
            logger.error("App Group UserDefaults not available - widget sync disabled")
        } else {
            logger.info("App Group initialized: \(WidgetConstants.appGroupIdentifier, privacy: .public)")
        }
    }

    // MARK: - State Sync

    /// Update playback state in App Group
    /// Only writes if state has meaningfully changed
    @discardableResult
    public func updatePlaybackState(_ state: WidgetPlaybackState) -> Bool {
        guard isAvailable, let defaults else { return false }

        // Ignore timestamp-only snapshots. The coordinator controls periodic
        // progress checkpoints while widgets interpolate between them.
        if let lastPlaybackState, hasSamePlaybackPayload(lastPlaybackState, state) {
            return false
        }

        guard state.save(to: defaults) else { return false }
        lastPlaybackState = state
        recordSyncDate(in: defaults)

        logger.debug("Playback state synced: playing=\(state.isPlaying, privacy: .public), position=\(state.currentTime, privacy: .private)")
        return true
    }

    /// Update track info in App Group
    /// Only writes if track has changed
    @discardableResult
    public func updateTrackInfo(_ track: WidgetTrackInfo?) -> Bool {
        guard isAvailable, let defaults else { return false }

        if let track {
            // Compare the full payload so metadata and late artwork availability
            // can update while the same track remains current.
            guard track != lastTrackInfo else { return false }
            guard track.save(to: defaults) else { return false }
            lastTrackInfo = track
            logger.debug("Current track info synced")
        } else {
            // A new process starts with in-memory comparison state reconstructed from
            // disk. The key check also protects callers if another process wrote after
            // this manager was initialized.
            guard lastTrackInfo != nil
                || defaults.object(forKey: WidgetConstants.Keys.trackInfo) != nil
            else { return false }
            defaults.removeObject(forKey: WidgetConstants.Keys.trackInfo)
            lastTrackInfo = nil
            logger.debug("Track info cleared")
        }

        recordSyncDate(in: defaults)
        return true
    }

    /// Update up-next tracks in App Group
    /// Only writes if the compact payload has changed
    @discardableResult
    public func updateUpNextTracks(_ tracks: [WidgetTrackInfo]) -> Bool {
        guard isAvailable, let defaults else { return false }

        // Limit to 5 tracks for widget display
        let limited = Array(tracks.prefix(5))

        // Compare complete entries so artwork and metadata updates are not discarded.
        guard limited != lastUpNextTracks else { return false }

        guard limited.saveAsUpNext(to: defaults) else { return false }
        lastUpNextTracks = limited
        recordSyncDate(in: defaults)

        logger.debug("Up-next tracks synced: \(limited.count, privacy: .public) tracks")
        return true
    }

    /// Trigger widget timeline reload
    /// Should be called after meaningful state changes (track change, play/pause)
    public func reloadWidgetTimelines() {
        reloadTimeline()
        logger.debug("Widget timeline reload triggered")
    }

    // MARK: - State Reading

    /// Load current track info from App Group
    public func loadTrackInfo() -> WidgetTrackInfo? {
        defaults.flatMap(WidgetTrackInfo.load(from:))
    }

    /// Load up-next tracks from App Group
    public func loadUpNextTracks() -> [WidgetTrackInfo] {
        defaults.map([WidgetTrackInfo].loadUpNext(from:)) ?? []
    }

    /// Get last updated date from App Group
    public func loadLastUpdated() -> Date? {
        defaults?.object(forKey: WidgetConstants.Keys.lastUpdated) as? Date
    }

    // MARK: - Persistence Helpers

    private func recordSyncDate(in defaults: UserDefaults) {
        let syncDate = Date()
        defaults.set(syncDate, forKey: WidgetConstants.Keys.lastUpdated)
        lastSyncDate = syncDate
    }

    private func hasSamePlaybackPayload(
        _ lhs: WidgetPlaybackState,
        _ rhs: WidgetPlaybackState
    ) -> Bool {
        lhs.isPlaying == rhs.isPlaying
            && lhs.currentTime == rhs.currentTime
            && lhs.duration == rhs.duration
            && lhs.shuffleEnabled == rhs.shuffleEnabled
            && lhs.repeatMode == rhs.repeatMode
            && lhs.hasNext == rhs.hasNext
            && lhs.hasPrevious == rhs.hasPrevious
            && lhs.playbackRate == rhs.playbackRate
    }
}
