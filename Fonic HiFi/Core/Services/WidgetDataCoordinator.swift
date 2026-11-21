//
//  WidgetDataCoordinator.swift
//  Fonic HiFi
//
//  Created by Claude on 11/26/25.
//

import Combine
import Foundation
import OSLog
import UIKit

@MainActor
protocol WidgetSharedStateManaging: AnyObject {
    @discardableResult
    func updatePlaybackState(_ state: WidgetPlaybackState) -> Bool

    @discardableResult
    func updateTrackInfo(_ track: WidgetTrackInfo?) -> Bool

    @discardableResult
    func updateUpNextTracks(_ tracks: [WidgetTrackInfo]) -> Bool

    func loadTrackInfo() -> WidgetTrackInfo?
    func loadUpNextTracks() -> [WidgetTrackInfo]
    func reloadWidgetTimelines()
}

extension AppGroupManager: WidgetSharedStateManaging {}

/// Coordinates data synchronization between the main app and widget extension.
/// Queue mutations drive updates directly; no timer or idle polling is used.
@MainActor
public final class WidgetDataCoordinator: ObservableObject {
    // MARK: - Dependencies

    private let playbackStateProvider: @MainActor @Sendable () -> PlaybackState
    private let playbackRateProvider: @MainActor @Sendable () -> Double
    private let queueStateProvider: @MainActor @Sendable () -> QueueState
    private let artworkDataProvider: (@MainActor @Sendable (UUID) async -> Data?)?
    private let appGroupManager: any WidgetSharedStateManaging
    private let artworkCache: any WidgetArtworkCaching
    private let reloadDelay: @Sendable () async throws -> Void

    // MARK: - Private Properties

    private let logger = Log.logger(.widget)
    private var cancellables = Set<AnyCancellable>()
    private var queuePayloadTask: Task<Void, Never>?
    private var reloadDebounceTask: Task<Void, Never>?
    private var queueGeneration: UInt = 0
    private var reloadGeneration: UInt = 0
    private var latestQueueState: QueueState
    private var lastPlaybackCheckpointDate: Date?
    /// False until `activate()` or `syncCurrentState()`, while the app may not
    /// have restored its queue yet. The App Group keeps the previous session's
    /// payload until then instead of an empty or 0:00 interim snapshot.
    private var isPublishing: Bool
    /// An artwork refresh requested before activation, replayed by it.
    private var artworkRefreshPending = false
    /// A change is written but its debounced reload has not run yet.
    private var hasPendingReload = false
    private let isEngineReady: @MainActor @Sendable () -> Bool
    private static let playbackCheckpointInterval: TimeInterval = 60
    private static let orphanLookupBatchSize = 200

    // MARK: - Published State

    @Published public private(set) var isSyncing = false
    @Published public private(set) var lastSyncDate: Date?

    // MARK: - Initialization

    /// The production coordinator publishes nothing until `activate()` is called
    /// once the audio engine has initialized and restored the persisted queue.
    public convenience init(
        audioService: AudioEngineFacade,
        artworkService: ArtworkService? = nil
    ) {
        let artworkDataProvider: (@MainActor @Sendable (UUID) async -> Data?)?
        if let artworkService {
            artworkDataProvider = { trackId in
                await artworkService.loadArtworkData(forTrackId: trackId)
            }
        } else {
            artworkDataProvider = nil
        }

        self.init(
            playbackStateProvider: { audioService.stateManager.currentState },
            playbackStatePublisher: audioService.stateManager.statePublisher,
            playbackRateProvider: { audioService.playbackRate },
            playbackRatePublisher: audioService.playbackRatePublisher,
            queueStateProvider: { audioService.queueManager.queueState },
            queueStatePublisher: audioService.queueManager.queueStatePublisher,
            artworkDataProvider: artworkDataProvider,
            appGroupManager: AppGroupManager.shared,
            artworkCache: WidgetArtworkCache.shared,
            reloadDelay: {
                try await Task.sleep(for: .seconds(WidgetConstants.Timeline.debounceInterval))
            },
            terminationPublisher: NotificationCenter.default
                .publisher(for: UIApplication.willTerminateNotification)
                .map { _ in }
                .eraseToAnyPublisher(),
            waitsForActivation: true,
            isEngineReady: { audioService.isReady }
        )
    }

