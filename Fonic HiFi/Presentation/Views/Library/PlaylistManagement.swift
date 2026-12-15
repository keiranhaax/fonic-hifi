import OSLog
import SwiftUI

/// A playlist the listener asked to rename or delete.
struct PlaylistManagementTarget: Identifiable, Equatable {
    let id: UUID
    let name: String

    init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }

    init(_ playlist: PlaylistEntity) {
        self.init(id: playlist.id, name: playlist.name)
    }
}

extension View {
    func playlistFailureFeedback(_ failure: PlaylistEditorAlert?) -> some View {
        modifier(PlaylistFailureFeedback(failureID: failure?.id))
    }
}

private struct PlaylistFailureFeedback: ViewModifier {
    let failureID: UUID?
    @State private var failures = 0

    func body(content: Content) -> some View {
        content
            .onChange(of: failureID) { _, id in
                if id != nil { failures += 1 }
            }
            .hapticFeedback(.error, trigger: failures)
    }
}

/// Rename, behind a name prompt, and delete, behind a confirmation, for one
/// playlist at a time. Both go through DataManager, which bumps the library
/// revision so every list showing the playlist refreshes.
private struct PlaylistManagementModifier: ViewModifier {
    @Binding var renaming: PlaylistManagementTarget?
    @Binding var deleting: PlaylistManagementTarget?
    let onRenamed: @MainActor (UUID) -> Void
    let onDeleted: @MainActor (UUID) -> Void

    @Environment(\.dataManager) private var dataManager
    @State private var newName = ""
    @State private var failure: PlaylistEditorAlert?

    func body(content: Content) -> some View {
        content
            .playlistFailureFeedback(failure)
            .alert(
                "Rename Playlist",
                isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
                presenting: renaming
            ) { target in
                TextField("Playlist Name", text: $newName)
                    .accessibilityIdentifier("PlaylistRenameField")
                Button("Cancel", role: .cancel) {}
                Button("Rename") { rename(target) }
                    .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: { _ in
                Text("Enter a new name for this playlist.")
            }
            .onChange(of: renaming) { _, target in
                if let target { newName = target.name }
            }
            .confirmationDialog(
                deleting.map { Text("Delete “\($0.name)”?") } ?? Text("Delete Playlist?"),
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible,
                presenting: deleting
            ) { target in
                Button("Delete Playlist", role: .destructive) { delete(target) }
            } message: { _ in
                Text("The playlist is deleted. Its tracks stay in your library.")
            }
            .alert(
                "Unable to Update Playlist",
                isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }),
                presenting: failure
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { failure in
                Text(failure.message)
            }
    }

    private func rename(_ target: PlaylistManagementTarget) {
        let name = newName
        perform {
            _ = try await $0.renamePlaylist(id: target.id, to: name)
            onRenamed(target.id)
        }
    }

    private func delete(_ target: PlaylistManagementTarget) {
        perform {
            try await $0.deletePlaylist(id: target.id)
            onDeleted(target.id)
        }
    }

    private func perform(_ operation: @escaping @MainActor (DataManager) async throws -> Void) {
        guard let dataManager else {
            failure = PlaylistEditorAlert(message: String(localized: "Playlist storage is unavailable."))
            return
        }
        Task { @MainActor in
            do {
                try await operation(dataManager)
            } catch {
                Log.logger(.library).error("Playlist change failed: \(error.localizedDescription, privacy: .private)")
                failure = PlaylistEditorAlert(
                    message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                )
            }
        }
    }
}

extension View {
    /// Presents rename and delete for the playlist the bindings name. Set
    /// `renaming` or `deleting` from a menu, swipe action or toolbar.
    func playlistManagement(
        renaming: Binding<PlaylistManagementTarget?>,
        deleting: Binding<PlaylistManagementTarget?>,
        onRenamed: @escaping @MainActor (UUID) -> Void = { _ in },
        onDeleted: @escaping @MainActor (UUID) -> Void = { _ in }
    ) -> some View {
        modifier(PlaylistManagementModifier(
            renaming: renaming,
            deleting: deleting,
            onRenamed: onRenamed,
            onDeleted: onDeleted
        ))
    }
}

/// Rename and Delete entries for a playlist's menus.
struct PlaylistManagementMenuItems: View {
    let target: PlaylistManagementTarget
    let isEnabled: Bool
    @Binding var renaming: PlaylistManagementTarget?
    @Binding var deleting: PlaylistManagementTarget?

    var body: some View {
        Button("Rename…", systemImage: "pencil") {
            renaming = target
        }
        .disabled(!isEnabled)
        Button("Delete Playlist…", systemImage: "trash", role: .destructive) {
            deleting = target
        }
        .disabled(!isEnabled)
    }
}
