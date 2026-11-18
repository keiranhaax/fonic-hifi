//
//  QuickActionsMenu.swift
//  Fonic HiFi
//
//  Shared Quick Actions navigation-bar menu (Import, New Playlist, Shuffle, Surprise)
//

import SwiftUI

/// Global quick actions reachable from the navigation bar menu.
enum QuickAction: Equatable {
    case importMusic
    case newPlaylist
    case shuffleAll
    case surpriseMe
}

@MainActor
struct SurpriseMeRequestGate {
    private(set) var isRunning = false

    mutating func begin() -> Bool {
        guard !isRunning else { return false }
        isRunning = true
        return true
    }

    mutating func finish() {
        isRunning = false
    }
}

/// Per-action availability derived from library mutability and in-flight work.
struct QuickActionAvailability: Equatable {
    let isImportDisabled: Bool
    let isCreatePlaylistDisabled: Bool
    let isSurpriseMeRunning: Bool

    init(isReadOnly: Bool, isImporting: Bool, isSurpriseMeRunning: Bool) {
        isImportDisabled = isReadOnly || isImporting
        isCreatePlaylistDisabled = isReadOnly
        self.isSurpriseMeRunning = isSurpriseMeRunning
    }
}

/// Environment payload exposing the Quick Actions menu to tab content.
/// ContentView owns the actions; tab views only render the menu.
///
/// Equality compares availability only. `select` is ContentView's single
/// action handler, rebuilt on every root pass; comparing it would make each
/// pass look like a change to every view that reads the environment value.
struct QuickActionsContext: Sendable, Equatable {
    let availability: QuickActionAvailability
    let select: @MainActor (QuickAction) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.availability == rhs.availability
    }
}

private struct QuickActionsContextKey: EnvironmentKey {
    static let defaultValue: QuickActionsContext? = nil
}

extension EnvironmentValues {
    var quickActions: QuickActionsContext? {
        get { self[QuickActionsContextKey.self] }
        set { self[QuickActionsContextKey.self] = newValue }
    }
}

/// The four quick-action menu entries, for embedding in any `Menu`.
@MainActor
struct QuickActionsMenuItems: View {
    let context: QuickActionsContext

    var body: some View {
        Button("Import Music", systemImage: "square.and.arrow.down") {
            context.select(.importMusic)
        }
        .disabled(context.availability.isImportDisabled)
        .accessibilityIdentifier("QuickActionImportMusic")

        Button("New Playlist", systemImage: "text.badge.plus") {
            context.select(.newPlaylist)
        }
        .disabled(context.availability.isCreatePlaylistDisabled)
        .accessibilityIdentifier("QuickActionNewPlaylist")

        Divider()

        Button("Shuffle All", systemImage: "shuffle") {
            context.select(.shuffleAll)
        }
        .accessibilityIdentifier("QuickActionShuffleAll")

        Button(
            context.availability.isSurpriseMeRunning ? "Choosing…" : "Surprise Me",
            systemImage: "dice"
        ) {
            context.select(.surpriseMe)
        }
        .disabled(context.availability.isSurpriseMeRunning)
        .accessibilityIdentifier("QuickActionSurpriseMe")
    }
}

/// Navigation-bar "+" menu listing the global quick actions. The system
/// morphs the toolbar button into the menu; no custom glass code needed.
@MainActor
struct QuickActionsMenu: View {
    let context: QuickActionsContext

    var body: some View {
        Menu {
            QuickActionsMenuItems(context: context)
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityIdentifier("QuickActionsMenu")
        .accessibilityLabel("Quick Actions")
        .accessibilityHint("Import music, create a playlist, or start playback")
    }
}

#Preview {
    NavigationStack {
        Text("Content")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    QuickActionsMenu(
                        context: QuickActionsContext(
                            availability: QuickActionAvailability(
                                isReadOnly: false,
                                isImporting: false,
                                isSurpriseMeRunning: false
                            ),
                            select: { _ in }
                        )
                    )
                }
            }
    }
}