    init(
        playbackStateProvider: @escaping @MainActor @Sendable () -> PlaybackState,
        playbackStatePublisher: AnyPublisher<PlaybackStateChange, Never>,
        playbackRateProvider: @escaping @MainActor @Sendable () -> Double,
        playbackRatePublisher: AnyPublisher<Double, Never>,
        queueStateProvider: @escaping @MainActor @Sendable () -> QueueState,
        queueStatePublisher: AnyPublisher<QueueState, Never>,
        artworkDataProvider: (@MainActor @Sendable (UUID) async -> Data?)?,
        appGroupManager: any WidgetSharedStateManaging,
        artworkCache: any WidgetArtworkCaching,
        reloadDelay: @escaping @Sendable () async throws -> Void,
        terminationPublisher: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher(),
        waitsForActivation: Bool = false,
        isEngineReady: @escaping @MainActor @Sendable () -> Bool = { true }
    ) {
        self.playbackStateProvider = playbackStateProvider
        self.playbackRateProvider = playbackRateProvider
        self.queueStateProvider = queueStateProvider
        self.artworkDataProvider = artworkDataProvider
        self.appGroupManager = appGroupManager
        self.artworkCache = artworkCache
        self.reloadDelay = reloadDelay
        isPublishing = !waitsForActivation
        self.isEngineReady = isEngineReady

        let initialQueueState = queueStateProvider()
        latestQueueState = initialQueueState

        setupObservers(
            playbackStatePublisher: playbackStatePublisher,
            playbackRatePublisher: playbackRatePublisher,
            queueStatePublisher: queueStatePublisher,
            terminationPublisher: terminationPublisher,
            initialQueueState: initialQueueState
        )

        logger.info("WidgetDataCoordinator initialized")
    }

    deinit {
        queuePayloadTask?.cancel()
        reloadDebounceTask?.cancel()
    }

    // MARK: - Setup

    private func setupObservers(
        playbackStatePublisher: AnyPublisher<PlaybackStateChange, Never>,
        playbackRatePublisher: AnyPublisher<Double, Never>,
        queueStatePublisher: AnyPublisher<QueueState, Never>,
        terminationPublisher: AnyPublisher<Void, Never>,
        initialQueueState: QueueState
    ) {
        playbackStatePublisher
            .sink { [weak self] change in
                self?.handlePlaybackStateChange(change)
            }
            .store(in: &cancellables)

        playbackRatePublisher
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.handlePlaybackRateChange()
            }
            .store(in: &cancellables)

        // The queue publisher is mutation-only. Prepending the state captured on
        // this MainActor turn gives a coherent immediate snapshot without a race
        // window or a periodic wake-up.
        queueStatePublisher
            .prepend(initialQueueState)
            .sink { [weak self] state in
                self?.handleQueueStateChange(state)
            }
            .store(in: &cancellables)

