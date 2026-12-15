import SwiftUI

/// Technical metadata shown beneath the artist in Now Playing.
///
/// Track snapshots contain compatibility defaults, so each field is validated
/// independently. The format name prefers the track's catalog codec. Rate and
/// depth prefer the file's own format when the signal path was read for the
/// track on screen, since the stored values can disagree with the file, and
/// fall back to the catalog, then to whatever path data there is.
struct TechnicalReadout: Equatable {
    let format: String?
    let sampleRate: Double?
    let bitDepth: Int?
    let isLossless: Bool
    /// The current track's own signal path grades eligible with its output
    /// measured at this readout's source rate. Only then may the pill call
    /// the playback lossless; otherwise it names the source.
    let pathIsLosslessAtSourceRate: Bool

    var codec: String? { format }

    init(
        currentTrack: PlayableTrackSnapshot?,
        signalPath: SignalPathSnapshot?
    ) {
        // A snapshot known to describe another track (the controller publishes
        // a new track before its path is re-measured) supplies nothing; one
        // without a track ID is still a fallback.
        let describesOtherTrack = signalPath?.trackID != nil && signalPath?.trackID != currentTrack?.id
        let source = describesOtherTrack ? nil : signalPath?.source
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

        let pathIsCurrent = currentTrack != nil && signalPath?.trackID == currentTrack?.id
        let currentSource = pathIsCurrent ? source : nil
        sampleRate = Self.validRate(currentSource?.sampleRate)
            ?? Self.validRate(currentTrack?.sampleRate)
            ?? Self.validRate(source?.sampleRate)
        bitDepth = Self.validDepth(currentSource?.bitDepth)
            ?? Self.validDepth(currentTrack?.bitDepth)
            ?? Self.validDepth(source?.bitDepth)
        isLossless = currentTrack?.isLossless == true
        // A file whose measured rate disagrees with its stored rate is not
        // called lossless playback: the pill names the source instead.
        let catalogRate = Self.validRate(currentTrack?.sampleRate)
        pathIsLosslessAtSourceRate = Self.pathIsLossless(signalPath, trackID: currentTrack?.id, atSourceRate: sampleRate)
            && (catalogRate == nil || catalogRate == sampleRate)
    }

    init(
        format: String?,
        sampleRate: Double?,
        bitDepth: Int?,
        isLossless: Bool = false,
        pathIsLosslessAtSourceRate: Bool = false
    ) {
        self.format = Self.specificFormat(format)
        self.sampleRate = Self.validRate(sampleRate)
        self.bitDepth = bitDepth.flatMap { $0 > 0 ? $0 : nil }
        self.isLossless = isLossless
        self.pathIsLosslessAtSourceRate = pathIsLosslessAtSourceRate
    }

    /// Eligible is the only grade with no detected conversion, DSP stage or
    /// unverifiable route. The snapshot must belong to the current track (the
    /// controller publishes a new track before its path is re-measured), and
    /// its measured output rate must be the rate this readout shows.
    static func pathIsLossless(_ signalPath: SignalPathSnapshot?, trackID: UUID?, atSourceRate sourceRate: Double?) -> Bool {
        guard let signalPath,
              let trackID,
              signalPath.trackID == trackID,
              signalPath.eligibility == .eligible,
              signalPath.outputFormat.sampleRateEvidence == .measured,
              let outputRate = signalPath.outputFormat.sampleRate,
              let sourceRate
        else { return false }
        return outputRate == sourceRate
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
    /// above 48 kHz or deeper than 16 bits. The tier describes the playback
    /// only on a path that grades lossless at the source rate; on any other
    /// path it is a label for the source file.
    var losslessTier: LosslessTier? {
        guard isLossless else { return nil }
        let isHiRes = (sampleRate ?? 0) > 48_000 || (bitDepth ?? 0) > 16
        return switch (isHiRes, pathIsLosslessAtSourceRate) {
        case (true, true): .hiResLossless
        case (false, true): .lossless
        case (true, false): .hiResLosslessSource
        case (false, false): .losslessSource
        }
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

    private static func validDepth(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }
}

/// Quality tier shown as a badge next to the technical readout. The source
/// cases label the file when the path does not grade lossless.
enum LosslessTier: Equatable {
    case lossless
    case hiResLossless
    case losslessSource
    case hiResLosslessSource

    var title: String {
        switch self {
        case .lossless: String(localized: "Lossless")
        case .hiResLossless: String(localized: "Hi-Res Lossless")
        case .losslessSource: String(localized: "Lossless Source")
        case .hiResLosslessSource: String(localized: "Hi-Res Lossless Source")
        }
    }

    /// The playback, not only the file, grades lossless.
    var describesPlayback: Bool {
        switch self {
        case .lossless, .hiResLossless: true
        case .losslessSource, .hiResLosslessSource: false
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

    /// Opacity of the quieter text. The badge only sits on the always-dark
    /// Now Playing surface, where the system secondary style read too faint
    /// over artwork colors.
    private static let quietTextOpacity = 0.72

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
                title: String(localized: "Eligible"),
                systemImage: "checkmark.seal.fill",
                accessibilityValue: String(
                    localized: "Eligible based on measured engine evidence. Physical output is not measured."
                )
            )
        case .ineligible:
            Presentation(
                title: String(localized: "Needs Changes"),
                systemImage: "exclamationmark.triangle.fill",
                accessibilityValue: String(localized: "Not eligible. Open the signal path for details.")
            )
        case .unavailable:
            Presentation(
                title: String(localized: "Unverified"),
                systemImage: "questionmark.circle.fill",
                accessibilityValue: String(localized: "Signal path has not been verified for the loaded track.")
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
                .foregroundStyle(Color.white.opacity(Self.quietTextOpacity))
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
                // A source label is quieter; its text, not color, says so.
                Text(losslessTier.title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(losslessTier.describesPlayback ? 1 : Self.quietTextOpacity))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.18), in: .capsule)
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
            .font(.footnote.monospacedDigit())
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
            losslessTier: .losslessSource,
            action: {}
        )
        SignalPathBadge(eligibility: .unavailable, technicalReadout: "MP3 · 44.1 kHz", action: {})
    }
    .padding()
    .background(Color.black)
    .preferredColorScheme(.dark)
}
