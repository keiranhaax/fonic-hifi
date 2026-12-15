//
//  SettingsView.swift
//  Fonic HiFi
//
//  Created by Assistant on 12/22/24.
//

import OSLog
import SwiftUI

struct SettingsView: View {
    // MARK: - AppStorage (inline toggles)

    @AppStorage(AppPreferenceKey.appearance) private var appearance = AppearanceMode.initialValue()
    @AppStorage(AppPreferenceKey.nowPlayingAnimations) private var animationEnabled = true
    @AppStorage(AppPreferenceKey.hapticFeedback) private var hapticsEnabled = true
    @AppStorage(AppPreferenceKey.showFileExtensions) private var showExtensions = true
    @AppStorage(AppPreferenceKey.artworkTheming) private var artworkThemingEnabled = true
    @AppStorage(AppPreferenceKey.artworkThemingInLightMode) private var artworkThemingLightMode = true
    @AppStorage(MetadataEnrichmentService.preferenceKey) private var automaticMetadataEnrichment = false
    @AppStorage(MetadataEnrichmentService.musicBrainzPreferenceKey) private var musicBrainzMetadataEnrichment = false
    @AppStorage(MetadataEnrichmentService.musicKitPreferenceKey) private var musicKitMetadataEnrichment = false
    @State private var showingResetConfirmation = false

    @Environment(\.dataManager) private var dataManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let logger = Log.logger(.presentation)