        // UIKit posts this on the main thread and the process exits soon after
        // the handlers return, so the handler must not hop or defer its work.
        terminationPublisher
            .sink { [weak self] in
                self?.handleTermination()
            }
            .store(in: &cancellables)
    }

    // MARK: - State Change Handlers

    private func handlePlaybackStateChange(_ change: PlaybackStateChange) {
        guard isPublishing else { return }
        let playbackState = createWidgetPlaybackState(
            from: change.nextState,
            queueState: latestQueueState
        )

        if change.isContinuousProgressUpdate {
            guard lastPlaybackCheckpointDate.map({
                change.timestamp.timeIntervalSince($0) >= Self.playbackCheckpointInterval
            }) ?? true else {
                return
            }

            if appGroupManager.updatePlaybackState(playbackState) {
                lastPlaybackCheckpointDate = change.timestamp
                lastSyncDate = Date()
            }
            return
        }

        if appGroupManager.updatePlaybackState(playbackState) {
            lastPlaybackCheckpointDate = change.timestamp
            recordChange(true)
        }
    }

    private func handlePlaybackRateChange() {
        guard isPublishing else { return }
        let playbackState = createWidgetPlaybackState(
            from: playbackStateProvider(),
            queueState: latestQueueState
        )

        guard appGroupManager.updatePlaybackState(playbackState) else { return }
        lastPlaybackCheckpointDate = Date()
        recordChange(true)
    }

    /// Nothing reports the end of playback once the process exits, and a playing
    /// snapshot would keep the widget's pause control and moving progress until
    /// the widget's own track-end entry. Publish the position as paused and request
    /// the reload now: the debounced reload task would never run, so a change
    /// written within the debounce interval is flushed here as well.
    private func handleTermination() {
        // Before activation this session has published nothing to correct.
        guard isPublishing else { return }
        let reloadWasPending = hasPendingReload
        queuePayloadTask?.cancel()
        reloadDebounceTask?.cancel()

        let currentState = playbackStateProvider()
        let pausedState: PlaybackState = if case let .playing(currentTime, duration) = currentState {
            .paused(currentTime: currentTime, duration: duration)
        } else {
            currentState
        }
        let playbackState = createWidgetPlaybackState(
            from: pausedState,
            queueState: latestQueueState
        )
        let playbackChanged = appGroupManager.updatePlaybackState(playbackState)
        guard playbackChanged || reloadWasPending else { return }

        hasPendingReload = false
        if playbackChanged {
            lastSyncDate = Date()
        }
        appGroupManager.reloadWidgetTimelines()
        logger.info("Reloaded the widget before termination")
    }

    private func handleQueueStateChange(_ state: QueueState) {
        latestQueueState = state
        guard isPublishing else { return }
        publishQueueState(state, refreshingArtwork: false)
    }

    private func publishQueueState(_ state: QueueState, refreshingArtwork: Bool) {
        latestQueueState = state
        queueGeneration &+= 1
        let generation = queueGeneration

        queuePayloadTask?.cancel()

        // Persist a complete queue snapshot synchronously. Reuse only artwork keys
        // already associated with the same IDs so a new track never inherits stale
        // artwork while the cache actor resolves files.
        let persistedArtworkKeys = persistedArtworkKeys(for: state)
        let changed = applyQueuePayload(state, artworkKeys: persistedArtworkKeys)
        recordChange(changed)

        let task = makeArtworkEnrichmentTask(
            for: state,
            generation: generation,
            refreshingArtwork: refreshingArtwork
        )
        queuePayloadTask = task
    }

    // MARK: - Sync Methods

    /// Starts publishing once the audio engine has initialized and restored the
    /// persisted queue (or failed to), and publishes the current state. Later
    /// calls do nothing.
    public func activate() {
        guard !isPublishing else { return }
        isPublishing = true
        let refreshingArtwork = artworkRefreshPending
        artworkRefreshPending = false
        logger.info("Widget publishing activated")
        publishQueueState(queueStateProvider(), refreshingArtwork: refreshingArtwork)
    }

    /// Perform a full, awaited sync of current state to App Group.
    /// App Intents use this after mutating playback or queue state.
    /// - Parameter refreshingArtwork: Re-read the current track's artwork even
    ///   when a thumbnail exists, after the library's artwork changed.
    public func syncCurrentState(refreshingArtwork: Bool = false) async {
        if !isPublishing {
            // Before activation only an intent's sync may start publishing: it
            // follows a playback action on the ready engine, and an intent can
            // launch the app without the launch task that calls activate(). An
            // artwork refresh (for example an enrichment revision during launch)
            // waits for activation, which replays it.
            if refreshingArtwork {
                artworkRefreshPending = true
            }
            guard !refreshingArtwork, isEngineReady() else { return }
            isPublishing = true
        }
        let refreshesArtwork = refreshingArtwork || artworkRefreshPending
        artworkRefreshPending = false
        isSyncing = true
        defer {
            isSyncing = false
            lastSyncDate = Date()
        }

        let currentQueueState = queueStateProvider()
        latestQueueState = currentQueueState
        queueGeneration &+= 1
        let generation = queueGeneration

        queuePayloadTask?.cancel()

        let persistedArtworkKeys = persistedArtworkKeys(for: currentQueueState)
        let changed = applyQueuePayload(
            currentQueueState,
            artworkKeys: persistedArtworkKeys
        )
        recordChange(changed)

        let task = makeArtworkEnrichmentTask(
            for: currentQueueState,
            generation: generation,
            refreshingArtwork: refreshesArtwork
        )
        queuePayloadTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        logger.info("Full widget state sync completed")
    }

    // MARK: - Queue Payloads

    private func applyQueuePayload(
        _ queueState: QueueState,
        artworkKeys: Set<String>
    ) -> Bool {
        let playbackState = createWidgetPlaybackState(
            from: playbackStateProvider(),
            queueState: queueState
        )
        let currentTrackInfo = queueState.currentTrack.map {
            makeTrackInfo(from: $0, artworkKeys: artworkKeys)
        }
        let upNextTracks = queueState.remainingTracks.prefix(5).map {
            makeTrackInfo(from: $0, artworkKeys: artworkKeys)
        }

        let playbackChanged = appGroupManager.updatePlaybackState(playbackState)
        let trackChanged = appGroupManager.updateTrackInfo(currentTrackInfo)
        let upNextChanged = appGroupManager.updateUpNextTracks(Array(upNextTracks))
        return playbackChanged || trackChanged || upNextChanged
    }

    private func makeArtworkEnrichmentTask(
        for queueState: QueueState,
        generation: UInt,
        refreshingArtwork: Bool = false
    ) -> Task<Void, Never> {
        let artworkCache = artworkCache
        let artworkDataProvider = artworkDataProvider
        let trackIds = Array(
            ([queueState.currentTrack].compactMap { $0 }
                + Array(queueState.remainingTracks.prefix(5))).map(\.id)
        )

        return Task { @MainActor [weak self] in
            let cachedKeys = await artworkCache.existingArtworkKeys(for: trackIds)
            guard !Task.isCancelled else { return }

            if let self, self.queueGeneration == generation {
                self.recordChange(
                    self.applyQueuePayload(queueState, artworkKeys: cachedKeys)
                )
            } else {
                return
            }

            guard let currentTrack = queueState.currentTrack,
                  let artworkDataProvider
            else {
                return
            }
            let currentKey = currentTrack.id.uuidString
            let hasCachedArtwork = cachedKeys.contains(currentKey)
            // An artwork revision can replace or remove the cover behind an
            // existing thumbnail, so a refresh re-reads it.
            guard refreshingArtwork || !hasCachedArtwork else { return }

            guard let artworkData = await artworkDataProvider(currentTrack.id) else {
                // The track no longer has artwork; drop the stale thumbnail.
                guard refreshingArtwork, hasCachedArtwork, !Task.isCancelled else { return }
                await artworkCache.removeArtwork(forTrackIds: [currentTrack.id])
                guard !Task.isCancelled, let self, self.queueGeneration == generation else { return }
                var remainingKeys = cachedKeys
                remainingKeys.remove(currentKey)
                self.recordChange(
                    self.applyQueuePayload(queueState, artworkKeys: remainingKeys)
                )
                return
            }
            guard !Task.isCancelled else { return }

            do {
                guard let artworkKey = try await artworkCache.storeArtworkData(
                    artworkData,
                    forTrackId: currentTrack.id
                ) else {
                    return
                }
                try Task.checkCancellation()

                guard let self, self.queueGeneration == generation else { return }
                var resolvedKeys = cachedKeys
                resolvedKeys.insert(artworkKey)
                let payloadChanged = self.applyQueuePayload(queueState, artworkKeys: resolvedKeys)
                // A replaced thumbnail keeps its key, so the payload can be
                // unchanged while the image is new; the widget must still redraw.
                self.recordChange(payloadChanged || hasCachedArtwork)
            } catch is CancellationError {
                // A newer queue event owns the payload now.
            } catch {
                self?.logger.error(
                    "Failed to cache widget artwork: \(error.localizedDescription, privacy: .private)"
                )
            }
        }
    }

    // MARK: - Artwork Cleanup

    /// Deletes thumbnails of tracks that left the library.
    /// - Parameter existingTrackIds: Returns which of the given IDs are still in
    ///   the library. It runs on the main actor in bounded batches; when it
    ///   throws, nothing is deleted.
    public func removeOrphanedArtwork(
        existingTrackIds: @MainActor ([UUID]) throws -> Set<UUID>
    ) async {
        let cachedTrackIds = await artworkCache.cachedTrackIds()
        var orphanedTrackIds = Set<UUID>()
        for start in stride(from: 0, to: cachedTrackIds.count, by: Self.orphanLookupBatchSize) {
            guard !Task.isCancelled else { return }
            let batch = Array(
                cachedTrackIds[start ..< min(start + Self.orphanLookupBatchSize, cachedTrackIds.count)]
            )
            do {
                orphanedTrackIds.formUnion(Set(batch).subtracting(try existingTrackIds(batch)))
            } catch {
                logger.error(
                    "Skipped widget artwork cleanup: \(error.localizedDescription, privacy: .private)"
                )
                return
            }
            await Task.yield()
        }

        // Never remove a thumbnail the widget is showing.
        orphanedTrackIds.subtract(
            ([latestQueueState.currentTrack].compactMap { $0 }
                + Array(latestQueueState.remainingTracks.prefix(5))).map(\.id)
        )
        guard !orphanedTrackIds.isEmpty, !Task.isCancelled else { return }
        await artworkCache.removeArtwork(forTrackIds: orphanedTrackIds)
        logger.info("Removed \(orphanedTrackIds.count, privacy: .public) orphaned widget thumbnails")
    }

    private func persistedArtworkKeys(for queueState: QueueState) -> Set<String> {
        let relevantTrackIds = Set(
            ([queueState.currentTrack].compactMap { $0 }
                + Array(queueState.remainingTracks.prefix(5))).map(\.id)
        )

        var keys = Set<String>()
        let persistedTracks = [appGroupManager.loadTrackInfo()].compactMap { $0 }
            + appGroupManager.loadUpNextTracks()

        for track in persistedTracks
            where relevantTrackIds.contains(track.id) {
            if let artworkKey = track.artworkKey {
                keys.insert(artworkKey)
            }
        }
        return keys
    }

    private func makeTrackInfo(
        from track: AudioTrack,
        artworkKeys: Set<String>
    ) -> WidgetTrackInfo {
        let artworkKey = track.id.uuidString
        return WidgetTrackInfo(
            id: track.id,
            title: track.title,
            artist: track.artist,
            album: track.album,
            duration: track.duration,
            artworkKey: artworkKeys.contains(artworkKey) ? artworkKey : nil,
            audioFormat: track.audioFormat,
            isLossless: track.format.isLossless
        )
    }

    private func createWidgetPlaybackState(
        from state: PlaybackState,
        queueState: QueueState
    ) -> WidgetPlaybackState {
        let repeatModeString = switch queueState.repeatMode {
        case .none: "none"
        case .one: "one"
        case .all: "all"
        }

        return WidgetPlaybackState(
            isPlaying: state.isPlaying,
            currentTime: widgetPosition(for: state, queueState: queueState),
            duration: state.duration ?? 0,
            shuffleEnabled: queueState.shuffleMode.isActive,
            repeatMode: repeatModeString,
            hasNext: queueState.hasManualNext,
            hasPrevious: queueState.hasPrevious,
            timestamp: Date(),
            playbackRate: state.isPlaying ? Float(playbackRateProvider()) : 0.0
        )
    }

    /// A track restored at launch stays idle until its first play, which resumes
    /// at the persisted position, so the widget shows that position, not 0:00.
    private func widgetPosition(for state: PlaybackState, queueState: QueueState) -> TimeInterval {
        if let currentTime = state.currentTime {
            return currentTime
        }
        guard case .idle = state, queueState.currentTrack != nil else { return 0 }
        return max(queueState.lastPlaybackPosition, 0)
    }

    // MARK: - Reload Debounce

    private func recordChange(_ changed: Bool) {
        guard changed else { return }
        lastSyncDate = Date()
        scheduleWidgetReload()
    }

    private func scheduleWidgetReload() {
        reloadGeneration &+= 1
        hasPendingReload = true
        let generation = reloadGeneration
        let reloadDelay = reloadDelay
        let appGroupManager = appGroupManager

        reloadDebounceTask?.cancel()
        reloadDebounceTask = Task { @MainActor [weak self] in
            do {
                try await reloadDelay()
                try Task.checkCancellation()
            } catch {
                return
            }

            guard let self, self.reloadGeneration == generation else { return }
            self.hasPendingReload = false
            appGroupManager.reloadWidgetTimelines()
        }
    }

    // MARK: - Test Synchronization

    func waitForPendingQueueUpdate() async {
        let task = queuePayloadTask
        await task?.value
    }

    func waitForPendingReload() async {
        let task = reloadDebounceTask
        await task?.value
    }
}
