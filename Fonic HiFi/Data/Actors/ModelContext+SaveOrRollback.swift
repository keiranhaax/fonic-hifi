import SwiftData

extension ModelContext {
    /// Saves the context, or discards every pending change when the save fails.
    ///
    /// Model actors keep one long-lived context for all of their operations, so
    /// a failed save must not leave inserts or edits behind for the next
    /// successful save to commit (for example a claimed import whose copied file
    /// the importer has already removed). Rethrows the original error.
    func saveOrRollback() throws {
        do {
            try save()
        } catch {
            rollback()
            throw error
        }
    }

    /// Runs `body`, discarding every pending change if it throws, so work that
    /// mutated the context before failing (an insert whose linking then threw,
    /// or relinks before a cancellation) is never committed by a later,
    /// unrelated save.
    func rollingBackOnError<Result>(_ body: () throws -> Result) rethrows -> Result {
        do {
            return try body()
        } catch {
            rollback()
            throw error
        }
    }
}
