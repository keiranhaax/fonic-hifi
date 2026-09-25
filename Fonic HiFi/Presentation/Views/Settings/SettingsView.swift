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

    @AppStorage("darkModeEnabled") private var darkModeEnabled = true
    @AppStorage("showNowPlayingAnimation") private var animationEnabled = true
    @AppStorage("enableHapticFeedback") private var hapticsEnabled = true
    @AppStorage("showFileExtensions") private var showExtensions = true
    @AppStorage("artworkThemingEnabled") private var artworkThemingEnabled = true
    @AppStorage("artworkThemingLightMode") private var artworkThemingLightMode = true
    @AppStorage(MetadataEnrichmentService.preferenceKey) private var automaticMetadataEnrichment = false
    @AppStorage(MetadataEnrichmentService.musicBrainzPreferenceKey) private var musicBrainzMetadataEnrichment = false
    @AppStorage(MetadataEnrichmentService.musicKitPreferenceKey) private var musicKitMetadataEnrichment = false
    @State private var showingResetConfirmation = false

    @Environment(\.themePalette) private var theme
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
                            title: "Audio Engine",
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
                            subtitle: "10-band parametric EQ"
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
                    Toggle(isOn: $darkModeEnabled) {
                        SettingsRow(
                            icon: "moon.fill",
                            iconColor: DesignTokens.Settings.warmGrey,
                            title: "Dark Mode"
                        )
                    }

                    Toggle(isOn: $artworkThemingEnabled) {
                        SettingsRow(
                            icon: "paintpalette.fill",
                            iconColor: DesignTokens.Settings.terracotta,
                            title: "Artwork Theming"
                        )
                    }

                    Toggle(isOn: $artworkThemingLightMode) {
                        SettingsRow(
                            icon: "sun.max.fill",
                            iconColor: DesignTokens.Settings.amber,
                            title: "Theme in Light Mode"
                        )
                    }
                    .disabled(!artworkThemingEnabled)

                    Toggle(isOn: $animationEnabled) {
                        SettingsRow(
                            icon: "waveform.circle.fill",
                            iconColor: DesignTokens.Settings.slate,
                            title: "Now Playing Animations"
                        )
                    }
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
                    .accessibilityIdentifier("AutomaticMetadataEnrichmentToggle")
                    .disabled(dataManager?.mutationPolicy != .normal)

                    if automaticMetadataEnrichment, let service = dataManager?.metadataEnrichmentService {
                        MetadataEnrichmentStatusView(service: service)
                        MusicKitEnrichmentControl(service: service, enabled: $musicKitMetadataEnrichment)
                        Toggle("MusicBrainz & Cover Art Archive", isOn: $musicBrainzMetadataEnrichment)
                            .accessibilityIdentifier("MusicBrainzEnrichmentToggle")
                        Text("""
                        Also send artist and album names or barcodes to MusicBrainz to match releases, and download matching covers from Cover Art Archive.
                        Accepted details stay on this device.
                        """)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let service = dataManager?.metadataEnrichmentService {
                        NavigationLink("Review Artwork & Details") {
                            MetadataEnrichmentReviewView(service: service, enabled: automaticMetadataEnrichment)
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

                    Button {
                        exportSettings()
                    } label: {
                        SettingsRow(
                            icon: "square.and.arrow.up",
                            iconColor: DesignTokens.Settings.sage,
                            title: "Export Settings"
                        )
                    }

                    Button {
                        importSettings()
                    } label: {
                        SettingsRow(
                            icon: "square.and.arrow.down",
                            iconColor: DesignTokens.Settings.amber,
                            title: "Import Settings"
                        )
                    }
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
                            title: "Reset All Settings"
                        )
                    }
                }
            }
            .tint(theme.accent)
            .navigationTitle("Settings")
            .toolbarTitleDisplayMode(dynamicTypeSize.isAccessibilitySize ? .inline : .inlineLarge)
            .alert(
                "Reset all settings?",
                isPresented: $showingResetConfirmation
            ) {
                Button("Reset Settings", role: .destructive) {
                    resetSettings()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Playback, appearance, haptics, file display, and artwork theme preferences return to defaults. Your music library and imported files are not deleted.")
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

    private func exportSettings() {
        logger.info("Exporting settings")
    }

    private func importSettings() {
        logger.info("Importing settings")
    }

    private func resetSettings() {
        darkModeEnabled = true
        animationEnabled = true
        hapticsEnabled = true
        showExtensions = true
        artworkThemingEnabled = true
        artworkThemingLightMode = true
        automaticMetadataEnrichment = false
        musicBrainzMetadataEnrichment = false
        musicKitMetadataEnrichment = false
        logger.info("Reset all settings to defaults")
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
                .accessibilityIdentifier("MusicKitEnrichmentToggle")
        } else {
            Button("Connect Apple Music") {
                Task { if await service.connectMusicKit() { enabled = true } }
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
