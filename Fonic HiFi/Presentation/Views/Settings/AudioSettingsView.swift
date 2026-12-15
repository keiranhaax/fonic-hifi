//
//  AudioSettingsView.swift
//  Fonic HiFi
//
//  Created by Assistant on 12/22/24.
//

import OSLog
import SwiftUI

struct AudioSettingsView: View {
    @EnvironmentObject private var audioService: AudioEngineFacade
    @Environment(\.locale) private var locale
    @AppStorage(AudioEnginePreference.storageKey)
    private var preferredAudioEngine: AudioEngineType = AudioEnginePreference.defaultEngine
    @AppStorage(LoudnessAnalysisCoordinator.preferenceKey)
    private var loudnessAnalysisEnabled = false

    /// The crossfade shown while it is being edited or committed. `nil` shows
    /// the facade's value, so outside changes such as a reset appear at once.
    @State private var crossfadeDraft: Double?
    @State private var isEditingCrossfade = false
    /// Commits run in order so the last value chosen is the one that sticks.
    @State private var crossfadeCommit: Task<Void, Never>?
    /// Bumped for each step the listener moves the crossfade slider. A counter,
    /// so a reset or a commit landing never plays the haptic.
    @State private var crossfadeStepCount = 0
    /// A choice that is still being written. The facade publishes only after
    /// it has re-planned playback, so the pending value is shown until then
    /// and the rows that depend on it appear with the tap. Each is cleared as
    /// soon as its write returns; `nil` shows the facade's value.
    @State private var pendingOutputSampleRatePolicy: OutputSampleRatePolicy?
    @State private var pendingTransitionMode: TransitionMode?
    @State private var pendingReplayGainMode: ReplayGainMode?
    @State private var showingResetConfirmation = false

    private let logger = Log.logger(.audio)

    var body: some View {
        Form {
            Section {
                Picker("Audio Engine", selection: $preferredAudioEngine) {
                    ForEach(AudioEngineType.allCases, id: \.self) { engineType in
                        Text(audioEngineDisplayName(engineType)).tag(engineType)
                    }
                }
            } header: {
                Text("Audio Engine")
            } footer: {
                ExpandableSettingsFooter(
                    section: Text("Audio Engine"),
                    // The UI tests read the output-quality sentence, so it stays in the summary.
                    summary: Text("""
                    Your preference applies on the next track load when compatible with the file and playback settings. \
                    Source resolution and software eligibility do not verify physical output quality.
                    """),
                    details: Text("The equalizer requires the native engine.")
                )
            }

            Section {
                Picker("Output Rate", selection: outputSampleRatePolicyBinding) {
                    ForEach(OutputSampleRatePolicy.allCases, id: \.self) { policy in
                        Text(outputSampleRatePolicyDisplayName(policy)).tag(policy)
                    }
                }
                // The menu picker announces its label and the current choice.
                .accessibilityIdentifier("OutputSampleRatePolicyPicker")

                if displayedOutputSampleRatePolicy == .fixed {
                    Picker("Fixed Rate", selection: fixedOutputSampleRateBinding) {
                        ForEach(OutputSampleRatePolicy.fixedRateChoices, id: \.self) { rate in
                            Text(verbatim: LocalizedFormatters.sampleRateKilohertz(rate, locale: locale)).tag(rate)
                        }
                    }
                    .accessibilityIdentifier("FixedOutputSampleRatePicker")
                }
            } header: {
                Text("Output Sample Rate")
            } footer: {
                ExpandableSettingsFooter(
                    section: Text("Output Sample Rate"),
                    summary: Text("""
                    Match Source asks the output for each track's own rate; Fixed keeps it at one rate. \
                    Changes apply from the next track.
                    """),
                    details: Text("""
                    With Match Source, a USB DAC may click or drop audio for a moment while it re-locks between \
                    tracks at different rates. With Fixed, the DAC stays locked, but the system resamples tracks \
                    recorded at any other rate. Built-in speakers, Bluetooth, and AirPlay usually keep their own rate \
                    either way.
                    """)
                )
            }

            Section {
                // The root accent tint would recolor switches; they stay system green.
                Toggle("Gapless Playback", isOn: gaplessEnabledBinding)
                    .tint(.green)

                Picker("Transitions", selection: transitionModeBinding) {
                    Text("Off").tag(TransitionMode.off)
                    Text("Crossfade").tag(TransitionMode.crossfade)
                    Text("Smart").tag(TransitionMode.smart)
                }
                .accessibilityIdentifier("TransitionModePicker")

                if displayedTransitionMode != .off {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(displayedTransitionMode == .smart ? "Fallback Duration" : "Crossfade Duration")
                            Spacer()
                            Text(verbatim: crossfadeDescription)
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: crossfadeDurationBinding,
                            in: 0 ... 12,
                            step: 1,
                            onEditingChanged: { isEditing in
                                isEditingCrossfade = isEditing
                                if !isEditing {
                                    commitCrossfadeDraft()
                                }
                            }
                        )
                        .accessibilityLabel("Crossfade Duration")
                        .accessibilityValue(crossfadeDescription)
                        .accessibilityIdentifier("CrossfadeDurationSlider")
                        .hapticFeedback(.selection, trigger: crossfadeStepCount)
                    }
                }
            } header: {
                Text("Playback Features")
            } footer: {
                ExpandableSettingsFooter(
                    section: Text("Playback Features"),
                    // The UI tests read the AudioKit fallback phrase, so it stays in the summary.
                    summary: Text("""
                    Gapless uses native boundary scheduling for compatible tracks; AudioKit uses a preloaded stop/start fallback. \
                    Crossfade and Smart transitions overlap the end of one track with the start of the next.
                    """),
                    details: Text("""
                    A duration of zero disables fixed crossfades. Crossfade overlaps compatible tracks for the chosen duration. \
                    Smart transitions overlap each pair by its own fade-out and fade-in from loudness analysis, keep album tracks \
                    gapless, and use the crossfade duration when a track has not been analyzed or is skipped by hand. \
                    Audible continuity depends on the device and route.
                    """)
                )
            }

