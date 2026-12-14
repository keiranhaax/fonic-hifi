//
//  EQCurveView.swift
//  Fonic HiFi
//
//  Frequency response curve visualization for the 10-band EQ
//

import SwiftUI

struct EQCurveView: View {
    let configuration: EqualizerConfiguration
    @Environment(\.locale) private var locale

    /// The accent while the equalizer shapes the sound; neutral while it is off.
    /// The tint carries the accent: the root view sets it from the asset because
    /// the asset's global accent is not applied at runtime.
    private var curveStyle: AnyShapeStyle {
        configuration.isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.secondary)
    }

    /// Strongest at the ends of the gain range and faint at the 0 dB line, so
    /// the fill reads as the distance between the curve and flat.
    private var fillFade: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .black.opacity(0.45), location: 0),
                .init(color: .black.opacity(0.08), location: 0.5),
                .init(color: .black.opacity(0.45), location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    var body: some View {
        let frequencies = configuration.bands.map { Double($0.frequency) }
        let gains = EQGainVector(configuration.bands.map { Double($0.gain) })

        // The grid is static. The curve, its fill and the band markers are
        // shapes driven by the band gains, so a preset or reset animates
        // them together with the band sliders.
        ZStack {
            Canvas { context, size in
                drawGrid(context: context, size: size)
            }

            // Fill between the curve and the 0 dB line
            if configuration.isEnabled {
                EQCurveShape(gains: gains, frequencies: frequencies, closesAtZeroLine: true)
                    .fill(.tint)
                    .mask { fillFade }
            }

            EQCurveShape(gains: gains, frequencies: frequencies, closesAtZeroLine: false)
                .stroke(curveStyle, lineWidth: 2)

            // Small circle at each band's current position
            EQBandMarkersShape(gains: gains, frequencies: frequencies)
                .fill(.white)
            EQBandMarkersShape(gains: gains, frequencies: frequencies)
                .stroke(curveStyle, lineWidth: 1)
        }
        .frame(height: 120)
        .background(Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium))
        // The sliders carry each band; the curve reads as one summary.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Frequency response curve")
        .accessibilityValue(Self.accessibilitySummary(for: configuration, locale: locale))
        .accessibilityAddTraits(.isImage)
    }

    /// The curve's shape in three regions, such as "Bass +4 decibels, mids
    /// -1 decibels, treble +3.5 decibels", or "Flat".
    nonisolated static func accessibilitySummary(
        for configuration: EqualizerConfiguration,
        locale: Locale = .current,
        bundle: Bundle = .main
    ) -> String {
        let bands = configuration.bands
        guard bands.contains(where: { $0.gain != 0 }) else {
            return String(localized: "Flat", bundle: bundle, locale: locale, comment: "Equalizer curve with every band at 0 dB")
        }
        func average(_ range: Range<Float>) -> String {
            let gains = bands.filter { range.contains($0.frequency) }.map(\.gain)
            let mean = gains.isEmpty ? 0 : gains.reduce(0, +) / Float(gains.count)
            let rounded = (Double(mean) * 2).rounded() / 2
            return rounded.formatted(
                .number
                    .precision(.fractionLength(0 ... 1))
                    .sign(strategy: .always(includingZero: false))
                    .locale(locale)
            )
        }
        let bass = average(0 ..< 250)
        let mids = average(250 ..< 4000)
        let treble = average(4000 ..< 30000)
        return String(
            localized: "Bass \(bass) decibels, mids \(mids) decibels, treble \(treble) decibels",
            bundle: bundle,
            locale: locale,
            comment: "VoiceOver summary of the equalizer curve. Each placeholder is an average gain."
        )
    }

    private func drawGrid(context: GraphicsContext, size: CGSize) {
        let gridColor = Color.gray.opacity(0.3)

        // Horizontal center line (0 dB)
        let centerY = EQCurveGeometry.y(forGain: 0, height: size.height)
        var centerPath = Path()
        centerPath.move(to: CGPoint(x: 0, y: centerY))
        centerPath.addLine(to: CGPoint(x: size.width, y: centerY))
        context.stroke(centerPath, with: .color(gridColor), lineWidth: 1)

        // +6 dB and -6 dB lines
        let topY = EQCurveGeometry.y(forGain: 6, height: size.height)
        var topPath = Path()
        topPath.move(to: CGPoint(x: 0, y: topY))
        topPath.addLine(to: CGPoint(x: size.width, y: topY))
        context.stroke(topPath, with: .color(gridColor.opacity(0.5)), lineWidth: 0.5)

        let bottomY = EQCurveGeometry.y(forGain: -6, height: size.height)
        var bottomPath = Path()
        bottomPath.move(to: CGPoint(x: 0, y: bottomY))
        bottomPath.addLine(to: CGPoint(x: size.width, y: bottomY))
        context.stroke(bottomPath, with: .color(gridColor.opacity(0.5)), lineWidth: 0.5)
    }
}

// MARK: - Curve Geometry

/// Maps frequencies and gains onto the curve's canvas. The grid, the curve
/// and the band markers share it, so they always agree.
enum EQCurveGeometry {
    static let frequencyRange: ClosedRange<Double> = 20 ... 20000
    static let gainRange: ClosedRange<Double> = -12 ... 12
    /// Room kept above +12 dB and below -12 dB, so the curve's stroke and the
    /// band markers are drawn whole at the ends of the range instead of being
    /// cut by the canvas edge.
    static let verticalInset: CGFloat = 6

