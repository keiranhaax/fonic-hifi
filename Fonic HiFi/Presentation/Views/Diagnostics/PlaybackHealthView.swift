import SwiftUI

/// Read-only, session-scoped playback reliability timeline.
struct PlaybackHealthView: View {
    @EnvironmentObject private var audioService: AudioEngineFacade

    var body: some View {
        Group {
            if audioService.playbackHealthEvents.isEmpty {
                ContentUnavailableView(
                    "No Playback Events",
                    systemImage: "checkmark.circle",
                    description: Text(
                        "Recovery and reliability events will appear here when they occur."
                    )
                )
            } else {
                eventList(audioService.playbackHealthEvents)
            }
        }
        .navigationTitle("Playback Health")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("PlaybackHealthView")
    }

    private func eventList(_ events: [PlaybackHealthEvent]) -> some View {
        let summary = PlaybackHealthSummary(events: events)

        return List {
            Section("This Session") {
                LabeledContent("Events Recorded", value: summary.totalEvents.formatted())
                LabeledContent("Media Service Resets", value: summary.resetsDetected.formatted())
                LabeledContent("Recoveries Succeeded", value: summary.recoveriesSucceeded.formatted())
                LabeledContent("Recovery Failures", value: summary.recoveriesFailed.formatted())
            }

            Section("Recent Events") {
                ForEach(events.reversed()) { event in
                    PlaybackHealthEventRow(event: event)
                }
            }

            Section {
                Text(
                    "Fonic keeps up to 200 events in memory for this app session. Track names and file locations are never recorded."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
    }
}

struct PlaybackHealthSummary: Equatable {
    let totalEvents: Int
    let resetsDetected: Int
    let recoveriesSucceeded: Int
    let recoveriesFailed: Int

    init(events: [PlaybackHealthEvent]) {
        totalEvents = events.count
        resetsDetected = events.count { $0.kind == .mediaServicesResetDetected }
        recoveriesSucceeded = events.count { $0.kind == .mediaServicesResetRecoverySucceeded }
        recoveriesFailed = events.count {
            $0.kind == .mediaServicesResetRecoveryFailed ||
                $0.kind == .audioEngineConfigurationRecoveryFailed
        }
    }
}

/// The event log records privacy-safe `key=value` details ("position=37.042",
/// "reason=AudioError"). Known keys are worded and localized here; anything
/// else is shown as recorded.
struct PlaybackHealthEventDetailText: Equatable {
    let text: String
    let isRaw: Bool

    init(_ detail: String, locale: Locale = .current) {
        let parts = detail.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            self.init(text: detail, isRaw: true)
            return
        }
        switch parts[0] {
        case "position":
            guard let seconds = Double(parts[1]), seconds.isFinite, seconds >= 0 else {
                self.init(text: detail, isRaw: true)
                return
            }
            let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3600 ? .hourMinuteSecond : .minuteSecond
            let position = Duration.seconds(seconds).formatted(.time(pattern: pattern).locale(locale))
            self.init(text: String(localized: "Position \(position)"), isRaw: false)
        case "reason":
            // A Swift type name: an identifier, not prose, so it is not translated.
            self.init(text: String(localized: "Error type: \(parts[1])"), isRaw: false)
        default:
            self.init(text: detail, isRaw: true)
        }
    }

    private init(text: String, isRaw: Bool) {
        self.text = text
        self.isRaw = isRaw
    }
}

private struct PlaybackHealthEventRow: View {
    let event: PlaybackHealthEvent

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
                Text(eventTitle)
                    .font(.body.weight(.medium))

                Text(event.timestamp, format: .dateTime.month(.abbreviated).day().hour().minute().second())
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let detail = event.detail {
                    let presented = PlaybackHealthEventDetailText(detail)
                    Text(presented.text)
                        .font(presented.isRaw ? .caption.monospaced() : .caption)
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: eventIcon)
                .foregroundStyle(eventTint)
        }
        .accessibilityElement(children: .combine)
    }

    private var eventTitle: String {
        switch event.kind {
        case .mediaServicesResetDetected:
            String(localized: "Media services reset detected")
        case .mediaServicesResetRecoverySucceeded:
            String(localized: "Playback recovery succeeded")
        case .mediaServicesResetRecoveryFailed:
            String(localized: "Playback recovery failed")
        case .audioEngineConfigurationRecoveryFailed:
            String(localized: "Audio route recovery failed")
        }
    }

    private var eventIcon: String {
        switch event.kind {
        case .mediaServicesResetDetected:
            "arrow.trianglehead.2.clockwise.rotate.90"
        case .mediaServicesResetRecoverySucceeded:
            "checkmark.circle.fill"
        case .mediaServicesResetRecoveryFailed:
            "exclamationmark.triangle.fill"
        case .audioEngineConfigurationRecoveryFailed:
            "arrow.trianglehead.2.clockwise.rotate.90"
        }
    }

    private var eventTint: Color {
        switch event.kind {
        case .mediaServicesResetDetected:
            .orange
        case .mediaServicesResetRecoverySucceeded:
            .green
        case .mediaServicesResetRecoveryFailed:
            .red
        case .audioEngineConfigurationRecoveryFailed:
            .red
        }
    }
}

#Preview {
    NavigationStack {
        PlaybackHealthView()
            .audioEngine(AudioEngineFacade())
    }
}
