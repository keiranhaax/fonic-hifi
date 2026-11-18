//
//  AudioQueueManager.swift
//  Fonic HiFi
//
//  Created by Claude on 5/27/25.
//

import Combine
import Foundation
import Observation
import OSLog

/// Main actor class that manages the audio playback queue
@MainActor
@Observable
public final class AudioQueueManager: AudioQueue {
    private let logger = Log.logger(.audioQueueManager)

    // MARK: - Published Properties

    /// All tracks in the queue
    public private(set) var tracks: [AudioTrack] = [] {
        didSet { unsavedParts.insert(.body) }
    }

    /// Current playing index
    public private(set) var currentIndex: Int?

    /// Shuffle mode setting
    public var shuffleMode: QueueShuffleMode = .off {
        didSet {
            beginQueueStateMutation()
            defer { endQueueStateMutation() }

            if shuffleMode != oldValue {
                unsavedParts.insert(.body)
                handleShuffleModeChange(from: oldValue, to: shuffleMode)
                delegate?.audioQueue(self, didChangeShuffleMode: shuffleMode)
                markQueueStateEmissionPending()
            }
        }
    }

    /// Repeat mode setting
    public var repeatMode: QueueRepeatMode = .none {
        didSet {
            beginQueueStateMutation()
            defer { endQueueStateMutation() }

            if repeatMode != oldValue {
                unsavedParts.insert(.body)
                updateNavigationState()
                delegate?.audioQueue(self, didChangeRepeatMode: repeatMode)
                markQueueStateEmissionPending()
            }
        }
    }

    /// Playback history
    public private(set) var history: [AudioTrack] = [] {
        didSet { unsavedParts.insert(.history) }
    }

    /// Most recently persisted playback position for force-quit resume.
    private var lastPlaybackPosition: TimeInterval = 0

    // MARK: - Private Properties

    /// Canonical track order. While shuffle is off it mirrors `tracks`; while
    /// shuffle is on, `tracks` is the traversal order and this is the order
    /// restored when shuffle is turned off.
    private var originalOrder: [AudioTrack] = [] {
        didSet { unsavedParts.insert(.body) }
    }

    /// Persisted records changed since the last save request. Selection and
    /// position (the cursor) go with every save, so only the large records
    /// are tracked; navigation then never rewrites the queue body.
    @ObservationIgnored
    private var unsavedParts: QueuePersistenceParts = []

    /// Current shuffle sequence
    private var shuffleSequence: [Int] = []

    /// Source of every shuffle permutation. Each regeneration draws fresh
    /// values, so equal-length queues never reuse an earlier permutation.
    @ObservationIgnored
    private var randomNumberGenerator: any RandomNumberGenerator = SystemRandomNumberGenerator()

    /// Whether navigation state is dirty and needs recalculation
    private var navigationStateDirty = true

    /// Cached navigation state
    private var _hasNext = false
    private var _hasPrevious = false

    /// Maximum history size (default 50)
    private let maxHistorySize: Int

    /// Queue persistence owner. Automatic writes are coalesced and performed off MainActor.
    @ObservationIgnored
    private let queueStatePersister: any QueueStatePersisting

    /// Queue delegate for change notifications
    public weak var delegate: AudioQueueDelegate?

    /// Emits one immutable final snapshot for each logical queue-state mutation.
    @ObservationIgnored
    private let queueStateSubject = PassthroughSubject<QueueState, Never>()

    @ObservationIgnored
    private var queueStateMutationDepth = 0

    @ObservationIgnored
    private var queueStateEmissionPending = false

    @ObservationIgnored
    private var queueStatePersistenceSuppressionDepth = 0

    @ObservationIgnored
    private var restoredFallbackNeedsPersistence = false

    /// Logical mutations committed so far, so a restore can tell whether
    /// the queue changed while it loaded.
    @ObservationIgnored
    private var committedMutationCount: UInt = 0

    /// Restores whose load is running. Saves wait for them, so an edit made
    /// meanwhile cannot replace the stored queue before it has been read.
    @ObservationIgnored
    private var restoreLoadsInFlight = 0

    @ObservationIgnored
    private var saveDeferredByRestore = false

    /// The entry a navigation is starting but has not committed yet. See
    /// `beginNavigation(to:)`.
    @ObservationIgnored
    private var pendingNavigationEntryID: UUID?

    // MARK: - Computed Properties

    /// Current track being played
    public var currentTrack: AudioTrack? {
        guard let index = currentIndex,
              index >= 0, index < tracks.count else { return nil }
        return tracks[index]
    }

    /// Whether there is a next track available
    public var hasNext: Bool {
        updateNavigationStateIfNeeded()
        return _hasNext
    }

    /// Whether there is a previous track available
    public var hasPrevious: Bool {
        updateNavigationStateIfNeeded()
        return _hasPrevious
    }

