import SwiftUI

/// Sheet for configuring and monitoring the sleep timer.
struct SleepTimerSheet: View {
    @ObservedObject var timerManager: SleepTimerManager
    let startTimer: @MainActor (_ seconds: Int, _ fadeOutDuration: Int) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.themePalette) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // MARK: - Timer Presets

    /// Timer lengths offered as presets. Each one starts the timer at once.
    static let presetMinutes = [5, 10, 15, 30, 45, 60]

    /// A preset's localized length, such as "5 minutes" or "1 hour".
    static func presetTitle(minutes: Int, locale: Locale = .current) -> String {
        Duration.seconds(minutes * 60).formatted(
            Duration.UnitsFormatStyle(
                allowedUnits: [.hours, .minutes],
                width: .wide
            ).locale(locale)
        )
    }

    // MARK: - State

    @State private var enableFadeOut: Bool = true
    @State private var fadeOutDuration: Double = 30
    /// Set when a preset could not start the timer; the sheet stays open and says why.
    @State private var startFailed = false
    /// Advanced when a preset starts the timer, so the closing sheet confirms it.
    @State private var startFeedbackTrigger = 0

    /// Sections and rows that come and go fade in place; nothing moves with
    /// Reduce Motion.
    private var changeAnimation: Animation? {
        reduceMotion ? nil : .smooth
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            List {
                if timerManager.isActive {
                    activeTimerSection
                } else {
                    if startFailed {
                        startFailureSection
                    }
                    // Configure the fade first: every preset starts the timer.
                    fadeOutSection
                    presetSection
                }
            }
            .animation(changeAnimation, value: timerManager.isActive)
            .animation(changeAnimation, value: enableFadeOut)
            .hapticFeedback(.success, trigger: startFeedbackTrigger)
            .navigationTitle("Sleep Timer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // MARK: - Sections

    private var activeTimerSection: some View {
        Section {
            HStack {
                Image(systemName: "moon.zzz.fill")
                    // The running timer is an active state, so it takes the
                    // artwork accent like the other active controls.
                    .foregroundStyle(theme.accentOnDarkSurface)
                    .font(.title2)

                VStack(alignment: .leading) {
                    Text("Time Remaining")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(formatTime(timerManager.remainingSeconds))
                        .font(.system(.title, design: .monospaced, weight: .medium))
                        .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
                        .animation(changeAnimation, value: timerManager.remainingSeconds)
                }

                Spacer()
            }
            .padding(.vertical, DesignTokens.Spacing.small)

            Button(role: .destructive) {
                timerManager.stop()
            } label: {
                HStack {
                    Spacer()
                    Text("Cancel Timer")
                    Spacer()
                }
            }
        } header: {
            Text("Active Timer")
        }
    }

    private var startFailureSection: some View {
        Section {
            Label {
                Text("The sleep timer couldn't start. Play a track, then try again.")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .font(.subheadline)
        }
        .accessibilityIdentifier("SleepTimerStartFailure")
    }

    private var presetSection: some View {
        Section {
            ForEach(Self.presetMinutes, id: \.self) { minutes in
                Button {
                    beginTimer(seconds: minutes * 60)
                } label: {
                    HStack {
                        // Explicit colors: inside a button, the hierarchical
                        // styles resolve against the tint and read as links.
                        Text(Self.presetTitle(minutes: minutes, locale: locale))
                            .foregroundStyle(Color.primary)
                        Spacer()
                        Image(systemName: "moon.zzz")
                            .foregroundStyle(Color.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityHint("Starts the sleep timer")
            }
        } header: {
            Text("Set Timer")
        } footer: {
            Text("Playback will pause when the timer ends.")
        }
    }

    private var fadeOutSection: some View {
        Section {
            Toggle("Fade Out", isOn: $enableFadeOut)

            if enableFadeOut {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
                    HStack {
                        Text("Duration")
                        Spacer()
                        Text("\(Int(fadeOutDuration)) seconds")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .contentTransition(reduceMotion ? .identity : .numericText(value: fadeOutDuration))
                            .animation(changeAnimation, value: fadeOutDuration)
                    }
                    Slider(value: $fadeOutDuration, in: 10...60, step: 5)
                        // Now Playing presents this sheet dark, like itself.
                        .tint(theme.accentOnDarkSurface)
                        .accessibilityLabel("Fade Out Duration")
                        .accessibilityValue("\(Int(fadeOutDuration)) seconds")
                        .accessibilityIdentifier("FadeOutDurationSlider")
                        // A tick per step, like the crossfade slider in Audio
                        // Settings; iOS plays none for a stepped slider itself.
                        .hapticFeedback(.selection, trigger: fadeOutDuration)
                }
            }
        } header: {
            Text("Fade Out")
        } footer: {
            Text("Gradually reduce volume before pausing.")
        }
    }

    // MARK: - Helpers

    private func beginTimer(seconds: Int) {
        let fadeDuration = enableFadeOut ? Int(fadeOutDuration) : 0
        startFailed = false
        Task { @MainActor in
            if await startTimer(seconds, fadeDuration) {
                startFeedbackTrigger += 1
                dismiss()
            } else {
                startFailed = true
                AccessibilityNotification.Announcement(
                    String(localized: "The sleep timer couldn't start. Play a track, then try again.")
                ).post()
            }
        }
    }

    private func formatTime(_ seconds: Int) -> String {
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let secs = seconds % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        } else {
            return String(format: "%d:%02d", minutes, secs)
        }
    }
}

#Preview {
    let manager = SleepTimerManager()
    SleepTimerSheet(
        timerManager: manager,
        startTimer: { seconds, fadeOutDuration in
            manager.fadeOutDuration = fadeOutDuration
            manager.start(seconds: seconds, currentVolume: 1)
            return true
        }
    )
}
