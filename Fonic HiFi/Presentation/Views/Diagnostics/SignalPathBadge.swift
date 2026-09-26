import SwiftUI

/// Technical metadata shown beneath the artist in Now Playing.
///
/// Track snapshots contain compatibility defaults, so each field is validated
/// independently before falling back to measured/reporting signal-path data.
struct TechnicalReadout: Equatable {
    let format: String?
    let sampleRate: Double?
    let bitDepth: Int?
    let isLossless: Bool

    var codec: String? { format }

    init(
        currentTrack: PlayableTrackSnapshot?,
        signalPath: SignalPathSnapshot?
    ) {
        let source = signalPath?.source
        let trackFormat = currentTrack?.audioFormat.trimmingCharacters(in: .whitespacesAndNewlines)
        let specificTrackFormat = Self.specificFormat(trackFormat)
        let sourceFormat = Self.specificFormat(source?.codec)

        if let specificTrackFormat {
            format = specificTrackFormat
        } else if let sourceFormat {
            format = sourceFormat
        } else if currentTrack?.isLossless == true {
            format = "Lossless"
        } else {
            format = nil
        }

        let trackRate = currentTrack?.sampleRate
        if let validTrackRate = Self.validRate(trackRate) {
            sampleRate = validTrackRate
        } else {
            sampleRate = Self.validRate(source?.sampleRate)
        }

        let trackDepth = currentTrack?.bitDepth ?? 0
        bitDepth = trackDepth > 0 ? trackDepth : ((source?.bitDepth ?? 0) > 0 ? source?.bitDepth : nil)
        isLossless = currentTrack?.isLossless == true
    }

    init(
        format: String?,
        sampleRate: Double?,
        bitDepth: Int?,
        isLossless: Bool = false
    ) {
        self.format = Self.specificFormat(format)
        self.sampleRate = Self.validRate(sampleRate)
        self.bitDepth = bitDepth.flatMap { $0 > 0 ? $0 : nil }
        self.isLossless = isLossless
    }

    static func make(
        currentTrack: PlayableTrackSnapshot?,
        signalPath: SignalPathSnapshot?
    ) -> Self {
        Self(currentTrack: currentTrack, signalPath: signalPath)
    }

    func string(
        locale: Locale = .current,
        bundle: Bundle = .main
    ) -> String? {
        var components: [String] = []
        if let format {
            components.append(format)
        }

        var formatDetails: [String] = []
        if let sampleRate {
            formatDetails.append(
                LocalizedFormatters.sampleRateKilohertz(
                    sampleRate,
                    locale: locale,
                    bundle: bundle
                )
            )
        }
        if let bitDepth {
            formatDetails.append(
                String(
                    localized: "\(bitDepth)-bit",
                    bundle: bundle,
                    locale: locale,
                    comment: "Audio bit depth shown in the signal-path readout"
                )
            )
        }

        if !formatDetails.isEmpty {
            components.append(formatDetails.joined(separator: " / "))
        }

        guard !components.isEmpty else { return nil }
        return components.joined(separator: " · ")
    }

    var text: String? { string() }

    /// Lossless tier for the visible quality badge, or `nil` for lossy or
    /// unknown sources. Hi-Res matches the library's quality labels: lossless
    /// above 48 kHz or deeper than 16 bits.
    var losslessTier: LosslessTier? {
        guard isLossless else { return nil }
        if (sampleRate ?? 0) > 48_000 || (bitDepth ?? 0) > 16 {
            return .hiResLossless
        }
        return .lossless
    }

    private static func specificFormat(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized.caseInsensitiveCompare("unknown") != .orderedSame else {
            return nil
        }
        return normalized
    }

    private static func validRate(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }
}

/// Quality tier shown as a badge next to the technical readout.
enum LosslessTier: Equatable {
    case lossless
    case hiResLossless

    var title: String {
        switch self {
        case .lossless: String(localized: "Lossless")
        case .hiResLossless: String(localized: "Hi-Res Lossless")
        }
    }
}

/// Quiet technical readout that opens the current playback path. A quality
/// badge and the eligibility symbol keep the verdict visible, not only spoken.
struct SignalPathBadge: View {
    struct Presentation: Equatable {
        let title: String
        let systemImage: String
        let accessibilityValue: String
    }

    let eligibility: SignalPathEligibility
    var technicalReadout: String?
    var losslessTier: LosslessTier?
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        eligibility: SignalPathEligibility,
        technicalReadout: String? = nil,
        losslessTier: LosslessTier? = nil,
        action: @escaping () -> Void
    ) {
        self.eligibility = eligibility
        self.technicalReadout = technicalReadout
        self.losslessTier = losslessTier
        self.action = action
    }

    static func presentation(for eligibility: SignalPathEligibility) -> Presentation {
        switch eligibility {
        case .eligible:
            Presentation(
                title: "Eligible",
                systemImage: "checkmark.seal.fill",
                accessibilityValue: "Eligible based on measured engine evidence. Physical output is not measured."
            )
        case .ineligible:
            Presentation(
                title: "Needs Changes",
                systemImage: "exclamationmark.triangle.fill",
                accessibilityValue: "Not eligible. Open the signal path for details."
            )
        case .unavailable:
            Presentation(
                title: "Unverified",
                systemImage: "questionmark.circle.fill",
                accessibilityValue: "Signal path has not been verified for the loaded track."
            )
        }
    }

    /// Spoken value: the quality tier, the readout, then the eligibility.
    static func accessibilityValue(
        eligibility: SignalPathEligibility,
        technicalReadout: String?,
        losslessTier: LosslessTier?
    ) -> String {
        [
            losslessTier?.title,
            technicalReadout,
            presentation(for: eligibility).accessibilityValue,
        ]
        .compactMap { $0 }
        .joined(separator: ". ")
    }

    var body: some View {
        let presentation = Self.presentation(for: eligibility)

        Button(action: action) {
            badgeContent(presentation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Playback signal path")
        .accessibilityValue(
            Self.accessibilityValue(
                eligibility: eligibility,
                technicalReadout: technicalReadout,
                losslessTier: losslessTier
            )
        )
        .accessibilityHint("Opens technical playback details")
        .accessibilityIdentifier("SignalPathBadge")
    }

    private func badgeContent(_ presentation: Presentation) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DesignTokens.Spacing.xSmall))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.small))

        return layout {
            if let losslessTier {
                // Content-layer label, not glass: it annotates the track.
                // It keeps its full width; the readout wraps instead.
                Text(losslessTier.title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: .capsule)
                    .layoutPriority(1)
            }

            Label {
                Text(technicalReadout ?? String(localized: "Signal Path"))
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                // The symbol shape carries the verdict, so it never depends on color.
                Image(systemName: presentation.systemImage)
            }
            .labelStyle(.titleAndIcon)
        }
    }
}

#Preview {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
        SignalPathBadge(
            eligibility: .eligible,
            technicalReadout: "FLAC · 96 kHz / 24-bit",
            losslessTier: .hiResLossless,
            action: {}
        )
        SignalPathBadge(
            eligibility: .ineligible,
            technicalReadout: "ALAC · 44.1 kHz / 16-bit",
            losslessTier: .lossless,
            action: {}
        )
        SignalPathBadge(eligibility: .unavailable, technicalReadout: "MP3 · 44.1 kHz", action: {})
    }
    .padding()
    .background(Color.black)
    .preferredColorScheme(.dark)
}
