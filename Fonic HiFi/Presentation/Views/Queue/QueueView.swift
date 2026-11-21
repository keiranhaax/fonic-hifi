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
    @State private var showingClearConfirmation = false

    var body: some View {
        NavigationStack {
            List {
                nowPlayingSection
                upNextSection
                if audioService.queueState.currentTrack == nil,
                   audioService.queueState.remainingTracks.isEmpty {
                    Section {
                        ContentUnavailableView(
                            "Queue is Empty",
                            systemImage: "music.note.list",
                            description: Text("Play a track to start building your queue.")
                        )
                    }
                }
            }
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            // The sheet covers Now Playing's banner, so a failed row tap shows here.
            .playbackErrorOverlay(
                audioService.playbackError,
                accessibilityIdentifier: "QueuePlaybackErrorBanner",
                dismiss: { id in audioService.dismissPlaybackControlError(id: id) }
            )
        }
    }

    @ViewBuilder
    private var nowPlayingSection: some View {
        if let current = audioService.queueManager.queueState.currentTrack {
            Section("Now Playing") {
                QueueRowView(track: current, state: audioService.isPlaying ? .playing : .paused) {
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
        if !remaining.isEmpty {
            Section {
                // A track queued twice is two rows; each row is its entry.
                ForEach(remaining, id: \.entryID) { track in
                    QueueRowView(track: track, state: .upNext) {
                        Task {
                            await jump(to: track)
                        }
                    }
                }
                .onMove(perform: moveTrack)
                .onDelete(perform: deleteTrack)
            } header: {
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.small) {
                    Text(verbatim: LocalizedFormatters.upNextTrackCount(
                        remaining.count,
                        locale: locale
                    ))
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
        Log.logger(.audioQueue).info("Removed track from queue")
    }

    /// Removes everything after the current track. Offsets are relative to
    /// the remaining tracks, as in `deleteTrack`, and are read at confirmation
    /// time so a track change while the dialog was open is respected.
    private func clearUpNext() {
        let remaining = audioService.queueManager.queueState.remainingTracks
        guard !remaining.isEmpty else { return }
        audioService.removeQueueItems(at: IndexSet(remaining.indices))
        Log.logger(.audioQueue).info("Cleared Up Next")
    }
}

#Preview {
    QueueView()
        .audioEngine(AudioEngineFacade())
}