    /// Current queue state snapshot
    public var queueState: QueueState {
        updateNavigationStateIfNeeded()
        return QueueState(
            tracks: tracks,
            originalTracks: originalOrder,
            currentIndex: currentIndex,
            shuffleMode: shuffleMode,
            repeatMode: repeatMode,
            hasNext: _hasNext,
            hasPrevious: _hasPrevious,
            history: history,
            shuffleSequence: shuffleMode.isActive ? shuffleSequence : nil,
            timestamp: Date(),
            lastPlaybackPosition: lastPlaybackPosition
        )
    }

    /// A mutation-only queue-state stream. Read `queueState` separately when an initial value is needed.
    public var queueStatePublisher: AnyPublisher<QueueState, Never> {
        queueStateSubject.eraseToAnyPublisher()
    }

    // MARK: - Initialization

    public init(
        maxHistorySize: Int = 50,
        delegate: AudioQueueDelegate? = nil,
        queueStateSuiteName: String? = nil
    ) {
        self.maxHistorySize = maxHistorySize
        self.delegate = delegate
        queueStatePersister = UserDefaultsQueueStatePersister(suiteName: queueStateSuiteName)
    }

    init(
        maxHistorySize: Int = 50,
        delegate: AudioQueueDelegate? = nil,
        queueStatePersister: any QueueStatePersisting,
        randomNumberGenerator: any RandomNumberGenerator = SystemRandomNumberGenerator()
    ) {
        self.maxHistorySize = maxHistorySize
        self.delegate = delegate
        self.queueStatePersister = queueStatePersister
        self.randomNumberGenerator = randomNumberGenerator
    }

    // MARK: - Queue Operations

    public func enqueue(tracks newTracks: [AudioTrack]) {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        guard !newTracks.isEmpty else { return }

        // Appends to the end of the play order in both modes. While shuffled
        // the existing traversal (played portion and Up Next) keeps its order.
        let entries = distinctEntries(newTracks, alongside: tracks)
        tracks.append(contentsOf: entries)
        originalOrder.append(contentsOf: entries)
        if shuffleMode.isActive {
            shuffleSequence = Array(tracks.indices)
        }

        markNavigationStateDirty()
        notifyTracksChanged()
        recordQueueMutation("enqueue", extra: [
            "delta": "\(newTracks.count)"
        ])
        markQueueStateEmissionPending()
    }

    public func enqueueNext(tracks newTracks: [AudioTrack]) {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        guard !newTracks.isEmpty else { return }

        let insertIndex = currentIndex.map { $0 + 1 } ?? 0
        insert(tracks: newTracks, at: insertIndex)
        recordQueueMutation("enqueueNext", extra: [
            "delta": "\(newTracks.count)",
            "index": "\(insertIndex)"
        ])
    }

    public func enqueueLater(tracks newTracks: [AudioTrack]) {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        enqueue(tracks: newTracks)
    }

    @discardableResult
    public func remove(at index: Int) -> AudioTrack? {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        guard index >= 0, index < tracks.count else { return nil }
        let previousCurrentEntryID = currentTrack?.entryID

        let removedTrack = tracks.remove(at: index)

        // Update original order
        if shuffleMode.isActive {
            if let originalIndex = originalOrder.firstIndex(where: { $0.entryID == removedTrack.entryID }) {
                originalOrder.remove(at: originalIndex)
            }
        } else {
            originalOrder = tracks
        }

        // Adjust current index if needed
        if let current = currentIndex {
            if index == current {
                // Removed current track, keep same index but track will change
                if tracks.isEmpty {
                    currentIndex = nil
                } else if current >= tracks.count {
                    currentIndex = tracks.count - 1
                }
                notifyCurrentTrackChanged()
            } else if index < current {
                // Removed track before current, shift index down
                currentIndex = current - 1
                notifyCurrentTrackChanged()
            }
        }

        if previousCurrentEntryID != currentTrack?.entryID {
            lastPlaybackPosition = 0
        }

        // Removal keeps the remaining traversal order; it never reshuffles.
        if shuffleMode.isActive {
            shuffleSequence = Array(tracks.indices)
        }

        markNavigationStateDirty()
        notifyTracksChanged()

        recordQueueMutation("remove", extra: [
            "index": "\(index)"
        ])
        markQueueStateEmissionPending()

        return removedTrack
    }

    @discardableResult
    public func remove(track: AudioTrack) -> Bool {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        guard let index = tracks.firstIndex(where: { $0.entryID == track.entryID }) else { return false }
        remove(at: index)
        return true
    }

    public func removeRemaining(at offsets: IndexSet) {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        let baseIndex = currentIndex.map { $0 + 1 } ?? 0
        var remaining = Array(tracks.dropFirst(baseIndex))
        let sortedOffsets = offsets.sorted()

        guard !sortedOffsets.isEmpty,
              sortedOffsets.allSatisfy(remaining.indices.contains) else { return }

        let removedEntryIDs = Set(sortedOffsets.map { remaining[$0].entryID })
        for offset in sortedOffsets.reversed() {
            remaining.remove(at: offset)
        }

        if shuffleMode.isActive {
            tracks = Array(tracks.prefix(baseIndex)) + remaining
            originalOrder.removeAll { removedEntryIDs.contains($0.entryID) }
            finishShuffledRemainingEdit()
        } else {
            replaceQueue(with: Array(tracks.prefix(baseIndex)) + remaining, startIndex: currentIndex)
        }
    }

