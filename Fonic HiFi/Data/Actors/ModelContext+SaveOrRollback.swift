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
}
