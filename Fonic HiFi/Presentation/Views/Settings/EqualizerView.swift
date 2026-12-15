//
//  EqualizerView.swift
//  Fonic HiFi
//
//  10-band graphic equalizer UI with presets and DSP indicator
//

import SwiftUI
import UIKit

struct EqualizerView: View {
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var configuration = EqualizerConfiguration.default
    @State private var selectedPreset: String = "Flat"
    @State private var hasLoadedFromPersistence = false
    @State private var accessibilityApplyTask: Task<Void, Never>?
    /// Band columns widen with the text size so their labels stay readable.
    @ScaledMetric(relativeTo: .caption2) private var bandColumnWidth = EqualizerBandSliderMetrics.minimumTargetWidth

    private let presetNames = EqualizerPresetSelection.orderedPresetNames(EqualizerConfiguration.presets.keys)

    /// Height of each band's slider track, and of the dB scale beside it.
    private let bandTrackHeight: CGFloat = 140

    var body: some View {
        List {
            // DSP Warning Section
            if configuration.isEnabled, case .applied = audioEngine.equalizerApplicationResult {
                Section {
                    HStack {
                        // The tint is the app accent, the same hue as the curve.
                        Image(systemName: "waveform.path.ecg")
                            .foregroundStyle(.tint)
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
                        .foregroundStyle(.tint)
                    Text(verbatim: unavailableMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if let failureMessage = localizedFailureMessage {
                Section {
                    Label("Equalizer Not Applied", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.tint)
                    Text(verbatim: failureMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Try Again") {
                        applyConfiguration()
                    }
                }
                .accessibilityIdentifier("EqualizerApplyFailure")
            }

            // Enable Toggle Section. Only the listener's own change applies;
            // loading the saved configuration does not.
            Section {
                Toggle("Enable Equalizer", isOn: Binding(
                    get: { configuration.isEnabled },
                    set: { isEnabled in
                        configuration.isEnabled = isEnabled
                        applyConfiguration()
                    }
                ))
                // The root accent tint would recolor switches; they stay system green.
                .tint(.green)
            } footer: {
                Text("Enabling the equalizer makes playback ineligible for bit-perfect output.")
            }

            // Preset Picker Section
            Section("Preset") {
                Picker("Preset", selection: Binding(get: { selectedPreset }, set: selectPreset)) {
                    if selectedPreset == "Custom" {
                        presetLabel("Custom")
                            .tag("Custom")
                    }
                    ForEach(presetNames, id: \.self) { name in
                        presetLabel(name)
                            .tag(name)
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
                if dynamicTypeSize.isAccessibilitySize {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: bandColumnWidth))], spacing: DesignTokens.Spacing.large) {
                        ForEach(bandIndices, id: \.self) { index in
                            bandColumn(index)
                        }
                    }
                } else {
                    standardBands
                }
            }

            // Reset Button
            Section {
                Button("Reset to Flat") {
                    withAnimation(bandsAnimation) {
                        configuration = EqualizerPresetSelection.flat(keeping: configuration)
                    }
                    selectedPreset = "Flat"
                    applyConfiguration()
                }
            } footer: {
                Text("Sets every band to 0 dB. The equalizer stays on or off as it is.")
            }
        }
        .navigationTitle("Equalizer")
        .task {
            // The facade restores persistence during audio-service initialization.
            guard !hasLoadedFromPersistence else { return }
            hasLoadedFromPersistence = true

            // Showing the saved preset applies nothing; only a listener's pick does.
            configuration = audioEngine.equalizerConfiguration
            selectedPreset = configuration.presetName ?? "Custom"
        }
        .onDisappear {
            guard accessibilityApplyTask != nil else { return }
            applyConfiguration()
        }
    }

    private var standardBands: some View {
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

    private var bandIndices: [Int] {
        Array(configuration.bands.indices)
    }

    /// A preset or a reset moves the thumbs, their fills and the curve to the
    /// new gains together. A drag is never animated: it tracks the finger.
    private var bandsAnimation: Animation? {
        reduceMotion ? nil : .smooth(duration: 0.35)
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

                Text(verbatim: signedGain(band.gain))
                    .monospacedDigit()
                    .foregroundStyle(gainStyle(for: band.gain))
            }
            .font(.caption2)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .accessibilityHidden(true)
        }
        .frame(width: max(EqualizerBandSliderMetrics.minimumTargetWidth, bandColumnWidth))
    }

    /// A preset picked by the listener replaces the bands and keeps the
    /// equalizer on or off as it was.
    private func selectPreset(_ name: String) {
        selectedPreset = name
        guard let updated = EqualizerPresetSelection.configuration(applyingPreset: name, to: configuration) else {
            return
        }
        withAnimation(bandsAnimation) {
            configuration = updated
        }
        applyConfiguration()
    }

    private func applyConfiguration(_ configurationToApply: EqualizerConfiguration? = nil) {
        accessibilityApplyTask?.cancel()
        accessibilityApplyTask = nil
        let configurationToApply = configurationToApply ?? configuration
        Task {
            await audioEngine.applyEQ(configurationToApply)
        }
    }

    private func commitBandEdit(index: Int, gain: Float) {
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
            accessibilityApplyTask = nil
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

    private var localizedFailureMessage: String? {
        EqualizerPresetSelection.failureMessage(for: audioEngine.equalizerApplicationResult, locale: locale)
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

    /// A changed band reads in primary and a flat band, or a disabled
    /// equalizer, in secondary. No hue: the sign carries the direction.
    private func gainStyle(for gain: Float) -> HierarchicalShapeStyle {
        configuration.isEnabled && gain != 0 ? .primary : .secondary
    }

    /// "+3.0", "-2.0" or "0", so boost and cut read apart without color. The
    /// slider's spoken value is unchanged.
    private func signedGain(_ gain: Float) -> String {
        guard gain != 0 else {
            return Int.zero.formatted(.number.locale(locale))
        }
        return Double(gain).formatted(
            .number
                .precision(.fractionLength(1))
                .sign(strategy: .always(includingZero: false))
                .locale(locale)
        )
    }
}

// MARK: - Preset Selection

/// Preset and reset edits from the Equalizer screen. They change the bands
/// only; turning the equalizer on or off is the toggle's job.
enum EqualizerPresetSelection {
    static func configuration(
        applyingPreset name: String,
        to current: EqualizerConfiguration
    ) -> EqualizerConfiguration? {
        guard var preset = EqualizerConfiguration.presets[name] else { return nil }
        preset.isEnabled = current.isEnabled
        return preset
    }

    static func flat(keeping current: EqualizerConfiguration) -> EqualizerConfiguration {
        var flat = EqualizerConfiguration.default
        flat.isEnabled = current.isEnabled
        return flat
    }

    /// The stock presets in menu order: Flat, the neutral starting point,
    /// first, then the others alphabetically.
    static func orderedPresetNames(_ names: some Sequence<String>) -> [String] {
        let flat = "Flat"
        let sorted = names.sorted()
        guard sorted.contains(flat) else { return sorted }
        return [flat] + sorted.filter { $0 != flat }
    }

    /// What to show when the engine could not apply the configuration, or
    /// `nil` for every other result.
    static func failureMessage(
        for result: EqualizerApplicationResult,
        locale: Locale = .current,
        bundle: Bundle = .main
    ) -> String? {
        guard case let .failed(engine) = result else { return nil }
        let engineName = LocalizedFormatters.audioEngineName(engine, locale: locale, bundle: bundle)
        return String(
            localized: "\(engineName) couldn't apply this equalizer setting. Your setting is saved; try again.",
            bundle: bundle,
            locale: locale,
            comment: "Equalizer application failure. The placeholder is an audio engine name."
        )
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
    /// Width of the track and of its fill. Wide enough that the fill reads as
    /// part of the track beside the thumb, which covers its last 10 points.
    static let trackWidth: CGFloat = 6
    static let minimumTargetWidth: CGFloat = 44
    /// Side of the square grab area centered on the thumb. A drag has to start
    /// there, so a swipe elsewhere on the bands scrolls the list.
    static let thumbTargetSize: CGFloat = 44

    /// Whether a drag that starts on a band's thumb adjusts its gain: its
    /// movement so far or, before any movement registers, its velocity is
    /// mostly vertical. A sideways swipe is left to scrolling.
    static func beginsAdjustment(translation: CGPoint, velocity: CGPoint) -> Bool {
        if translation != .zero {
            return abs(translation.y) > abs(translation.x)
        }
        return abs(velocity.y) > abs(velocity.x)
    }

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

    /// The gains a drag marks with a firmer haptic than a plain step: flat,
    /// and either end of the range.
    static func isHapticLandmark(_ gain: Float) -> Bool {
        gain == 0 || gain == gainRange.lowerBound || gain == gainRange.upperBound
    }

    private static func travel(for trackHeight: CGFloat) -> CGFloat {
        max(0, trackHeight - thumbDiameter)
    }
}

// MARK: - Vertical Slider

private struct VerticalSlider: View {
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var value: Float
    let accessibilityLabel: String
    /// Called once when a drag that changed the gain ends.
    let onEditingEnded: (Float) -> Void
    let onAccessibilityAdjustment: (Float) -> Void

    /// The gain when the current drag began, or `nil` between drags.
    @State private var dragStartGain: Float?
    /// Bumped as a drag steps the gain: one counter for a plain step, one for
    /// reaching 0 dB or an end of the range. Counters, so a preset, a reset
    /// and the start or end of a drag never play a haptic.
    @State private var dragStepCount = 0
    @State private var dragLandmarkCount = 0

    private var isDragging: Bool {
        dragStartGain != nil
    }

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
                    .frame(width: EqualizerBandSliderMetrics.trackWidth, height: max(0, height - thumbDiameter))
                    .position(x: centerX, y: height / 2)

                // 0 dB reference, fixed at the center of the thumb's travel
                Rectangle()
                    .fill(Color(.systemGray3))
                    .frame(width: 14, height: 1)
                    .position(x: centerX, y: zeroY)

                // Active fill between 0 dB and the thumb
                BandFillShape(gain: value)
                    .fill(fillStyle)

                // Thumb. While it is dragged it grows; with Reduce Motion it
                // keeps its size and gains an accent ring instead. The
                // animation sits inside `position`, so the thumb itself
                // still tracks the finger.
                Circle()
                    .fill(isEnabled ? Color.white : Color(.systemGray4))
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .shadow(color: .black.opacity(isEnabled ? 0.2 : 0), radius: 2, y: 1)
                    .overlay {
                        if isDragging, reduceMotion {
                            Circle().strokeBorder(.tint, lineWidth: 2)
                        }
                    }
                    .scaleEffect(isDragging && !reduceMotion ? 1.25 : 1)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.15), value: isDragging)
                    .position(x: centerX, y: thumbY)

                // Grab area around the thumb. Only a drag that starts here
                // adjusts the gain; a swipe elsewhere on the bands scrolls.
                // It takes no touches while the equalizer is off.
                Color.clear
                    .frame(
                        width: EqualizerBandSliderMetrics.thumbTargetSize,
                        height: EqualizerBandSliderMetrics.thumbTargetSize
                    )
                    .contentShape(Rectangle())
                    .gesture(BandAdjustmentGesture { phase in
                        handleAdjustment(phase, trackHeight: height)
                    })
                    .allowsHitTesting(isEnabled)
                    .position(x: centerX, y: thumbY)
            }
            .opacity(isEnabled ? 1 : 0.5)
        }
        .hapticFeedback(.selection, trigger: dragStepCount)
        .hapticFeedback(.impact(weight: .medium), trigger: dragLandmarkCount)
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