            Section {
                Picker("Replay Gain", selection: replayGainModeBinding) {
                    Text("Off").tag(ReplayGainMode.off)
                    Text("Track").tag(ReplayGainMode.track)
                    Text("Album").tag(ReplayGainMode.album)
                }
                .accessibilityIdentifier("ReplayGainModePicker")

                // Only Replay Gain can raise a track, so the toggle has no
                // effect while it is off. Hiding it keeps the stored choice.
                if displayedReplayGainMode != .off {
                    Toggle("Raise Quiet Tracks", isOn: positiveGainEnabledBinding)
                        .tint(.green)
                        .accessibilityIdentifier("RaiseQuietTracksToggle")
                }

                // The equalizer and playback speed engage headroom too.
                Toggle("Headroom", isOn: headroomEnabledBinding)
                    .tint(.green)
                    .accessibilityIdentifier("HeadroomToggle")
            } header: {
                Text("Volume")
            } footer: {
                // The UI tests read the headroom sentence, so it stays in the summary.
                ExpandableSettingsFooter(
                    section: Text("Volume"),
                    summary: Text("""
                    Replay Gain adjusts volume from gain metadata. Headroom blends crossfades and overlaps \
                    so the mix never peaks above the louder track.
                    """),
                    details: Text("""
                    In Track mode, a track without gain metadata is adjusted from loudness analysis instead; \
                    Album mode uses gain metadata only.

                    With Replay Gain on, Raise Quiet Tracks lets it turn tracks up as well as down. Tracks with a peak measured \
                    by loudness analysis are raised only as far as that peak allows; others are raised by up to 6 dB through \
                    a peak limiter, which may soften their loudest peaks.

                    Raised tracks are processed, so they are not eligible \
                    for bit-perfect output. Only the native engine raises tracks, and only mono or stereo files; the AudioKit \
                    engine only turns tracks down.

                    Headroom also plays audio 3 dB lower while Replay Gain, the equalizer, or a playback speed other than 1× \
                    is changing it, to leave room for peaks between samples. Tracks that nothing changes play at their own level.
                    """)
                )
            }

            Section {
                Toggle("Loudness Analysis", isOn: $loudnessAnalysisEnabled)
                    .tint(.green)
                    .accessibilityIdentifier("LoudnessAnalysisToggle")
            } header: {
                Text("Loudness Analysis")
            } footer: {
                ExpandableSettingsFooter(
                    section: Text("Loudness Analysis"),
                    summary: Text("""
                    Measures each track's loudness on this device, for smart transitions and for normalizing tracks \
                    without Replay Gain tags.
                    """),
                    details: Text("""
                    It also measures each track's peak, so Raise Quiet Tracks can raise the track without limiting it. \
                    The analysis runs while the app is open and reads your files locally; nothing is sent anywhere.
                    """)
                )
            }