    var body: some View {
        NavigationStack {
            List {
                Section("Sound") {
                    NavigationLink {
                        AudioSettingsView()
                    } label: {
                        SettingsRow(
                            icon: "speaker.wave.3.fill",
                            iconColor: DesignTokens.Settings.amber,
                            title: "Audio Settings",
                            subtitle: "Engine and playback settings",
                        )
                    }

                    NavigationLink {
                        EqualizerView()
                    } label: {
                        SettingsRow(
                            icon: "slider.horizontal.3",
                            iconColor: DesignTokens.Settings.terracotta,
                            title: "Equalizer",
                            subtitle: "10-band graphic EQ"
                        )
                    }

                    NavigationLink {
                        SignalPathView()
                    } label: {
                        SettingsRow(
                            icon: "waveform.path.ecg",
                            iconColor: DesignTokens.Settings.sage,
                            title: "Signal Path",
                            subtitle: "Source, processing, and output evidence"
                        )
                    }

                    NavigationLink {
                        PlaybackHealthView()
                    } label: {
                        SettingsRow(
                            icon: "waveform.path",
                            iconColor: DesignTokens.Settings.slate,
                            title: "Playback Health",
                            subtitle: "Recent recovery and reliability events"
                        )
                    }
                }

                Section("Appearance") {
                    Picker(selection: $appearance) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    } label: {
                        SettingsRow(
                            icon: "circle.lefthalf.filled",
                            iconColor: DesignTokens.Settings.warmGrey,
                            title: "Appearance"
                        )
                    }
                    .accessibilityIdentifier("AppearancePicker")

                    Toggle(isOn: $artworkThemingEnabled) {
                        SettingsRow(
                            icon: "paintpalette.fill",
                            iconColor: DesignTokens.Settings.terracotta,
                            title: "Artwork Theming"
                        )
                    }
                    // The root accent tint would recolor switches; they stay system green.
                    .tint(.green)

                    Toggle(isOn: $artworkThemingLightMode) {
                        SettingsRow(
                            icon: "sun.max.fill",
                            iconColor: DesignTokens.Settings.amber,
                            title: "Theme in Light Mode"
                        )
                    }
                    .tint(.green)
                    .disabled(!artworkThemingEnabled)

                    Toggle(isOn: $animationEnabled) {
                        SettingsRow(
                            icon: "waveform.circle.fill",
                            iconColor: DesignTokens.Settings.slate,
                            title: "Now Playing Animations"
                        )
                    }
                    .tint(.green)
                    .accessibilityHint("Controls artwork and playback-control motion. System navigation is unchanged.")
                    .accessibilityIdentifier("NowPlayingAnimationsToggle")
                }

                Section("Feedback") {
                    Toggle(isOn: $hapticsEnabled) {
                        SettingsRow(
                            icon: "hand.tap.fill",
                            iconColor: DesignTokens.Settings.warmGrey,
                            title: "Haptic Feedback"
                        )
                    }
                    .tint(.green)
                }

                Section("Library & Storage") {
                    Toggle(isOn: $automaticMetadataEnrichment) {
                        SettingsRow(
                            icon: "photo.on.rectangle",
                            iconColor: DesignTokens.Settings.terracotta,
                            title: "Automatically find artwork & details",
                            subtitle: "Uses artist and album names to download missing artwork and information from TheAudioDB."
                        )
                    }
                    .tint(.green)
                    .accessibilityIdentifier("AutomaticMetadataEnrichmentToggle")
                    .disabled(dataManager?.mutationPolicy != .normal)

                    if !automaticMetadataEnrichment {
                        if musicKitMetadataEnrichment {
                            Text("Turning lookups back on will also resume Apple Music fallback.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if musicBrainzMetadataEnrichment {
                            Text("Turning lookups back on will also resume MusicBrainz and Cover Art Archive.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    if automaticMetadataEnrichment, let service = dataManager?.metadataEnrichmentService {
                        MetadataEnrichmentStatusView(service: service)
                        MusicKitEnrichmentControl(service: service, enabled: $musicKitMetadataEnrichment)
                        Toggle("MusicBrainz & Cover Art Archive", isOn: $musicBrainzMetadataEnrichment)
                            .tint(.green)
                            .accessibilityIdentifier("MusicBrainzEnrichmentToggle")
                        Text("""
                        Also send artist and album names or barcodes to MusicBrainz to match releases, and download matching covers from Cover Art Archive.
                        Accepted details stay on this device.
                        """)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let service = dataManager?.metadataEnrichmentService {
                        NavigationLink {
                            MetadataEnrichmentReviewView(service: service, enabled: automaticMetadataEnrichment)
                        } label: {
                            SettingsRow(
                                icon: "checklist",
                                iconColor: DesignTokens.Settings.sage,
                                title: "Review Artwork & Details"
                            )
                        }
                    }

                    NavigationLink {
                        FileManagerView()
                    } label: {
                        SettingsRow(
                            icon: "folder.fill",
                            iconColor: DesignTokens.Settings.slate,
                            title: "File Manager",
                            subtitle: "Browse and manage imported files"
                        )
                    }

                    Toggle(isOn: $showExtensions) {
                        SettingsRow(
                            icon: "doc.text.fill",
                            iconColor: DesignTokens.Settings.warmGrey,
                            title: "Show File Extensions"
                        )
                    }
                    .tint(.green)
                }

                Section("About") {
                    NavigationLink {
                        AboutView()
                    } label: {
                        SettingsRow(
                            icon: "info.circle.fill",
                            iconColor: DesignTokens.Settings.slate,
                            title: "About Fonic HiFi",
                            subtitle: appVersionString
                        )
                    }

                    NavigationLink {
                        PrivacyPolicyView()
                    } label: {
                        SettingsRow(
                            icon: "hand.raised.fill",
                            iconColor: DesignTokens.Settings.sage,
                            title: "Privacy Policy"
                        )
                    }

                    NavigationLink {
                        TermsOfServiceView()
                    } label: {
                        SettingsRow(
                            icon: "doc.text.fill",
                            iconColor: DesignTokens.Settings.warmGrey,
                            title: "Terms of Service"
                        )
                    }

                    Button(role: .destructive) {
                        showingResetConfirmation = true
                    } label: {
                        SettingsRow(
                            icon: "arrow.counterclockwise",
                            iconColor: DesignTokens.Settings.terracotta,
                            title: "Reset App Preferences"
                        )
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbarTitleDisplayMode(dynamicTypeSize.isAccessibilitySize ? .inline : .inlineLarge)
            .alert(
                "Reset app preferences?",
                isPresented: $showingResetConfirmation
            ) {
                Button("Reset Preferences", role: .destructive) {
                    resetSettings()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("""
                Appearance, animations, haptics, file extensions, and artwork theming return to their defaults, \
                and automatic artwork and details lookups turn off. Audio and equalizer settings stay as they are. \
                Your music library and imported files are not deleted.
                """)
            }
        }
    }

    // MARK: - Computed Properties

    private var appVersionString: LocalizedStringResource {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return LocalizedStringResource(
            "Version \(version) (\(build))",
            comment: "App version followed by the build number"
        )
    }

    // MARK: - Actions

    /// Resets exactly the preferences named in the confirmation message.
    private func resetSettings() {
        appearance = .system
        animationEnabled = true
        hapticsEnabled = true
        showExtensions = true
        artworkThemingEnabled = true
        artworkThemingLightMode = true
        automaticMetadataEnrichment = false
        musicBrainzMetadataEnrichment = false
        musicKitMetadataEnrichment = false
        logger.info("Reset app preferences to defaults")
    }
}

private struct MetadataEnrichmentStatusView: View {
    @ObservedObject var service: MetadataEnrichmentService

    var body: some View {
        if !service.status.isEmpty {
            HStack {
                if service.isRunning { ProgressView() }
                Text(service.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

private struct MusicKitEnrichmentControl: View {
    @ObservedObject var service: MetadataEnrichmentService
    @Binding var enabled: Bool

    var body: some View {
        if enabled {
            Toggle("Apple Music fallback", isOn: $enabled)
                .tint(.green)
                .accessibilityIdentifier("MusicKitEnrichmentToggle")
        } else {
            Button {
                Task { if await service.connectMusicKit() { enabled = true } }
            } label: {
                HStack {
                    Text("Connect Apple Music")
                    if service.isConnectingMusicKit {
                        Spacer()
                        // The status line below says what is happening; the
                        // spinner shows the greyed-out button is still working.
                        ProgressView()
                            .accessibilityHidden(true)
                    }
                }
            }
            .accessibilityIdentifier("ConnectMusicKitButton")
            .disabled(service.isConnectingMusicKit)
        }
        Text("Optionally send artist and album names or barcodes to Apple Music to find missing details and artwork. Audio files and listening history stay on this device.")
            .font(.caption).foregroundStyle(.secondary)
        if !service.musicKitStatus.isEmpty {
            Text(service.musicKitStatus).font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("MusicKitConnectionStatus")
        }
    }
}

// MARK: - Settings Row Component

struct SettingsRow: View {
    let icon: String
    let iconColor: Color
    let title: LocalizedStringResource
    var subtitle: LocalizedStringResource?

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(
                cornerRadius: DesignTokens.Settings.iconTileCornerRadius,
                style: .continuous
            )
                .fill(iconColor)
                .frame(
                    width: DesignTokens.Settings.iconTileSize,
                    height: DesignTokens.Settings.iconTileSize
                )
                .overlay {
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)

                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Preview

#Preview {
    if let importService = DataManager.makePreviewImportService() {
        SettingsView()
            .audioEngine(AudioEngineFacade())
            .importService(importService)
    } else {
        Text("Preview unavailable")
    }
}