    public func move(from fromIndex: Int, to toIndex: Int) {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        guard fromIndex >= 0, fromIndex < tracks.count,
              toIndex >= 0, toIndex < tracks.count,
              fromIndex != toIndex else { return }

        let track = tracks.remove(at: fromIndex)
        tracks.insert(track, at: toIndex)

        // Update current index if needed
        if let current = currentIndex {
            if fromIndex == current {
                currentIndex = toIndex
                notifyCurrentTrackChanged()
            } else if fromIndex < current, toIndex >= current {
                currentIndex = current - 1
                notifyCurrentTrackChanged()
            } else if fromIndex > current, toIndex <= current {
                currentIndex = current + 1
                notifyCurrentTrackChanged()
            }
        }

        // While shuffled a move edits the traversal only (canonical order is
        // unchanged); otherwise the canonical order mirrors the new play order.
        if shuffleMode.isActive {
            shuffleSequence = Array(tracks.indices)
        } else {
            originalOrder = tracks
        }

        markNavigationStateDirty()
        notifyTracksChanged()

        recordQueueMutation("move", extra: [
            "from": "\(fromIndex)",
            "to": "\(toIndex)"
        ])
        markQueueStateEmissionPending()
    }

    public func moveRemaining(fromOffsets source: IndexSet, toOffset destination: Int) {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        let baseIndex = currentIndex.map { $0 + 1 } ?? 0
        let remaining = Array(tracks.dropFirst(baseIndex))
        let sortedOffsets = source.sorted()

        guard !sortedOffsets.isEmpty,
              destination >= 0, destination <= remaining.count,
              sortedOffsets.allSatisfy(remaining.indices.contains) else { return }

        let movingTracks = sortedOffsets.map { remaining[$0] }
        var reorderedRemaining = remaining
        for offset in sortedOffsets.reversed() {
            reorderedRemaining.remove(at: offset)
        }

        let removedBeforeDestination = sortedOffsets.filter { $0 < destination }.count
        let insertionIndex = destination - removedBeforeDestination
        reorderedRemaining.insert(contentsOf: movingTracks, at: insertionIndex)

        let reorderedTracks = Array(tracks.prefix(baseIndex)) + reorderedRemaining
        if shuffleMode.isActive {
            tracks = reorderedTracks
            finishShuffledRemainingEdit()
        } else {
            replaceQueue(with: reorderedTracks, startIndex: currentIndex)
        }
    }

    public func clear() {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        let hadVisibleQueueState = !tracks.isEmpty ||
            !originalOrder.isEmpty ||
            !shuffleSequence.isEmpty ||
            currentIndex != nil

        tracks.removeAll()
        originalOrder.removeAll()
        shuffleSequence.removeAll()
        currentIndex = nil
        lastPlaybackPosition = 0

        markNavigationStateDirty()
        notifyTracksChanged()
        notifyCurrentTrackChanged()

        recordQueueMutation("clear")
        if hadVisibleQueueState {
            markQueueStateEmissionPending()
        }
    }

    /// Updates the favorite flag every entry of `trackID` carries, in the
    /// queue, its canonical order, and history. Entries capture the flag
    /// when they are queued, so call this whenever the library flag changes;
    /// otherwise returning to the track shows the value from enqueue time.
    public func setFavorite(_ isFavorite: Bool, forTrackID trackID: UUID) {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        func stale(_ entries: [AudioTrack]) -> [Int] {
            entries.indices.filter { entries[$0].id == trackID && entries[$0].isFavorite != isFavorite }
        }
        let staleTracks = stale(tracks)
        let staleOriginal = stale(originalOrder)
        let staleHistory = stale(history)
        guard !staleTracks.isEmpty || !staleOriginal.isEmpty || !staleHistory.isEmpty else { return }

        for index in staleTracks {
            tracks[index].isFavorite = isFavorite
        }
        for index in staleOriginal {
            originalOrder[index].isFavorite = isFavorite
        }
        for index in staleHistory {
            history[index].isFavorite = isFavorite
        }
        markQueueStateEmissionPending()
    }

    public func clearHistory() {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        guard !history.isEmpty else { return }
        history.removeAll()
        markQueueStateEmissionPending()
    }

    // MARK: - Navigation

    /// Returns the next track without changing queue state or persistence.
    /// Playback callers use this to prepare audio before committing a queue
    /// transition, so a failed load/play cannot advance the persisted queue.
    public func peekNext() -> AudioTrack? {
        peekNext(using: repeatMode)
    }

    /// Returns the next manually-requested track without changing queue state.
    public func peekNextManually() -> AudioTrack? {
        peekNext(using: repeatMode.manualNavigationMode)
    }

