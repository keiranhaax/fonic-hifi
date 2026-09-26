//
//  EqualizerView.swift
//  Fonic HiFi
//
//  10-band graphic equalizer UI with presets and DSP indicator
//

import SwiftUI

struct EqualizerView: View {
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var configuration = EqualizerConfiguration.default
    @State private var selectedPreset: String = "Flat"
    @State private var hasLoadedFromPersistence = false
    @State private var accessibilityApplyTask: Task<Void, Never>?

    private let presetNames = Array(EqualizerConfiguration.presets.keys).sorted()

    /// Height of each band's slider track, and of the dB scale beside it.
    private let bandTrackHeight: CGFloat = 140

    var body: some View {
        List {
            // DSP Warning Section
            if configuration.isEnabled {
                Section {
                    HStack {
                        Image(systemName: "waveform.path.ecg")
                            .foregroundStyle(.orange)
                        Text("DSP Active")
                            .font(.subheadline.bold())
                        Spacer()
                        Text("Not bit-perfect eligible")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }

            if let unavailableMessage = localizedUnavailableMessage {
                Section {
                    Label("Equalizer Unavailable", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(verbatim: unavailableMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            // Enable Toggle Section
            Section {
                Toggle("Enable Equalizer", isOn: $configuration.isEnabled)
                    .onChange(of: configuration.isEnabled) { _, _ in
                        applyConfiguration()
                    }
            } footer: {
                Text("Enabling the equalizer makes playback ineligible for bit-perfect output.")
            }

            // Preset Picker Section
            Section("Preset") {
                Picker("Preset", selection: $selectedPreset) {
                    if selectedPreset == "Custom" {
                        presetLabel("Custom")
                            .tag("Custom")
                    }
                    ForEach(presetNames, id: \.self) { name in
                        presetLabel(name)
                            .tag(name)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: selectedPreset) { _, newValue in
                    accessibilityApplyTask?.cancel()
                    if let preset = EqualizerConfiguration.presets[newValue] {
                        configuration = preset
                        applyConfiguration()
                    }
                }
            }

            // Frequency Response Curve
            Section {
                EQCurveView(configuration: configuration)
            } header: {
                Text("Frequency Response")
            }

            // Band Sliders Section
            Section("Frequency Bands") {
                // Every band stays on screen: one row when the width allows,
                // otherwise two rows of five. The scrolling row is a last
                // resort for very narrow windows, with visible indicators.
                ViewThatFits(in: .horizontal) {
                    bandRow(bandIndices)

                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.large) {
                        bandRow(Array(bandIndices.prefix(5)))
                        bandRow(Array(bandIndices.dropFirst(5)))
                    }

                    ScrollView(.horizontal) {
                        bandRow(bandIndices)
                            .padding(.bottom, DesignTokens.Spacing.small)
                    }
                    .scrollIndicators(.visible)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, DesignTokens.Spacing.small)
            }

            // Reset Button
            Section {
                Button("Reset to Flat") {
                    accessibilityApplyTask?.cancel()
                    configuration = .default
                    selectedPreset = "Flat"
                    applyConfiguration()
                }
                .foregroundStyle(.orange)
            }
        }
        .navigationTitle("Equalizer")
        .task {
            // The facade restores persistence during audio-service initialization.
            guard !hasLoadedFromPersistence else { return }
            hasLoadedFromPersistence = true

            configuration = audioEngine.equalizerConfiguration
            selectedPreset = configuration.presetName ?? "Custom"
        }
        .onDisappear {
            accessibilityApplyTask?.cancel()
        }
    }

    private var bandIndices: [Int] {
        Array(configuration.bands.indices)
    }

    private func bandRow(_ indices: [Int]) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.xSmall) {
            // The scale is decorative: each band announces its own gain. At
            // accessibility sizes the enlarged gain labels carry the values.
            if !dynamicTypeSize.isAccessibilitySize {
                gainScale
            }

            ForEach(indices, id: \.self) { index in
                bandColumn(index)
            }
        }
    }

    /// Vertical dB scale aligned with the thumb's travel on each slider track.
    private var gainScale: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text("+12 dB")
            Spacer(minLength: 0)
            Text("0 dB")
            Spacer(minLength: 0)
            Text("-12 dB")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: bandTrackHeight)
        .accessibilityHidden(true)
    }

    private func bandColumn(_ index: Int) -> some View {
        let band = configuration.bands[index]
        let frequency = Double(band.frequency)

        return VStack(spacing: DesignTokens.Spacing.xSmall) {
            VerticalSlider(
                value: $configuration.bands[index].gain,
                accessibilityLabel: LocalizedFormatters.frequency(frequency, locale: locale),
                onValueChanged: {
                    selectedPreset = "Custom"
                },
                onEditingEnded: { gain in
                    commitBandEdit(index: index, gain: gain)
                },
                onAccessibilityAdjustment: { gain in
                    scheduleAccessibilityApply(index: index, gain: gain)
                }
            )
            .frame(width: EqualizerBandSliderMetrics.minimumTargetWidth, height: bandTrackHeight)
            .disabled(!configuration.isEnabled)

            // The slider announces the frequency and gain; these labels are
            // the visual equivalent.
            Group {
                Text(verbatim: frequency.formatted(
                    .number
                        .notation(.compactName)
                        .locale(locale)
                ))
                .foregroundStyle(.secondary)

                Text(verbatim: LocalizedFormatters.gainNumber(band.gain, locale: locale))
                    .monospacedDigit()
                    .foregroundStyle(configuration.isEnabled ? gainColor(for: band.gain) : .secondary)
            }
            .font(.caption2)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .accessibilityHidden(true)
        }
        .frame(width: EqualizerBandSliderMetrics.minimumTargetWidth)
    }

    private func applyConfiguration(_ configurationToApply: EqualizerConfiguration? = nil) {
        let configurationToApply = configurationToApply ?? configuration
        Task {
            await audioEngine.applyEQ(configurationToApply)
        }
    }

    private func commitBandEdit(index: Int, gain: Float) {
        accessibilityApplyTask?.cancel()
        selectedPreset = "Custom"
        let updatedConfiguration = configurationByUpdatingBand(index: index, gain: gain)
        configuration = updatedConfiguration
        applyConfiguration(updatedConfiguration)
    }

    private func scheduleAccessibilityApply(index: Int, gain: Float) {
        selectedPreset = "Custom"
        let updatedConfiguration = configurationByUpdatingBand(index: index, gain: gain)
        configuration = updatedConfiguration

        accessibilityApplyTask?.cancel()
        accessibilityApplyTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await audioEngine.applyEQ(updatedConfiguration)
        }
    }

    private func configurationByUpdatingBand(index: Int, gain: Float) -> EqualizerConfiguration {
        var updatedConfiguration = configuration
        guard updatedConfiguration.bands.indices.contains(index) else { return updatedConfiguration }
        updatedConfiguration.bands[index].gain = gain
        updatedConfiguration.presetName = nil
        return updatedConfiguration
    }

    private var localizedUnavailableMessage: String? {
        guard case let .unsupported(engine) = audioEngine.equalizerApplicationResult else {
            return nil
        }
        return LocalizedFormatters.equalizerUnavailable(
            engineName: LocalizedFormatters.audioEngineName(engine, locale: locale),
            locale: locale
        )
    }

    @ViewBuilder
    private func presetLabel(_ name: String) -> some View {
        switch name {
        case "Flat":
            Text("Flat")
        case "Bass Boost":
            Text("Bass Boost")
        case "Treble Boost":
            Text("Treble Boost")
        case "Vocal":
            Text("Vocal")
        case "Rock":
            Text("Rock")
        default:
            Text(verbatim: name)
        }
    }

    private func gainColor(for gain: Float) -> Color {
        if gain > 0 {
            .orange
        } else if gain < 0 {
            .blue
        } else {
            .secondary
        }
    }
}

// MARK: - Band Slider Metrics

/// Geometry and gain math for the vertical band sliders, kept out of the view
/// so the 0 dB reference, the thumb position, and relative drags are testable.
enum EqualizerBandSliderMetrics {
    static let gainRange: ClosedRange<Float> = -12 ... 12
    /// VoiceOver and keyboard adjustments move one step at a time.
    static let gainStep: Float = 0.5
    static let thumbDiameter: CGFloat = 20
    static let minimumTargetWidth: CGFloat = 44