    /// Boost and cut fill with the accent, like the curve; which side of the
    /// 0 dB line the fill takes shows the direction. A flat band has no fill:
    /// its shape is empty.
    private var fillStyle: AnyShapeStyle {
        isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(Color(.systemGray3))
    }

    /// A drag moves the gain relative to where it started. Only a drag that
    /// changed the gain is committed; a cancelled drag restores the starting
    /// gain, so the sliders never show a curve the engine did not receive.
    private func handleAdjustment(_ phase: BandAdjustmentGesture.Phase, trackHeight: CGFloat) {
        switch phase {
        case let .changed(translation):
            let start = dragStartGain ?? value
            if dragStartGain == nil {
                dragStartGain = start
            }
            let gain = EqualizerBandSliderMetrics.gain(
                afterDragging: translation,
                from: start,
                trackHeight: trackHeight
            )
            if setValue(gain) {
                if EqualizerBandSliderMetrics.isHapticLandmark(gain) {
                    dragLandmarkCount &+= 1
                } else {
                    dragStepCount &+= 1
                }
            }
        case .ended:
            guard let start = dragStartGain else { return }
            dragStartGain = nil
            if value != start {
                onEditingEnded(value)
            }
        case .cancelled:
            guard let start = dragStartGain else { return }
            dragStartGain = nil
            value = start
        }
    }

