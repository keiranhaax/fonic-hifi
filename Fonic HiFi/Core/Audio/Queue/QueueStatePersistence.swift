import Foundation
import OSLog

/// Records of the persisted queue that a write covers. The body (entries,
/// canonical order, and modes) grows with the queue, so it is written only
/// when it changed. History is bounded by the history size. The cursor
/// (selection and playback position) is a few bytes and goes with every
/// write, so navigation and position saves stay cheap.
struct QueuePersistenceParts: OptionSet, Sendable {
    let rawValue: UInt8

    static let body = QueuePersistenceParts(rawValue: 1 << 0)
    static let history = QueuePersistenceParts(rawValue: 1 << 1)
    static let cursor = QueuePersistenceParts(rawValue: 1 << 2)
    static let all: QueuePersistenceParts = [.body, .history, .cursor]
}

@MainActor
protocol QueueStatePersisting: AnyObject {
    func requestSave(_ state: QueueState)
    func save(_ state: QueueState) async
    /// Schedules a coalesced write. `parts` names the records that changed
    /// since the previous request; a persister may write more than that.
    func requestSave(_ state: QueueState, parts: QueuePersistenceParts)
    /// Writes now, covering `parts` and anything a pending request still owed.
    func save(_ state: QueueState, parts: QueuePersistenceParts) async
    func load() async -> QueueState?
    func clear() async
    func flush() async
}

extension QueueStatePersisting {
    /// A persister that always writes the whole state can ignore `parts`.
    func requestSave(_ state: QueueState, parts _: QueuePersistenceParts) {
        requestSave(state)
    }

    func save(_ state: QueueState, parts _: QueuePersistenceParts) async {
        await save(state)
    }
}

@MainActor
final class UserDefaultsQueueStatePersister: QueueStatePersisting {
    private let worker: QueueStatePersistenceWorker
    private var pendingSaveTask: Task<Void, Never>?
    private var pendingSaveGeneration: UInt = 0
    /// Records changed since the last write was handed to the worker. A
    /// superseded request leaves its records here, so the write that replaces
    /// it still covers them.
    private var unwrittenParts: QueuePersistenceParts = []
    /// The newest write or clear. Each one waits for the one before it, so
    /// they reach storage in the order they were requested.
    private var lastStoreOperation: Task<Void, Never>?

    init(suiteName: String?) {
        worker = QueueStatePersistenceWorker(suiteName: suiteName)
    }

    func requestSave(_ state: QueueState) {
        requestSave(state, parts: .all)
    }

    func save(_ state: QueueState) async {
        await save(state, parts: .all)
    }

    func requestSave(_ state: QueueState, parts: QueuePersistenceParts) {
        pendingSaveTask?.cancel()
        pendingSaveGeneration &+= 1
        unwrittenParts.formUnion(parts)

        pendingSaveTask = Task { [weak self] in
            // A newer queue snapshot superseded this pending write, during the
            // delay or before this task resumed after it.
            guard (try? await Task.sleep(for: .milliseconds(75))) != nil,
                  !Task.isCancelled,
                  let self
            else {
                return
            }
            await self.enqueueWrite(of: state).value
        }
    }

    /// Writes `state` now. The write completes even when the caller is
    /// cancelled: an explicit save carries the newest state (a pause or
    /// suspension position), so skipping it would lose that position.
    func save(_ state: QueueState, parts: QueuePersistenceParts) async {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        pendingSaveGeneration &+= 1
        unwrittenParts.formUnion(parts)
        await enqueueWrite(of: state).value
    }

    func load() async -> QueueState? {
        await worker.load()
    }

    func clear() async {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        pendingSaveGeneration &+= 1
        unwrittenParts = []
        await enqueueStoreOperation { worker in await worker.clear() }.value
    }

    func flush() async {
        while let task = pendingSaveTask {
            let generation = pendingSaveGeneration
            await task.value
            guard generation == pendingSaveGeneration else { continue }
            pendingSaveTask = nil
        }
        await lastStoreOperation?.value
    }

    /// Hands every unwritten record of `state` to the worker.
    private func enqueueWrite(of state: QueueState) -> Task<Void, Never> {
        let parts = unwrittenParts
        unwrittenParts = []
        return enqueueStoreOperation { worker in await worker.save(state, parts: parts) }
    }

    private func enqueueStoreOperation(
        _ operation: @escaping @Sendable (QueueStatePersistenceWorker) async -> Void
    ) -> Task<Void, Never> {
        let previous = lastStoreOperation
        let worker = worker
        let task = Task {
            await previous?.value
            await operation(worker)
        }
        lastStoreOperation = task
        return task
    }
}

private actor QueueStatePersistenceWorker {
    private let defaults: UserDefaults
    private let logger = Log.logger(.audioQueueState)

    init(suiteName: String?) {
        if let suiteName {
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                preconditionFailure("Unable to create queue persistence suite")
            }
            self.defaults = defaults
        } else {
            defaults = .standard
        }
    }

    /// Writes the named records as they are. Files are checked when the
    /// queue is restored, not here, so a save costs one encode of what
    /// changed and never touches the file system.
    func save(_ state: QueueState, parts: QueuePersistenceParts) {
        do {
            try state.save(to: defaults, parts: parts)
        } catch {
            logger.error("Failed to save queue state: \(error.localizedDescription, privacy: .private)")
        }
    }

    func load() -> QueueState? {
        guard let persistedState = QueueState.load(from: defaults) else { return nil }

        let validatedState = persistedState.validatedForRestore()
        // A queue stored without entries still carries its history. One whose
        // files are all missing may only be unavailable for now, so it is not adopted.
        guard !persistedState.tracks.isEmpty else { return validatedState }
        guard !validatedState.tracks.isEmpty else { return nil }
        guard persistedState.currentTrack?.entryID == validatedState.currentTrack?.entryID else { return nil }
        return validatedState
    }

    func clear() {
        QueueState.clear(from: defaults)
    }
}
