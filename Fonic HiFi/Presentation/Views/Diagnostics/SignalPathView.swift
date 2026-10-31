import SwiftUI

/// Read-only view of the evidence Fonic can observe along the current
/// playback path. It intentionally distinguishes measurements from estimates.
struct SignalPathView: View {
    @EnvironmentObject private var audioService: AudioEngineFacade

    var body: some View {
        Group {
            if let snapshot = audioService.diagnosticsStatus.signalPath {
                ScrollView {
                    SignalPathTimelineView(snapshot: snapshot)
                }
                .refreshable {
                    await audioService.refreshCurrentSignalPath()
                }
            } else {
                ContentUnavailableView(
                    "Signal Path Unverified",
                    systemImage: "waveform.path.ecg",
                    description: Text(
                        "Play a track to collect source, engine, processing, and output evidence."
                    )
                )
            }
        }
        .navigationTitle("Signal Path")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("SignalPathView")
        // Measured values such as the over count change while a track plays;
        // the snapshot published at track start is re-measured on open.
        .task {
            await audioService.refreshCurrentSignalPath()
        }
    }
}

#Preview {
    NavigationStack {
        SignalPathView()
            .audioEngine(AudioEngineFacade())
    }
}