    @discardableResult
    private func setValue(_ proposedValue: Float) -> Bool {
        let nextValue = EqualizerBandSliderMetrics.snapped(proposedValue)
        guard nextValue != value else { return false }
        value = nextValue
        return true
    }
}

// MARK: - Band Fill

/// The fill between the 0 dB line and the thumb. A shape animated by the
/// gain, so a preset or reset moves it through every gain on the way: it
/// shrinks to nothing at 0 dB instead of sliding across the line.
private struct BandFillShape: Shape {
    var gain: Float

    var animatableData: Float {
        get { gain }
        set { gain = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let thumbY = EqualizerBandSliderMetrics.thumbCenterY(for: gain, trackHeight: rect.height)
        let zeroY = EqualizerBandSliderMetrics.zeroLineY(trackHeight: rect.height)
        let height = abs(zeroY - thumbY)
        guard height > 0 else { return Path() }

        let width = EqualizerBandSliderMetrics.trackWidth
        return Path(
            roundedRect: CGRect(
                x: rect.midX - width / 2,
                y: rect.minY + min(zeroY, thumbY),
                width: width,
                height: height
            ),
            cornerRadius: min(width, height) / 2
        )
    }
}

// MARK: - Band Adjustment Gesture

/// A one-finger pan that begins only for mostly vertical movement. A swipe
/// that fails it goes to the scrolling list or the navigation back swipe.
private struct BandAdjustmentGesture: UIGestureRecognizerRepresentable {
    enum Phase {
        /// Vertical translation in points since the drag began.
        case changed(translation: CGFloat)
        case ended
        case cancelled
    }

    let onPhase: (Phase) -> Void

    func makeCoordinator(converter _: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed, .ended:
            // UIKit can deliver the last movement with the release.
            if let translation = context.converter.localTranslation {
                onPhase(.changed(translation: translation.y))
            }
            if recognizer.state == .ended { onPhase(.ended) }
        case .cancelled, .failed:
            onPhase(.cancelled)
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            return EqualizerBandSliderMetrics.beginsAdjustment(
                translation: pan.translation(in: pan.view),
                velocity: pan.velocity(in: pan.view)
            )
        }

        /// Scrolling and back-swipe pans that start on the thumb wait for this
        /// gesture to fail, which it does at once for a sideways swipe, so a
        /// band drag is never taken over by the list.
        func gestureRecognizer(
            _: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIPanGestureRecognizer
        }
    }
}

#Preview {
    NavigationStack {
        EqualizerView()
    }
    .audioEngine(AudioEngineFacade())
}