    /// Returns the next natural-completion track without changing queue state.
    public func peekNextAfterCompletion() -> AudioTrack? {
        peekNext(using: repeatMode)
    }

    /// Returns the natural-completion successor for a specific queued track.
    /// Playback uses this before the new selection is committed as current.
    /// The track resolves to the entry a navigation is starting, else the
    /// current entry, else its first entry, so a track queued twice gets the
    /// successor of the copy that is actually playing.
    public func peekNextAfterCompletion(after trackID: UUID) -> AudioTrack? {
        guard let index = ownerIndex(forTrackID: trackID),
              let nextIndex = repeatMode.nextIndex(from: index, queueCount: tracks.count),
              tracks.indices.contains(nextIndex)
        else {
            return nil
        }
        return tracks[nextIndex]
    }

    /// Returns the previous manually-requested track without changing queue state.
    public func peekPreviousManually() -> AudioTrack? {
        guard let index = calculatePreviousIndex(using: repeatMode.manualNavigationMode),
              tracks.indices.contains(index)
        else {
            return nil
        }
        return tracks[index]
    }

    /// Commits a previously peeked next entry after playback has succeeded.
    /// The expected current entry prevents a stale async playback request
    /// from overwriting a newer queue mutation.
    @discardableResult
    public func commitNext(
        _ track: AudioTrack,
        expectedCurrentEntryID: UUID?
    ) -> Bool {
        commitNavigation(
            to: track,
            expectedCurrentEntryID: expectedCurrentEntryID,
            addCurrentToHistory: true,
            action: "next"
        )
    }

    /// Commits a previously peeked previous entry after playback has succeeded.
    @discardableResult
    public func commitPrevious(
        _ track: AudioTrack,
        expectedCurrentEntryID: UUID?
    ) -> Bool {
        commitNavigation(
            to: track,
            expectedCurrentEntryID: expectedCurrentEntryID,
            addCurrentToHistory: false,
            action: "previous"
        )
    }

    /// Marks `entry` as the target of a navigation that playback is starting
    /// but the queue has not committed yet. Playback prepares the gapless
    /// successor of the track it starts before the commit, through
    /// `peekNextAfterCompletion(after:)`, and with a track queued twice only
    /// the entry tells which copy is starting.
    func beginNavigation(to entry: AudioTrack) {
        pendingNavigationEntryID = entry.entryID
    }

    /// Clears the mark from `beginNavigation(to:)` unless a newer navigation
    /// replaced it.
    func endNavigation(to entry: AudioTrack) {
        guard pendingNavigationEntryID == entry.entryID else { return }
        pendingNavigationEntryID = nil
    }

    public func next() -> AudioTrack? {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        return advanceToNext(using: repeatMode)
    }

    /// Advances for an explicit user skip, which escapes repeat-one.
    public func nextManually() -> AudioTrack? {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        return advanceToNext(using: repeatMode.manualNavigationMode)
    }

    private func advanceToNext(using navigationRepeatMode: QueueRepeatMode) -> AudioTrack? {
        let nextIndex = calculateNextIndex(using: navigationRepeatMode)
        guard let index = nextIndex else { return nil }

        // Add current track to history before moving
        if let currentTrack {
            addToHistory(track: currentTrack)
        }

        setCurrentIndex(index)
        recordQueueMutation("next")
        return currentTrack
    }

    private func peekNext(using navigationRepeatMode: QueueRepeatMode) -> AudioTrack? {
        guard let index = calculateNextIndex(using: navigationRepeatMode),
              tracks.indices.contains(index)
        else {
            return nil
        }
        return tracks[index]
    }

    @discardableResult
    private func commitNavigation(
        to track: AudioTrack,
        expectedCurrentEntryID: UUID?,
        addCurrentToHistory: Bool,
        action: String
    ) -> Bool {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        // Entries, not tracks: with a track queued twice, resolving by track
        // would commit the earlier copy and replay everything after it.
        guard currentTrack?.entryID == expectedCurrentEntryID,
              let index = tracks.firstIndex(where: { $0.entryID == track.entryID })
        else {
            return false
        }

        if addCurrentToHistory, let currentTrack, currentTrack.entryID != track.entryID {
            addToHistory(track: currentTrack)
        }

        guard setCurrentIndex(index) else { return false }
        recordQueueMutation(action)
        markQueueStateEmissionPending()
        return true
    }

    public func previous() -> AudioTrack? {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        return moveToPrevious(using: repeatMode)
    }

    /// Moves backward for an explicit user skip, which escapes repeat-one.
    public func previousManually() -> AudioTrack? {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        return moveToPrevious(using: repeatMode.manualNavigationMode)
    }

    private func moveToPrevious(using navigationRepeatMode: QueueRepeatMode) -> AudioTrack? {
        let previousIndex = calculatePreviousIndex(using: navigationRepeatMode)
        guard let index = previousIndex else { return nil }

        setCurrentIndex(index)
        recordQueueMutation("previous")
        return currentTrack
    }

