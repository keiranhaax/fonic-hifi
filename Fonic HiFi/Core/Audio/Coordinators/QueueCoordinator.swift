//
//  QueueCoordinator.swift
//  Fonic HiFi
//
//  Manages queue operations including navigation, shuffle, repeat modes, and enqueueing.
//  Extracted from AudioEngineFacade to improve modularity and maintainability.
//

import Foundation
import OSLog

/// Handles all queue-related operations
@MainActor
public final class QueueCoordinator {
    // MARK: - Dependencies

    private let queueManager: AudioQueueManager
    private let stateManager: PlaybackStateManager
    private let engineManager: AudioEngineManager
    private let playbackController: PlaybackQueueHandling
    private let logger = Log.logger(.audioQueueCoordinator)
    private var navigationGeneration = UUID()

    /// Queue entries whose start failed for a track-specific reason (missing,
    /// unreadable, or undecodable file). Next/Previous and auto-advance step
    /// over them, and over entries already marked unavailable, so one broken
    /// file cannot pin the queue. Each command still makes at most one
    /// playback attempt, and an explicit selection retries the entry.
    private var unplayableTrackIDs: Set<UUID> = []

    /// Navigation commits by queue entry, so a track queued twice resolves to
    /// the copy that playback actually started.
    private enum NavigationCommit {
        case next(expectedCurrentEntryID: UUID?)
        case previous(expectedCurrentEntryID: UUID?)
        case selection
    }

    // MARK: - Initialization

    init(
        queueManager: AudioQueueManager,
        stateManager: PlaybackStateManager,
        engineManager: AudioEngineManager,
        playbackController: PlaybackQueueHandling,
    ) {
        self.queueManager = queueManager
        self.stateManager = stateManager
        self.engineManager = engineManager
        self.playbackController = playbackController
    }

    // MARK: - Queue Navigation

    /// Play the next track in the queue.
    /// - Returns: `false` when the queue has no next item; playback is then
    ///   finished with the last track kept as a stopped surface.
    @discardableResult
    public func playNext() async throws -> Bool {
        try await playNext(
            queueManager.peekNextManually(),
            navigationMode: queueManager.repeatMode.manualNavigationMode,
            allowsCrossfade: allowsManualCrossfade
        )
    }

    /// Play the repeat-aware next track after natural completion. Whether it
    /// crossfades is the controller's call: an armed gapless or overlap
    /// transition is adopted instead.
    @discardableResult
    func playNextAfterCompletion() async throws -> Bool {
        try await playNext(
            queueManager.peekNextAfterCompletion(),
            navigationMode: queueManager.repeatMode,
            allowsCrossfade: playbackController.shouldCrossfadeAtCompletion
        )
    }

    /// Manual skips keep the immediate crossfade unless transitions are off.
    private var allowsManualCrossfade: Bool {
        engineManager.configuration.transitionMode != .off
    }

    private func playNext(
        _ candidate: AudioTrack?,
        navigationMode: QueueRepeatMode,
        allowsCrossfade: Bool
    ) async throws -> Bool {
        let generation = UUID()
        navigationGeneration = generation
        try Task.checkCancellation()
        let expectedCurrentEntryID = queueManager.currentTrack?.entryID
        guard let candidate else {
            logger.info("No next track available")
            await playbackController.finishQueuePlayback()
            return false
        }
        guard let nextTrack = firstPlayableTrack(
            startingAt: candidate,
            navigationMode: navigationMode,
            forward: true
        ) else {
            logger.info("No playable next track remains in the queue")
            throw AudioError.playbackFailed(reason: "No playable track remains in the queue")
        }

        try await startNavigation(
            to: nextTrack,
            commit: .next(expectedCurrentEntryID: expectedCurrentEntryID),
            allowsCrossfade: allowsCrossfade,
            generation: generation
        )
        return true
    }

    /// Play the previous track in the queue.
    /// - Returns: `false` when no playable previous item exists.
    @discardableResult
    public func playPrevious() async throws -> Bool {
        let generation = UUID()
        navigationGeneration = generation
        try Task.checkCancellation()
        let expectedCurrentEntryID = queueManager.currentTrack?.entryID
        guard let previousTrack = playablePreviousTrack() else {
            logger.info("No previous track available")
            return false
        }

        try await startNavigation(
            to: previousTrack,
            commit: .previous(expectedCurrentEntryID: expectedCurrentEntryID),
            allowsCrossfade: allowsManualCrossfade,
            generation: generation
        )
        return true
    }

    /// Whether manual Previous has a playable queue item to move to.
    public var hasPlayablePrevious: Bool {
        playablePreviousTrack() != nil
    }

    /// Clears a failure mark once a track has started through another path,
    /// such as a library selection.
    func markTrackPlayable(_ trackID: UUID) {
        unplayableTrackIDs.remove(trackID)
    }