            Section {
                Button("Reset to Defaults", role: .destructive) {
                    showingResetConfirmation = true
                }
            } header: {
                Text("Actions")
            }
        }
        .navigationTitle("Audio Settings")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Reset audio settings?", isPresented: $showingResetConfirmation) {
            Button("Reset Audio Settings", role: .destructive) {
                resetToDefaults()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("""
            The audio engine, output sample rate, gapless playback, transitions, crossfade, Replay Gain, \
            Raise Quiet Tracks, and headroom return to their defaults. The equalizer and loudness analysis are not changed.
            """)
        }
        .task {
            normalizePersistedEnginePreference()
        }
    }

    private var displayedCrossfadeDuration: Double {
        crossfadeDraft ?? audioService.crossfadeDuration
    }

    private var displayedOutputSampleRatePolicy: OutputSampleRatePolicy {
        pendingOutputSampleRatePolicy ?? audioService.outputSampleRatePolicy
    }

    private var displayedTransitionMode: TransitionMode {
        pendingTransitionMode ?? audioService.transitionMode
    }

    private var displayedReplayGainMode: ReplayGainMode {
        pendingReplayGainMode ?? audioService.replayGainMode
    }

    private var crossfadeDescription: String {
        let seconds = Int(displayedCrossfadeDuration)
        return seconds == 0
            ? String(localized: "0 seconds")
            : LocalizedFormatters.crossfadeDuration(seconds, locale: locale)
    }

    private var gaplessEnabledBinding: Binding<Bool> {
        Binding(
            get: { audioService.isGaplessEnabled },
            set: { enabled in
                Task {
                    await audioService.updateGaplessEnabled(enabled)
                }
            }
        )
    }

    /// The slider moves with local state while dragging and commits once the
    /// drag ends, instead of round-tripping every step through the facade.
    private var crossfadeDurationBinding: Binding<Double> {
        Binding(
            get: { displayedCrossfadeDuration },
            set: { duration in
                if duration != displayedCrossfadeDuration {
                    crossfadeStepCount &+= 1
                }
                crossfadeDraft = duration
                // VoiceOver and keyboard adjustments change the value without
                // an editing session, so they commit right away.
                if !isEditingCrossfade {
                    commitCrossfadeDraft()
                }
            }
        )
    }

    private func commitCrossfadeDraft() {
        guard let duration = crossfadeDraft else { return }
        let previousCommit = crossfadeCommit
        crossfadeCommit = Task {
            await previousCommit?.value
            await audioService.updateCrossfadeDuration(duration)
            // Keep showing the draft until the facade reports it, so the
            // thumb never snaps back to the old value.
            if crossfadeDraft == duration {
                crossfadeDraft = nil
            }
        }
    }

    private var transitionModeBinding: Binding<TransitionMode> {
        Binding(
            get: { displayedTransitionMode },
            set: { mode in
                pendingTransitionMode = mode
                Task {
                    await audioService.updateTransitionMode(mode)
                    // The facade has published. A newer pick keeps its own
                    // pending value until its write returns.
                    if pendingTransitionMode == mode {
                        pendingTransitionMode = nil
                    }
                }
            }
        )
    }

    private var outputSampleRatePolicyBinding: Binding<OutputSampleRatePolicy> {
        Binding(
            get: { displayedOutputSampleRatePolicy },
            set: { policy in
                pendingOutputSampleRatePolicy = policy
                Task {
                    await audioService.updateOutputSampleRatePolicy(policy)
                    if pendingOutputSampleRatePolicy == policy {
                        pendingOutputSampleRatePolicy = nil
                    }
                }
            }
        )
    }

    private var fixedOutputSampleRateBinding: Binding<Double> {
        Binding(
            get: { audioService.fixedOutputSampleRate },
            set: { rate in
                Task {
                    await audioService.updateFixedOutputSampleRate(rate)
                }
            }
        )
    }

    private func outputSampleRatePolicyDisplayName(
        _ policy: OutputSampleRatePolicy
    ) -> LocalizedStringResource {
        switch policy {
        case .matchSource:
            "Match Source"
        case .fixed:
            "Fixed"
        }
    }

    private var replayGainModeBinding: Binding<ReplayGainMode> {
        Binding(
            get: { displayedReplayGainMode },
            set: { mode in
                pendingReplayGainMode = mode
                Task {
                    await audioService.updateReplayGainMode(mode)
                    if pendingReplayGainMode == mode {
                        pendingReplayGainMode = nil
                    }
                }
            }
        )
    }

    private var positiveGainEnabledBinding: Binding<Bool> {
        Binding(
            get: { audioService.isPositiveGainEnabled },
            set: { enabled in
                Task {
                    await audioService.updatePositiveGainEnabled(enabled)
                }
            }
        )
    }

    private var headroomEnabledBinding: Binding<Bool> {
        Binding(
            get: { audioService.isHeadroomEnabled },
            set: { enabled in
                Task {
                    await audioService.updateHeadroomEnabled(enabled)
                }
            }
        )
    }

    private func audioEngineDisplayName(
        _ engineType: AudioEngineType
    ) -> LocalizedStringResource {
        switch engineType {
        case .avAudioEngine:
            "Native Audio Engine"
        case .audioKitEngine:
            "AudioKit Engine"
        }
    }

    private func normalizePersistedEnginePreference() {
        let storedValue = UserDefaults.standard.string(forKey: AudioEnginePreference.storageKey)

        switch AudioEnginePreference(storedValue: storedValue) {
        case .automatic:
            break
        case let .requested(engineType):
            preferredAudioEngine = engineType
        case .unsupported:
            logger.warning("Unsupported audio engine preference; using the default audio engine")
            preferredAudioEngine = AudioEnginePreference.defaultEngine
        }
    }

    private func resetToDefaults() {
        preferredAudioEngine = AudioEnginePreference.defaultEngine
        crossfadeDraft = nil
        // The reset is the newest choice, so nothing pending outlives it.
        pendingOutputSampleRatePolicy = nil
        pendingTransitionMode = nil
        pendingReplayGainMode = nil
        let pendingCrossfadeCommit = crossfadeCommit
        crossfadeCommit = Task {
            // A crossfade still being committed must not land after the reset.
            await pendingCrossfadeCommit?.value
            await audioService.updateOutputSampleRatePolicy(AudioEngineConfiguration.default.outputSampleRatePolicy)
            await audioService.updateFixedOutputSampleRate(AudioEngineConfiguration.default.fixedOutputSampleRate)
            await audioService.updateGaplessEnabled(AudioEngineConfiguration.default.enableGapless)
            await audioService.updateTransitionMode(AudioEngineConfiguration.default.transitionMode)
            await audioService.updateCrossfadeDuration(AudioEngineConfiguration.default.crossfadeDuration)
            await audioService.updateReplayGainMode(AudioEngineConfiguration.default.replayGainMode)
            await audioService.updatePositiveGainEnabled(AudioEngineConfiguration.default.positiveGainEnabled)
            await audioService.updateHeadroomEnabled(AudioEngineConfiguration.default.headroomEnabled)
        }
    }
}

/// A section footer that leads with what the setting does and reveals the
/// rest of its explanation in place.
private struct ExpandableSettingsFooter: View {
    /// The section's title, so VoiceOver can tell the footers' buttons apart.
    let section: Text
    let summary: Text
    let details: Text

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            summary

            if isExpanded {
                details
                    .padding(.top, DesignTokens.Spacing.xSmall)
            }

            Button {
                withAnimation(reduceMotion ? nil : .smooth(duration: DesignTokens.Animation.quickFadeDuration)) {
                    isExpanded.toggle()
                }
            } label: {
                (isExpanded ? Text("Show Less") : Text("Learn More"))
                    .font(.footnote)
                    .foregroundStyle(.tint)
                    // The text sits right under the footer; the rest of the
                    // 44-point target extends below it.
                    .frame(minHeight: 44, alignment: .topLeading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? Text("Show less about \(section)") : Text("Learn more about \(section)"))
        }
    }
}

#Preview {
    AudioSettingsView()
        .audioEngine(AudioEngineFacade(stateManager: PlaybackStateManager()))
}