    @discardableResult
    public func setCurrentIndex(_ index: Int?) -> Bool {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        guard index != currentIndex else { return true }

        if let index {
            guard index >= 0, index < tracks.count else { return false }
        }

        let previousCurrentEntryID = currentTrack?.entryID
        currentIndex = index
        if previousCurrentEntryID != currentTrack?.entryID {
            lastPlaybackPosition = 0
        }
        markNavigationStateDirty()
        notifyCurrentTrackChanged()
        markQueueStateEmissionPending()
        return true
    }

    @discardableResult
    public func setCurrentTrack(_ track: AudioTrack?) -> Bool {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        guard let track else {
            return setCurrentIndex(nil)
        }

        // A queued entry is selected exactly.
        if let index = tracks.firstIndex(where: { $0.entryID == track.entryID }) {
            return setCurrentIndex(index)
        }

        // A library selection carries no entry: keep the current entry when
        // it already plays that track, otherwise select the track's first entry.
        if let currentTrack, currentTrack.id == track.id {
            return true
        }
        if let index = tracks.firstIndex(where: { $0.id == track.id }) {
            return setCurrentIndex(index)
        }

        // Track not in queue - append it to the end of the play order and
        // select that entry. Appending never reorders the existing traversal,
        // so the selection is the appended track even while shuffled.
        enqueue(track: track)
        return setCurrentIndex(tracks.count - 1)
    }

    /// Installs a launch fallback without replacing a persisted queue that may
    /// only be temporarily unavailable. The fallback becomes durable once the
    /// user successfully resumes playback.
    @discardableResult
    func restoreFallbackTrack(_ track: AudioTrack) -> Bool {
        queueStatePersistenceSuppressionDepth += 1
        defer { queueStatePersistenceSuppressionDepth -= 1 }

        let didRestore = setCurrentTrack(track)
        if didRestore {
            restoredFallbackNeedsPersistence = true
        }
        return didRestore
    }

    func commitRestoredFallbackIfNeeded() {
        guard restoredFallbackNeedsPersistence else { return }
        restoredFallbackNeedsPersistence = false
        queueStatePersister.requestSave(queueState, parts: takeUnsavedParts())
    }

    // MARK: - Queue Manipulation

    public func replaceQueue(with newTracks: [AudioTrack], startIndex: Int?) {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        let previousCurrentEntryID = currentTrack?.entryID
        let entries = distinctEntries(newTracks, alongside: [])
        tracks = entries
        originalOrder = entries
        currentIndex = startIndex.flatMap { entries.indices.contains($0) ? $0 : nil }

        if shuffleMode.isActive {
            updateShuffleSequence()
        }
        if previousCurrentEntryID != currentTrack?.entryID {
            lastPlaybackPosition = 0
        }

        markNavigationStateDirty()
        notifyTracksChanged()
        notifyCurrentTrackChanged()

        recordQueueMutation("replace", extra: [
            "size": "\(newTracks.count)",
            "startIndex": startIndex.map(String.init) ?? "nil"
        ])
        markQueueStateEmissionPending()
    }

    public func insert(tracks newTracks: [AudioTrack], at index: Int) {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        guard !newTracks.isEmpty else { return }
        guard index >= 0, index <= tracks.count else { return }

        let entries = distinctEntries(newTracks, alongside: tracks)
        if shuffleMode.isActive {
            // The traversal gets the tracks exactly at `index` and nothing else
            // moves. Canonically they follow the traversal predecessor (for
            // Play Next, the current track), so turning shuffle off keeps them
            // next to the track they were queued after.
            let canonicalIndex = canonicalInsertionIndex(forTraversalIndex: index)
            originalOrder.insert(contentsOf: entries, at: canonicalIndex)
            tracks.insert(contentsOf: entries, at: index)
            shuffleSequence = Array(tracks.indices)
        } else {
            tracks.insert(contentsOf: entries, at: index)
            originalOrder = tracks
        }

        // Adjust current index if needed
        if let current = currentIndex, index <= current {
            currentIndex = current + newTracks.count
            notifyCurrentTrackChanged()
        }

        markNavigationStateDirty()
        notifyTracksChanged()

        recordQueueMutation("insert", extra: [
            "delta": "\(newTracks.count)",
            "index": "\(index)"
        ])
        markQueueStateEmissionPending()
    }

    public func shuffle() {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        let previousEntryIDs = tracks.map(\.entryID)
        let previousSequence = shuffleSequence
        shuffleMode = shuffleMode.isActive ? shuffleMode : .random
        updateShuffleSequence()
        recordQueueMutation("shuffle", extra: [
            "mode": shuffleMode.description
        ])
        if tracks.map(\.entryID) != previousEntryIDs || shuffleSequence != previousSequence {
            markQueueStateEmissionPending()
        }
    }