    private func playablePreviousTrack() -> AudioTrack? {
        firstPlayableTrack(
            startingAt: queueManager.peekPreviousManually(),
            navigationMode: queueManager.repeatMode.manualNavigationMode,
            forward: false
        )
    }

    /// Starts `track` and commits it to the queue only after playback owns it.
    private func startNavigation(
        to track: AudioTrack,
        commit: NavigationCommit,
        allowsCrossfade: Bool,
        generation: UUID
    ) async throws {
        let snapshot = PlayableTrackSnapshot(audioTrack: track)
        queueManager.beginNavigation(to: track)
        defer { queueManager.endNavigation(to: track) }
        do {
            if allowsCrossfade,
               engineManager.configuration.crossfadeDuration > 0,
               stateManager.currentState.isPlaying {
                try await playbackController.crossfade(to: snapshot, queueEntry: track) {
                    guard self.navigationGeneration == generation else { throw CancellationError() }
                    guard self.commitNavigation(to: track, commit) else {
                        throw AudioError.playbackFailed(reason: "Queue changed during playback")
                    }
                }
                unplayableTrackIDs.remove(track.id)
                return
            }
            try await playbackController.play(snapshot: snapshot, queueEntry: track)
        } catch {
            recordStartFailure(error, for: track)
            throw error
        }
        unplayableTrackIDs.remove(track.id)

        guard navigationGeneration == generation else { throw CancellationError() }
        guard commitNavigation(to: track, commit) else {
            await playbackController.stop()
            throw AudioError.playbackFailed(reason: "Queue changed during playback")
        }
    }

    private func commitNavigation(to track: AudioTrack, _ commit: NavigationCommit) -> Bool {
        switch commit {
        case let .next(expectedCurrentEntryID):
            queueManager.commitNext(track, expectedCurrentEntryID: expectedCurrentEntryID)
        case let .previous(expectedCurrentEntryID):
            queueManager.commitPrevious(track, expectedCurrentEntryID: expectedCurrentEntryID)
        case .selection:
            queueManager.setCurrentTrack(track) && queueManager.currentTrack?.entryID == track.entryID
        }
    }

    /// Walks from `candidate` in the navigation direction past entries known
    /// to be unplayable. Each queue entry is visited at most once, so the walk
    /// is bounded by the queue length even under repeat-all wraparound.
    private func firstPlayableTrack(
        startingAt candidate: AudioTrack?,
        navigationMode: QueueRepeatMode,
        forward: Bool
    ) -> AudioTrack? {
        var candidate = candidate
        var visitedEntryIDs = Set<UUID>()
        while let track = candidate, isKnownUnplayable(track) {
            guard visitedEntryIDs.insert(track.entryID).inserted else { return nil }
            candidate = neighbor(of: track, navigationMode: navigationMode, forward: forward)
        }
        return candidate
    }

    private func isKnownUnplayable(_ track: AudioTrack) -> Bool {
        !track.isAvailable || unplayableTrackIDs.contains(track.id)
    }

    /// `tracks` is the traversal order in both shuffle modes, so a neighbor is
    /// the adjacent index under the navigation repeat mode.
    private func neighbor(
        of track: AudioTrack,
        navigationMode: QueueRepeatMode,
        forward: Bool
    ) -> AudioTrack? {
        let tracks = queueManager.tracks
        guard let index = tracks.firstIndex(where: { $0.entryID == track.entryID }) else { return nil }
        let neighborIndex = forward
            ? navigationMode.nextIndex(from: index, queueCount: tracks.count)
            : navigationMode.previousIndex(from: index, queueCount: tracks.count)
        guard let neighborIndex, tracks.indices.contains(neighborIndex) else { return nil }
        return tracks[neighborIndex]
    }

    private func recordStartFailure(_ error: any Error, for track: AudioTrack) {
        guard Self.isTrackSpecificStartFailure(error) else { return }
        unplayableTrackIDs.insert(track.id)
        // Marks only matter for entries still queued; this also bounds the set.
        unplayableTrackIDs.formIntersection(queueManager.tracks.map(\.id))
        logger.notice("Queued track could not be started; navigation will step over it")
    }

    /// Failures caused by the file itself. Session, engine-availability, and
    /// cancellation failures are not the track's fault and are retried.
    static func isTrackSpecificStartFailure(_ error: any Error) -> Bool {
        if let audioError = error as? AudioError {
            switch audioError {
            case .fileNotFound, .unsupportedFormat, .decodingFailed, .permissionDenied:
                return true
            default:
                return false
            }
        }
        if let detectionError = error as? DetectionError {
            switch detectionError {
            case .fileNotFound, .accessDenied, .unknownFormat, .invalidFile,
                 .assetLoadingFailed, .metadataExtractionFailed:
                return true
            case .timeout:
                return false
            }
        }
        return false
    }

    // MARK: - Queue Management

