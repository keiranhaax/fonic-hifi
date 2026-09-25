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

/// Quiet technical readout that opens the current playback path.
struct SignalPathBadge: View {
    struct Presentation: Equatable {
        let title: String
        let systemImage: String
        let accessibilityValue: String
    }

    let eligibility: SignalPathEligibility
    var technicalReadout: String?
    let action: () -> Void

    init(
        eligibility: SignalPathEligibility,
        technicalReadout: String? = nil,
        action: @escaping () -> Void
    ) {
        self.eligibility = eligibility
        self.technicalReadout = technicalReadout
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

    var body: some View {
        let presentation = Self.presentation(for: eligibility)

        Button(action: action) {
            Text(technicalReadout ?? String(localized: "Signal Path"))
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .foregroundStyle(.secondary)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Playback signal path")
        .accessibilityValue(
            [technicalReadout, presentation.accessibilityValue].compactMap { $0 }.joined(separator: ". ")
        )
        .accessibilityHint("Opens technical playback details")
        .accessibilityIdentifier("SignalPathBadge")
    }

}

#Preview {
    VStack(spacing: DesignTokens.Spacing.medium) {
        SignalPathBadge(eligibility: .eligible, action: {})
        SignalPathBadge(eligibility: .ineligible, action: {})
        SignalPathBadge(eligibility: .unavailable, action: {})
    }
    .padding()
}