    /// Distance from the top of a track to the thumb's center for `gain`. The
    /// thumb travels between one radius from the top and one from the bottom,
    /// so it never leaves the track.
    static func thumbCenterY(for gain: Float, trackHeight: CGFloat) -> CGFloat {
        let span = gainRange.upperBound - gainRange.lowerBound
        let clamped = min(gainRange.upperBound, max(gainRange.lowerBound, gain))
        let fraction = CGFloat((clamped - gainRange.lowerBound) / span)
        return thumbDiameter / 2 + travel(for: trackHeight) * (1 - fraction)
    }

    /// The 0 dB reference line. It is a fixed point on the track and does not
    /// depend on the band's current gain.
    static func zeroLineY(trackHeight: CGFloat) -> CGFloat {
        thumbCenterY(for: 0, trackHeight: trackHeight)
    }

    /// The gain after a vertical drag that began at `startGain`. Dragging up
    /// raises the gain. The change is relative to where the drag started, so
    /// touching the slider never jumps to the touch point.
    static func gain(afterDragging translation: CGFloat, from startGain: Float, trackHeight: CGFloat) -> Float {
        let travel = travel(for: trackHeight)
        guard travel > 0 else { return snapped(startGain) }
        let span = gainRange.upperBound - gainRange.lowerBound
        return snapped(startGain + Float(-translation / travel) * span)
    }