    /// Add tracks to the end of the queue. With nothing selected, the first
    /// entry in play order becomes the current, paused selection (see
    /// `selectFirstEntryIfNothingIsSelected()`).
    /// - Parameter tracks: Tracks to add
    public func enqueue(_ tracks: [Track]) {
        let audioTracks = tracks.map { $0.toAudioTrack() }
        queueManager.performAsOneMutation {
            queueManager.enqueue(tracks: audioTracks)
            selectFirstEntryIfNothingIsSelected()
        }
        logger.info("Enqueued \(tracks.count, privacy: .public) tracks")
    }

    /// Add a track to play next. With nothing selected it is inserted first
    /// and becomes the current, paused selection.
    /// - Parameter track: Track to play next
    public func enqueueNext(_ track: Track) {
        queueManager.performAsOneMutation {
            queueManager.enqueueNext(tracks: [track.toAudioTrack()])
            selectFirstEntryIfNothingIsSelected()
        }
        logger.info("Enqueued selected track to play next")
    }

    /// A queue built while nothing is selected would otherwise wait behind
    /// the next track the listener picks, which is appended after it. The
    /// first entry in play order (for an empty queue, the first track just
    /// queued) becomes the current selection instead. Selecting starts no
    /// audio; playback stays paused until the listener presses Play.
    private func selectFirstEntryIfNothingIsSelected() {
        guard queueManager.currentIndex == nil, !queueManager.tracks.isEmpty else { return }
        queueManager.setCurrentIndex(0)
    }

    /// Replace the queue and optionally select the starting item.
    /// Queue mutation remains owned by the coordinator so views cannot bypass
    /// playback state propagation.
    public func replaceQueue(with tracks: [Track], startIndex: Int? = nil) {
        navigationGeneration = UUID()
        unplayableTrackIDs.removeAll()
        queueManager.replaceQueue(
            with: tracks.map { $0.toAudioTrack() },
            startIndex: startIndex
        )
    }

    /// Reorder items in the up-next portion of the queue.
    public func moveItem(fromOffsets source: IndexSet, toOffset destination: Int) {
        queueManager.moveRemaining(fromOffsets: source, toOffset: destination)
    }

    /// Remove items from the up-next portion of the queue.
    public func removeItem(at offsets: IndexSet) {
        queueManager.removeRemaining(at: offsets)
    }

    /// Start a queued item and commit it only after playback has started.
    /// An explicit selection is attempted even if navigation marked the item
    /// unplayable, so a restored file can be played again.
    public func jumpToTrack(_ track: AudioTrack) async throws {
        let generation = UUID()
        navigationGeneration = generation
        try Task.checkCancellation()
        guard queueManager.tracks.contains(where: { $0.entryID == track.entryID }) else {
            throw AudioError.playbackFailed(reason: "Track is not in the queue")
        }

        let expectedCurrentEntryID = queueManager.currentTrack?.entryID
        try await startNavigation(
            to: track,
            commit: .selection,
            allowsCrossfade: false,
            generation: generation
        )

        if expectedCurrentEntryID != track.entryID {
            logger.info("Jumped to queued track")
        }
    }

    // MARK: - Queue Modes

    /// Set shuffle mode
    /// - Parameter mode: Shuffle mode to set
    public func setShuffleMode(_ mode: QueueShuffleMode) {
        queueManager.shuffleMode = mode
        logger.info("Shuffle mode set to: \(String(describing: mode), privacy: .public)")
    }

    /// Set repeat mode
    /// - Parameter mode: Repeat mode to set
    public func setRepeatMode(_ mode: QueueRepeatMode) {
        queueManager.repeatMode = mode
        logger.info("Repeat mode set to: \(String(describing: mode), privacy: .public)")
    }

    /// Get the current shuffle mode
    public var shuffleMode: QueueShuffleMode {
        queueManager.shuffleMode
    }

    /// Get the current repeat mode
    public var repeatMode: QueueRepeatMode {
        queueManager.repeatMode
    }

    // MARK: - Queue State

    /// Get the current queue state
    public var queueState: QueueState {
        queueManager.queueState
    }

    /// Get the current track
    public var currentTrack: AudioTrack? {
        queueManager.currentTrack
    }

    /// Get the upcoming tracks
    public var upcomingTracks: [AudioTrack] {
        // Get tracks after current index
        guard let currentIndex = queueManager.currentIndex else {
            return Array(queueManager.tracks)
        }
        let nextIndex = currentIndex + 1
        guard nextIndex < queueManager.tracks.count else {
            return []
        }
        return Array(queueManager.tracks[nextIndex...])
    }

    /// Get the previous tracks (history)
    public var previousTracks: [AudioTrack] {
        // Use the history property from AudioQueueManager
        queueManager.history
    }

    /// Check if there's a next track available
    public var hasNext: Bool {
        queueManager.hasNext
    }

    /// Check if there's a previous track available
    public var hasPrevious: Bool {
        queueManager.hasPrevious
    }

}