    static func x(forFrequency frequency: Double, width: CGFloat) -> CGFloat {
        let logMin = log10(frequencyRange.lowerBound)
        let logMax = log10(frequencyRange.upperBound)
        return CGFloat((log10(frequency) - logMin) / (logMax - logMin)) * width
    }

    static func frequency(atX x: CGFloat, width: CGFloat) -> Double {
        let logMin = log10(frequencyRange.lowerBound)
        let logMax = log10(frequencyRange.upperBound)
        return pow(10, logMin + Double(x / width) * (logMax - logMin))
    }

    static func y(forGain gain: Double, height: CGFloat) -> CGFloat {
        let normalized = (gain - gainRange.lowerBound) / (gainRange.upperBound - gainRange.lowerBound)
        return verticalInset + (height - 2 * verticalInset) * CGFloat(1 - normalized)
    }

    static func interpolatedGain(at frequency: Double, frequencies: [Double], gains: EQGainVector) -> Double {
        guard let lowest = frequencies.first, let highest = frequencies.last else { return 0 }

        // Find surrounding bands
        for index in 0 ..< (frequencies.count - 1) {
            let lower = frequencies[index]
            let upper = frequencies[index + 1]

            if frequency >= lower && frequency <= upper {
                // Use logarithmic interpolation for frequency
                let t = (log10(frequency) - log10(lower)) / (log10(upper) - log10(lower))

                // Smooth interpolation using cosine for natural curve
                let smoothT = (1 - cos(t * .pi)) / 2
                return gains[index] + smoothT * (gains[index + 1] - gains[index])
            }
        }

        // Edge cases - use shelf behavior: the first and last bands extend flat.
        if frequency < lowest {
            return gains[0]
        }
        if frequency > highest {
            return gains[frequencies.count - 1]
        }

        return 0
    }
}

// MARK: - Animatable Gains

/// The band gains as one animatable value, so the curve can move between two
/// equalizer settings. A missing entry counts as 0 dB, which makes the empty
/// vector the additive zero for any number of bands.
struct EQGainVector: VectorArithmetic, Sendable {
    private var values: [Double]

    init(_ values: [Double] = []) {
        self.values = values
    }

    static var zero: EQGainVector {
        EQGainVector()
    }

    subscript(index: Int) -> Double {
        values.indices.contains(index) ? values[index] : 0
    }

    var magnitudeSquared: Double {
        values.reduce(0) { $0 + $1 * $1 }
    }

    mutating func scale(by rhs: Double) {
        for index in values.indices {
            values[index] *= rhs
        }
    }

    static func == (lhs: EQGainVector, rhs: EQGainVector) -> Bool {
        (0 ..< max(lhs.values.count, rhs.values.count)).allSatisfy { lhs[$0] == rhs[$0] }
    }

    static func + (lhs: EQGainVector, rhs: EQGainVector) -> EQGainVector {
        combine(lhs, rhs, +)
    }

    static func - (lhs: EQGainVector, rhs: EQGainVector) -> EQGainVector {
        combine(lhs, rhs, -)
    }

    private static func combine(
        _ lhs: EQGainVector,
        _ rhs: EQGainVector,
        _ operation: (Double, Double) -> Double
    ) -> EQGainVector {
        EQGainVector((0 ..< max(lhs.values.count, rhs.values.count)).map { operation(lhs[$0], rhs[$0]) })
    }
}

// MARK: - Curve Shapes

/// The response curve through the band gains, or the area between it and the
/// 0 dB line.
private struct EQCurveShape: Shape {
    var gains: EQGainVector
    let frequencies: [Double]
    let closesAtZeroLine: Bool

    var animatableData: EQGainVector {
        get { gains }
        set { gains = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 0, !frequencies.isEmpty else { return path }
        let points = 200

        for index in 0 ..< points {
            let x = CGFloat(index) / CGFloat(points - 1) * rect.width
            let frequency = EQCurveGeometry.frequency(atX: x, width: rect.width)
            let gain = EQCurveGeometry.interpolatedGain(at: frequency, frequencies: frequencies, gains: gains)
            let point = CGPoint(
                x: rect.minX + x,
                y: rect.minY + EQCurveGeometry.y(forGain: gain, height: rect.height)
            )

            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }

        if closesAtZeroLine {
            let zeroY = rect.minY + EQCurveGeometry.y(forGain: 0, height: rect.height)
            path.addLine(to: CGPoint(x: rect.maxX, y: zeroY))
            path.addLine(to: CGPoint(x: rect.minX, y: zeroY))
            path.closeSubpath()
        }
        return path
    }
}

/// A small circle at each band's frequency and gain.
private struct EQBandMarkersShape: Shape {
    var gains: EQGainVector
    let frequencies: [Double]

    var animatableData: EQGainVector {
        get { gains }
        set { gains = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        for (index, frequency) in frequencies.enumerated() {
            let x = rect.minX + EQCurveGeometry.x(forFrequency: frequency, width: rect.width)
            let y = rect.minY + EQCurveGeometry.y(forGain: gains[index], height: rect.height)
            path.addEllipse(in: CGRect(x: x - 3, y: y - 3, width: 6, height: 6))
        }
        return path
    }
}

#Preview {
    VStack {
        EQCurveView(configuration: .default)
            .padding()

        if let bassBoost = EqualizerConfiguration.presets["Bass Boost"] {
            EQCurveView(configuration: bassBoost)
                .padding()
        }

        if let rock = EqualizerConfiguration.presets["Rock"] {
            EQCurveView(configuration: rock)
                .padding()
        }
    }
    .background(Color(.systemBackground))
}