    public func restoreOrder() {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        guard shuffleMode.isActive else { return }

        // Preserve current track
        let preservedTrack = currentTrack

        // Restoring shuffle mode to off will invoke restoreOriginalOrder()
        shuffleMode = .off

        // Re-select the preserved track once original ordering is restored
        if let track = preservedTrack {
            currentIndex = tracks.firstIndex { $0.entryID == track.entryID }
        } else {
            currentIndex = nil
        }

        markNavigationStateDirty()
        notifyTracksChanged()
        notifyCurrentTrackChanged()

        recordQueueMutation("restoreOrder")
    }

    /// Runs `body` as one logical mutation, so observers and persistence
    /// see one final snapshot for a compound queue edit.
    func performAsOneMutation(_ body: () -> Void) {
        beginQueueStateMutation()
        defer { endQueueStateMutation() }
        body()
    }

    // MARK: - Private Methods

    private func beginQueueStateMutation() {
        queueStateMutationDepth += 1
    }

    private func endQueueStateMutation() {
        precondition(queueStateMutationDepth > 0, "Unbalanced queue-state mutation scope")
        queueStateMutationDepth -= 1

        guard queueStateMutationDepth == 0 else { return }

        guard queueStateEmissionPending else { return }
        queueStateEmissionPending = false
        committedMutationCount &+= 1
        let finalState = queueState
        queueStateSubject.send(finalState)
        guard queueStatePersistenceSuppressionDepth == 0 else { return }
        guard restoreLoadsInFlight == 0 else {
            saveDeferredByRestore = true
            return
        }
        saveDeferredByRestore = false
        restoredFallbackNeedsPersistence = false
        queueStatePersister.requestSave(finalState, parts: takeUnsavedParts())
    }

    /// Saves edits whose write waited for a restore that found nothing.
    private func saveChangesDeferredByRestoreIfNeeded() {
        guard saveDeferredByRestore,
              restoreLoadsInFlight == 0,
              queueStatePersistenceSuppressionDepth == 0
        else {
            return
        }
        saveDeferredByRestore = false
        restoredFallbackNeedsPersistence = false
        queueStatePersister.requestSave(queueState, parts: takeUnsavedParts())
    }

    /// The records to write now: every unsaved one plus the cursor.
    private func takeUnsavedParts() -> QueuePersistenceParts {
        let parts = unsavedParts.union(.cursor)
        unsavedParts = []
        return parts
    }

    private func markQueueStateEmissionPending() {
        queueStateEmissionPending = true
    }

    private func handleShuffleModeChange(from oldMode: QueueShuffleMode, to newMode: QueueShuffleMode) {
        if newMode.isActive, !oldMode.isActive {
            // Turning shuffle on
            updateShuffleSequence()
        } else if !newMode.isActive, oldMode.isActive {
            // Turning shuffle off - restore original order
            restoreOriginalOrder()
        } else if newMode.isActive, oldMode.isActive {
            // Changing shuffle type
            updateShuffleSequence()
        }

        markNavigationStateDirty()
    }

    /// Draws a fresh permutation of the canonical order with the current track
    /// first. Used when shuffle is turned on, its type changes, the queue is
    /// replaced, or a reshuffle is requested; incremental edits (enqueue,
    /// insert, remove, move) keep the existing traversal instead.
    private func updateShuffleSequence() {
        guard shuffleMode.isActive else {
            shuffleSequence.removeAll()
            return
        }

        let preservedTrack = currentTrack
        let preservedOriginalIndex = preservedTrack.flatMap { track in
            originalOrder.firstIndex { $0.entryID == track.entryID }
        }

        let sourceSequence = shuffleMode.generateShuffleSequence(
            trackCount: originalOrder.count,
            currentIndex: preservedOriginalIndex,
            tracks: originalOrder,
            using: &randomNumberGenerator,
        )

        // Reorder tracks according to shuffle sequence
        if !sourceSequence.isEmpty {
            let shuffledTracks = sourceSequence.compactMap { index in
                originalOrder.indices.contains(index) ? originalOrder[index] : nil
            }
            tracks = shuffledTracks

            if let preservedTrack,
               let preservedIndex = tracks.firstIndex(where: { $0.entryID == preservedTrack.entryID }) {
                currentIndex = preservedIndex
            } else {
                currentIndex = nil
            }
            shuffleSequence = Array(tracks.indices)
        } else {
            shuffleSequence.removeAll()
        }
    }

    private func restoreOriginalOrder() {
        let currentTrack = currentTrack
        tracks = originalOrder
        shuffleSequence.removeAll()

        // Find current track in original order
        if let track = currentTrack {
            currentIndex = tracks.firstIndex { $0.entryID == track.entryID }
        }
    }

    private func finishShuffledRemainingEdit() {
        shuffleSequence = Array(tracks.indices)
        markNavigationStateDirty()
        notifyTracksChanged()
        markQueueStateEmissionPending()
    }

