//
//  QueueView.swift
//  Fonic HiFi
//
//  Queue display with current track and up next section.
//

import OSLog
import SwiftUI

struct QueueView: View {
    @EnvironmentObject private var audioService: AudioEngineFacade
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingClearConfirmation = false
    @State private var editMode: EditMode = .inactive

    // Haptic triggers, advanced by the edit each one confirms.
    @State private var deleteFeedbackTrigger = 0
    @State private var moveFeedbackTrigger = 0
    @State private var clearFeedbackTrigger = 0
    @State private var jumpFeedbackTrigger = 0

    private var isQueueEmpty: Bool {
        audioService.queueState.currentTrack == nil
            && audioService.queueState.remainingTracks.isEmpty
    }

    /// Only Up Next can be reordered or deleted; the current track cannot.
    private var hasUpNext: Bool {
        !audioService.queueManager.queueState.remainingTracks.isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                nowPlayingSection
                upNextSection
            }
            // Centered in the sheet, not a row at the top of the list.
            .overlay {
                if isQueueEmpty {
                    ContentUnavailableView(
                        "Queue is Empty",
                        systemImage: "music.note.list",
                        description: Text("Play a track to start building your queue.")
                    )
                }
            }
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                        // Nothing to reorder or delete without Up Next.
                        .disabled(!hasUpNext)
                }
                // While editing, the Edit button reads Done; a second Done
                // that closes the queue would sit beside it.
                if !editMode.isEditing {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
            // The sheet covers Now Playing's banner, so a failed row tap shows here.
            .playbackErrorOverlay(
                audioService.playbackError,
                accessibilityIdentifier: "QueuePlaybackErrorBanner",
                dismiss: { id in audioService.dismissPlaybackControlError(id: id) }
            )
            // One haptic for each edit: a light impact for a removed track,
            // a selection tick for a moved one, a warning for a cleared list.
            // A row tap that plays its track ticks like a track row elsewhere.
            .hapticFeedback(.impact(weight: .light), trigger: jumpFeedbackTrigger)
            .hapticFeedback(.impact(weight: .light), trigger: deleteFeedbackTrigger)
            .hapticFeedback(.selection, trigger: moveFeedbackTrigger)
            .hapticFeedback(.warning, trigger: clearFeedbackTrigger)
        }
        .environment(\.editMode, $editMode)
        // Editing ends with Up Next, so tracks queued later do not come back
        // with delete controls showing.
        .onChange(of: hasUpNext) { _, hasUpNext in
            if !hasUpNext { editMode = .inactive }
        }
    }

    @ViewBuilder
    private var nowPlayingSection: some View {
        if let current = audioService.queueManager.queueState.currentTrack {
            Section("Now Playing") {
                QueueRowView(track: current, state: audioService.isPlaying ? .playing : .paused) {
                    jumpFeedbackTrigger += 1
                    Task {
                        await jump(to: current)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var upNextSection: some View {
        let remaining = audioService.queueManager.queueState.remainingTracks
        if remaining.isEmpty {
            // A playing track with nothing after it: say so, and how to add more.
            if audioService.queueManager.queueState.currentTrack != nil {
                Section("Up Next") {
                    Text("Nothing is queued next. Choose Play Next or Add to Queue on any track.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("QueueUpNextEmpty")
                }
            }
        } else {
            Section {
                // A track queued twice is two rows; each row is its entry.
                ForEach(remaining, id: \.entryID) { track in
                    QueueRowView(track: track, state: .upNext) {
                        jumpFeedbackTrigger += 1
                        Task {
                            await jump(to: track)
                        }
                    }
                }
                .onMove(perform: moveTrack)
                .onDelete(perform: deleteTrack)
                .animation(reduceMotion || editMode.isEditing ? nil : DesignTokens.Animation.feedback, value: remaining.count)
            } header: {
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.small) {
                    Text(verbatim: LocalizedFormatters.upNextTrackCount(
                        remaining.count,
                        locale: locale
                    ))
                    // The count rolls to its new value; only this text animates.
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(remaining.count)))
                    .animation(reduceMotion ? nil : .smooth, value: remaining.count)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    clearUpNextButton(trackCount: remaining.count)
                }
            }
        }
    }

    private func clearUpNextButton(trackCount: Int) -> some View {
        Button("Clear", role: .destructive) {
            showingClearConfirmation = true
        }
        .buttonStyle(.borderless)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(.rect)
        .disabled(trackCount == 0)
        .accessibilityLabel("Clear Up Next")
        .confirmationDialog(
            "Clear Up Next?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear Up Next", role: .destructive, action: clearUpNext)
        } message: {
            Text("Removes \(LocalizedFormatters.trackCount(trackCount, locale: locale)) from the queue.")
        }
    }

    private func moveTrack(from source: IndexSet, to destination: Int) {
        audioService.moveQueueItem(fromOffsets: source, toOffset: destination)
        moveFeedbackTrigger += 1
        Log.logger(.audioQueue).info("Moved track in queue")
    }

    private func jump(to track: AudioTrack) async {
        do {
            try await audioService.jumpToTrack(track)
        } catch {
            audioService.reportPlaybackControlError(error)
        }
    }

    private func deleteTrack(at offsets: IndexSet) {
        audioService.removeQueueItems(at: offsets)
        deleteFeedbackTrigger += 1
        Log.logger(.audioQueue).info("Removed track from queue")
    }

    /// Removes everything after the current track. Offsets are relative to
    /// the remaining tracks, as in `deleteTrack`, and are read at confirmation
    /// time so a track change while the dialog was open is respected.
    private func clearUpNext() {
        let remaining = audioService.queueManager.queueState.remainingTracks
        guard !remaining.isEmpty else { return }
        audioService.removeQueueItems(at: IndexSet(remaining.indices))
        clearFeedbackTrigger += 1
        Log.logger(.audioQueue).info("Cleared Up Next")
    }
}

#Preview {
    QueueView()
        .audioEngine(AudioEngineFacade())
}
