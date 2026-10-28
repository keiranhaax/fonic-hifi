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
                .pickerStyle(.menu)
            } header: {
                Text("Audio Engine")
            } footer: {
                Text("""
                Your preference is used when compatible with the file and playback settings. \
                The equalizer requires the native engine. \
                Source resolution and software eligibility do not verify physical output quality.
                """)
            }

            Section {
                Picker("Output Rate", selection: outputSampleRatePolicyBinding) {
                    ForEach(OutputSampleRatePolicy.allCases, id: \.self) { policy in
                        Text(outputSampleRatePolicyDisplayName(policy)).tag(policy)
                    }
                }
                // The menu picker announces its label and the current choice.
                .accessibilityIdentifier("OutputSampleRatePolicyPicker")

                if audioService.outputSampleRatePolicy == .fixed {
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
                Text("""
                Match Source asks the output for each track's own rate, so a USB DAC may click or drop audio \
                for a moment while it re-locks between tracks at different rates. Fixed keeps the output at one rate, \
                so the DAC stays locked, but the system resamples tracks recorded at any other rate. \
                Changes apply from the next track. Built-in speakers, Bluetooth, and AirPlay usually keep their own rate either way.
                """)
            }

            Section {
                Toggle("Gapless Playback", isOn: gaplessEnabledBinding)

                Picker("Transitions", selection: transitionModeBinding) {
                    Text("Off").tag(TransitionMode.off)
                    Text("Crossfade").tag(TransitionMode.crossfade)
                    Text("Smart").tag(TransitionMode.smart)
                }
                .accessibilityIdentifier("TransitionModePicker")

                if audioService.transitionMode != .off {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Crossfade")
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
                    }
                }

                Picker("Replay Gain", selection: replayGainModeBinding) {
                    Text("Off").tag(ReplayGainMode.off)
                    Text("Track").tag(ReplayGainMode.track)
                    Text("Album").tag(ReplayGainMode.album)
                }
            } header: {
                Text("Playback Features")
            } footer: {
                Text("""
                Gapless uses native boundary scheduling for compatible tracks; AudioKit uses a preloaded stop/start fallback. \
                Crossfade overlaps compatible tracks for the chosen duration, with a normal transition when unsupported. \
                Smart transitions overlap each pair by its own fade-out and fade-in from loudness analysis, keep album tracks \
                gapless, and use the crossfade duration when a track has not been analyzed or is skipped by hand. \
                Replay Gain adjusts volume from gain metadata, or from loudness analysis when a track has none. \
                Audible continuity depends on the device and route.
                """)
            }

            Section {
                Toggle("Loudness Analysis", isOn: $loudnessAnalysisEnabled)
                    .accessibilityIdentifier("LoudnessAnalysisToggle")
            } header: {
                Text("Loudness Analysis")
            } footer: {
                Text("""
                Measures each track's loudness on this device while the app is open, for smart transitions and for \
                normalizing tracks without Replay Gain tags. The analysis reads your files locally; nothing is sent anywhere.
                """)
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
            The audio engine, output sample rate, gapless playback, transitions, crossfade, and Replay Gain \
            return to their defaults. The equalizer and loudness analysis are not changed.
            """)
        }
        .task {
            normalizePersistedEnginePreference()
        }
    }

    private var displayedCrossfadeDuration: Double {
        crossfadeDraft ?? audioService.crossfadeDuration
    }

    private var crossfadeDescription: String {
        let seconds = Int(displayedCrossfadeDuration)
        return seconds == 0
            ? String(localized: "Off")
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
            get: { audioService.transitionMode },
            set: { mode in
                Task {
                    await audioService.updateTransitionMode(mode)
                }
            }
        )
    }

    private var outputSampleRatePolicyBinding: Binding<OutputSampleRatePolicy> {
        Binding(
            get: { audioService.outputSampleRatePolicy },
            set: { policy in
                Task {
                    await audioService.updateOutputSampleRatePolicy(policy)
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
            get: { audioService.replayGainMode },
            set: { mode in
                Task {
                    await audioService.updateReplayGainMode(mode)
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
        }
    }
}

#Preview {
    AudioSettingsView()
        .audioEngine(AudioEngineFacade(stateManager: PlaybackStateManager()))
}