    /// Canonical position for tracks inserted at `traversalIndex` while
    /// shuffled: directly after the canonical position of the traversal
    /// predecessor, or at the canonical start when there is none. Must be
    /// called before `tracks` is mutated.
    private func canonicalInsertionIndex(forTraversalIndex traversalIndex: Int) -> Int {
        guard traversalIndex > 0, tracks.indices.contains(traversalIndex - 1) else { return 0 }
        let predecessorEntryID = tracks[traversalIndex - 1].entryID
        guard let predecessorCanonicalIndex = originalOrder.firstIndex(where: { $0.entryID == predecessorEntryID }) else {
            return originalOrder.endIndex
        }
        return predecessorCanonicalIndex + 1
    }

    /// Entries as they will be stored. One whose identity is already queued,
    /// or repeated within `newTracks`, is added as a separate entry, so every
    /// queued entry stays distinct.
    private func distinctEntries(_ newTracks: [AudioTrack], alongside existing: [AudioTrack]) -> [AudioTrack] {
        var seenEntryIDs = Set(existing.map(\.entryID))
        return newTracks.map { track in
            if seenEntryIDs.insert(track.entryID).inserted {
                return track
            }
            let entry = track.asNewEntry()
            seenEntryIDs.insert(entry.entryID)
            return entry
        }
    }

    /// The entry playing `trackID` whose successor playback asks for: the
    /// entry a navigation is starting, else the current entry, else the
    /// track's first entry.
    private func ownerIndex(forTrackID trackID: UUID) -> Int? {
        if let pendingNavigationEntryID,
           let index = tracks.firstIndex(where: { $0.entryID == pendingNavigationEntryID }),
           tracks[index].id == trackID {
            return index
        }
        if let currentIndex, tracks.indices.contains(currentIndex), tracks[currentIndex].id == trackID {
            return currentIndex
        }
        return tracks.firstIndex { $0.id == trackID }
    }

    private func recordQueueMutation(_ action: String, extra: [String: String] = [:]) {
        var metadata = extra
        metadata["action"] = action
        metadata["size"] = "\(tracks.count)"
        Metrics.increment(.queueMutation, metadata: metadata)
    }

    /// `tracks` is the traversal order in both shuffle modes (`shuffleSequence`
    /// is the identity while shuffled), so navigation is plain index stepping
    /// under the repeat mode. This keeps natural completion, repeat-one, and
    /// `peekNextAfterCompletion(after:)` (the gapless successor) in agreement.
    private func calculateNextIndex(using navigationRepeatMode: QueueRepeatMode? = nil) -> Int? {
        (navigationRepeatMode ?? repeatMode).nextIndex(
            from: currentIndex,
            queueCount: tracks.count,
        )
    }

    private func calculatePreviousIndex(using navigationRepeatMode: QueueRepeatMode? = nil) -> Int? {
        (navigationRepeatMode ?? repeatMode).previousIndex(
            from: currentIndex,
            queueCount: tracks.count,
        )
    }

    private func updateNavigationState() {
        _hasNext = repeatMode.hasNext(
            currentIndex: currentIndex,
            queueCount: tracks.count,
            isShuffled: shuffleMode.isActive,
        )

        _hasPrevious = repeatMode.hasPrevious(
            currentIndex: currentIndex,
            queueCount: tracks.count,
            isShuffled: shuffleMode.isActive,
        )

        // More precise check based on actual next/previous calculation
        if !_hasNext {
            _hasNext = calculateNextIndex() != nil
        }

        if !_hasPrevious {
            _hasPrevious = calculatePreviousIndex() != nil
        }

        navigationStateDirty = false
    }

    private func updateNavigationStateIfNeeded() {
        if navigationStateDirty {
            updateNavigationState()
        }
    }

    private func markNavigationStateDirty() {
        navigationStateDirty = true
    }

    private func addToHistory(track: AudioTrack) {
        // Remove if already in history to avoid duplicates
        history.removeAll { $0.id == track.id }

        // Add to beginning
        history.insert(track, at: 0)

        // Trim to max size
        if history.count > maxHistorySize {
            history = Array(history.prefix(maxHistorySize))
        }

        delegate?.audioQueue(self, didAddToHistory: track)
        markQueueStateEmissionPending()
    }

    // MARK: - Persistence

    /// Save current queue state to persistence. Unless the queue itself
    /// changed since the last save, this writes only the small cursor
    /// record, so it is cheap enough to call on every pause or checkpoint.
    /// - Parameter playbackPosition: Current playback position in seconds (for resume)
    public func saveState(playbackPosition: TimeInterval = 0) async {
        lastPlaybackPosition = playbackPosition
        let state = QueueState(
            tracks: tracks,
            originalTracks: originalOrder,
            currentIndex: currentIndex,
            shuffleMode: shuffleMode,
            repeatMode: repeatMode,
            hasNext: hasNext,
            hasPrevious: hasPrevious,
            history: history,
            shuffleSequence: shuffleMode.isActive ? shuffleSequence : nil,
            timestamp: Date(),
            lastPlaybackPosition: playbackPosition
        )

        await queueStatePersister.save(state, parts: takeUnsavedParts())
    }