    /// Clamps to the gain range and rounds to 0.5 dB steps; anything closer to
    /// 0 dB than one step reads as flat.
    static func snapped(_ gain: Float) -> Float {
        let clamped = min(gainRange.upperBound, max(gainRange.lowerBound, gain))
        guard abs(clamped) >= gainStep else { return 0 }
        return (clamped / gainStep).rounded() * gainStep
    }

    private static func travel(for trackHeight: CGFloat) -> CGFloat {
        max(0, trackHeight - thumbDiameter)
    }
}

// MARK: - Vertical Slider

private struct VerticalSlider: View {
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @Binding var value: Float
    let accessibilityLabel: String
    let onValueChanged: () -> Void
    let onEditingEnded: (Float) -> Void
    let onAccessibilityAdjustment: (Float) -> Void

    /// The gain when the current drag began; reset automatically when the
    /// drag ends or is cancelled.
    @GestureState private var dragStartGain: Float?

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let centerX = geometry.size.width / 2
            let thumbY = EqualizerBandSliderMetrics.thumbCenterY(for: value, trackHeight: height)
            let zeroY = EqualizerBandSliderMetrics.zeroLineY(trackHeight: height)
            let thumbDiameter = EqualizerBandSliderMetrics.thumbDiameter

            ZStack {
                // Track background
                Capsule()
                    .fill(Color(.systemGray5))
                    .frame(width: 4, height: max(0, height - thumbDiameter))
                    .position(x: centerX, y: height / 2)

                // 0 dB reference, fixed at the center of the thumb's travel
                Rectangle()
                    .fill(Color(.systemGray3))
                    .frame(width: 14, height: 1)
                    .position(x: centerX, y: zeroY)

                // Active fill between 0 dB and the thumb
                Capsule()
                    .fill(fillColor)
                    .frame(width: 4, height: abs(zeroY - thumbY))
                    .position(x: centerX, y: (zeroY + thumbY) / 2)

                // Thumb
                Circle()
                    .fill(isEnabled ? Color.white : Color(.systemGray4))
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .shadow(color: .black.opacity(isEnabled ? 0.2 : 0), radius: 2, y: 1)
                    .position(x: centerX, y: thumbY)
            }
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Rectangle())
            .gesture(dragGesture(trackHeight: height))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(LocalizedFormatters.gainAccessibilityValue(
            value,
            locale: locale
        ))
        .accessibilityAdjustableAction { direction in
            let step = EqualizerBandSliderMetrics.gainStep
            let didChange: Bool
            switch direction {
            case .increment: didChange = setValue(value + step)
            case .decrement: didChange = setValue(value - step)
            @unknown default: didChange = false
            }
            if didChange {
                onAccessibilityAdjustment(value)
            }
        }
    }

    private var fillColor: Color {
        guard isEnabled else { return Color(.systemGray3) }
        return value >= 0 ? .orange : .blue
    }

    /// A short minimum distance lets a tap or a scroll that starts on the
    /// slider pass without changing the gain.
    private func dragGesture(trackHeight: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .updating($dragStartGain) { _, startGain, _ in
                if startGain == nil {
                    startGain = value
                }
            }
            .onChanged { drag in
                setValue(EqualizerBandSliderMetrics.gain(
                    afterDragging: drag.translation.height,
                    from: dragStartGain ?? value,
                    trackHeight: trackHeight
                ))
            }
            .onEnded { _ in
                onEditingEnded(value)
            }
    }

    @discardableResult
    private func setValue(_ proposedValue: Float) -> Bool {
        let nextValue = EqualizerBandSliderMetrics.snapped(proposedValue)
        guard nextValue != value else { return false }
        value = nextValue
        onValueChanged()
        return true
    }
}

#Preview {
    NavigationStack {
        EqualizerView()
    }
    .audioEngine(AudioEngineFacade())
}