    /// Restore queue state from persistence. Entries queued while the stored
    /// queue loads are kept: they follow the restored entries in play order,
    /// as an Add to Queue made after the load would, and their selection is
    /// kept only when the stored queue has none.
    /// - Returns: true if state was restored, false otherwise
    @discardableResult
    public func restoreState() async -> Bool {
        let mutationsBeforeLoad = committedMutationCount
        restoreLoadsInFlight += 1
        let loadedState = await queueStatePersister.load()
        restoreLoadsInFlight -= 1

        guard let validatedState = loadedState, !validatedState.isEmpty else {
            saveChangesDeferredByRestoreIfNeeded()
            return false
        }

        beginQueueStateMutation()
        defer { endQueueStateMutation() }

        // Captured before the modes change, because changing them reorders
        // the entries currently queued.
        let queuedWhileLoading = committedMutationCount == mutationsBeforeLoad
            ? nil
            : (tracks: tracks, canonical: originalOrder, currentIndex: currentIndex)

        // Set modes before restoring tracks so shuffle observers cannot reorder persisted traversal.
        shuffleMode = validatedState.shuffleMode
        repeatMode = validatedState.repeatMode
        let restoredTracks = validatedState.tracks
        let restoredCanonical = validatedState.originalTracks ?? restoredTracks
        if let queuedWhileLoading {
            tracks = restoredTracks + queuedWhileLoading.tracks
            originalOrder = shuffleMode.isActive ? restoredCanonical + queuedWhileLoading.canonical : tracks
            currentIndex = validatedState.currentIndex
                ?? queuedWhileLoading.currentIndex.map { restoredTracks.count + $0 }
            lastPlaybackPosition = validatedState.currentIndex == nil ? 0 : validatedState.lastPlaybackPosition
        } else {
            tracks = restoredTracks
            originalOrder = restoredCanonical
            currentIndex = validatedState.currentIndex
            lastPlaybackPosition = validatedState.lastPlaybackPosition
        }
        shuffleSequence = shuffleMode.isActive ? Array(tracks.indices) : []

        // Restore history
        history = validatedState.history

        // Update navigation state
        markNavigationStateDirty()

        // Notify delegates
        notifyTracksChanged()
        notifyCurrentTrackChanged()
        markQueueStateEmissionPending()

        return true
    }

    /// Clear persisted queue state
    public func clearSavedState() async {
        await queueStatePersister.clear()
    }

    /// Waits for the current coalesced automatic write, primarily for lifecycle and test synchronization.
    public func flushPendingPersistence() async {
        await queueStatePersister.flush()
    }

    // MARK: - Notifications

    private func notifyTracksChanged() {
        delegate?.audioQueue(self, didUpdateTracks: tracks)
    }

    private func notifyCurrentTrackChanged() {
        delegate?.audioQueue(self, didChangeCurrentTrack: currentTrack, at: currentIndex)
    }
}

// MARK: - Debug Support

public extension AudioQueueManager {
    /// Get debug information about the queue state
    var debugInfo: String {
        let shuffleInfo = shuffleMode.isActive ?
            "Shuffle: \(shuffleMode.description) (sequence: \(shuffleSequence))" :
            "Shuffle: Off"

        return """
        AudioQueueManager Debug Info:
        - Tracks: \(tracks.count)
        - Current Index: \(currentIndex?.description ?? "nil")
        - Current Track: \(currentTrack?.title ?? "None")
        - \(shuffleInfo)
        - Repeat: \(repeatMode.description)
        - Has Next: \(hasNext)
        - Has Previous: \(hasPrevious)
        - History: \(history.count) tracks
        - Original Order: \(originalOrder.count) tracks
        """
    }

    /// Validate internal consistency (for debugging)
    func validateState() -> [String] {
        var issues: [String] = []

        if tracks.count != originalOrder.count {
            issues.append("Track count mismatch: tracks=\(tracks.count), original=\(originalOrder.count)")
        }

        if shuffleMode.isActive, shuffleSequence.count != tracks.count {
            issues.append("Shuffle sequence count mismatch: sequence=\(shuffleSequence.count), tracks=\(tracks.count)")
        }

        if let currentIndex {
            if currentIndex < 0 || currentIndex >= tracks.count {
                issues.append("Current index out of bounds: \(currentIndex) (tracks: \(tracks.count))")
            }
        }

        if history.count > maxHistorySize {
            issues.append("History exceeds max size: \(history.count) > \(maxHistorySize)")
        }

        return issues
    }

    // MARK: - Navigation Methods

    /// Move to the next track in the queue
    /// - Returns: True if moved successfully, false otherwise
    func moveToNext() -> Bool {
        guard hasNext else { return false }
        return next() != nil
    }

    /// Move to the previous track in the queue
    /// - Returns: True if moved successfully, false otherwise
    func moveToPrevious() -> Bool {
        guard hasPrevious else { return false }
        return previous() != nil
    }
}
