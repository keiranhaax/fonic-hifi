import SwiftUI

enum SignalPathTimelineNodeKind: String, CaseIterable, Hashable, Sendable {
    case source
    case decoded
    case dsp
    case engineOutput
    case routeDevice
    case detectedIssues
}

struct SignalPathTimelineEvidence: Identifiable, Equatable {
    let id: String
    let value: String
    let level: SignalPathEvidenceLevel
}

struct SignalPathTimelineNode: Identifiable {
    let kind: SignalPathTimelineNodeKind
    let title: String
    let summary: String
    let systemImage: String
    let evidence: [SignalPathTimelineEvidence]
    let issues: [ValidationIssue]
    let isProblem: Bool
    /// What the node's evidence cannot see, shown under the expanded details.
    var footnote: String?

    var id: SignalPathTimelineNodeKind { kind }

    /// The marker a problem node shows inside its card and speaks in its
    /// value, so the problem never depends on the icon or its color.
    var problemLabel: String? {
        guard isProblem else { return nil }
        guard !issues.isEmpty else { return String(localized: "Needs attention") }
        return Self.issueCountLabel(issues.count)
    }

    static func issueCountLabel(_ count: Int) -> String {
        String(AttributedString(localized: "^[\(count) issue](inflect: true)").characters)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.kind == rhs.kind &&
            lhs.title == rhs.title &&
            lhs.summary == rhs.summary &&
            lhs.systemImage == rhs.systemImage &&
            lhs.evidence == rhs.evidence &&
            lhs.issues.map(\.description) == rhs.issues.map(\.description) &&
            lhs.isProblem == rhs.isProblem &&
            lhs.footnote == rhs.footnote
    }
}

extension SignalPathTimelineNode: Equatable {}

struct SignalPathTimelineModel: Equatable {
    let nodes: [SignalPathTimelineNode]

    init(snapshot: SignalPathSnapshot) {
        let ownership = Dictionary(grouping: snapshot.validationIssues) {
            Self.owner(for: $0.type)
        }

        let source = snapshot.source
        let decoded = snapshot.loadedFormat
        let processing = snapshot.processing
        let output = snapshot.outputFormat
        let device = snapshot.device

        var projected: [SignalPathTimelineNode] = [
            SignalPathTimelineNode(
                kind: .source,
                title: String(localized: "Source"),
                summary: Self.formatSummary(source),
                systemImage: "waveform",
                evidence: Self.evidence(for: source),
                issues: ownership[.source] ?? [],
                isProblem: !(ownership[.source] ?? []).isEmpty
            ),
            SignalPathTimelineNode(
                kind: .decoded,
                title: String(localized: "Decoded by \(snapshot.engineDisplayName)"),
                summary: decoded.map(Self.formatSummary) ?? String(localized: "Awaiting measured engine evidence"),
                systemImage: "waveform.path.ecg",
                evidence: decoded.map(Self.evidence(for:)) ?? [
                    SignalPathTimelineEvidence(
                        id: "decoded-unavailable",
                        value: String(localized: "Decoded format"),
                        level: .unavailable
                    ),
                ],
                issues: ownership[.decoded] ?? [],
                isProblem: !(ownership[.decoded] ?? []).isEmpty
            ),
            SignalPathTimelineNode(
                kind: .dsp,
                title: String(localized: "DSP"),
                summary: Self.processingSummary(processing),
                systemImage: "slider.vertical.3",
                evidence: Self.processingEvidence(processing),
                issues: ownership[.dsp] ?? [],
                isProblem: processing.stages.contains(where: \.affectsBitPerfect) ||
                    !(ownership[.dsp] ?? []).isEmpty
            ),
            SignalPathTimelineNode(
                kind: .engineOutput,
                title: String(localized: "Engine Output"),
                summary: Self.formatSummary(output),
                systemImage: "waveform.path",
                evidence: Self.evidence(for: output)
                    + Self.outputGradeEvidence(snapshot.outputQuality)
                    + Self.negotiationEvidence(snapshot.outputNegotiation)
                    + [Self.outputOversEvidence(snapshot.outputOvers)],
                issues: ownership[.engineOutput] ?? [],
                isProblem: !(ownership[.engineOutput] ?? []).isEmpty ||
                    (snapshot.outputOvers?.sampleCount ?? 0) > 0,
                footnote: Self.outputOversFootnote
            ),
            SignalPathTimelineNode(
                kind: .routeDevice,
                title: String(localized: "Route / Device"),
                summary: Self.deviceSummary(device, routes: snapshot.outputRoutes),
                systemImage: Self.deviceSystemImage(device),
                evidence: Self.deviceEvidence(device, routes: snapshot.outputRoutes)
                    + Self.routeVerificationEvidence(snapshot.outputRoutes),
                issues: ownership[.routeDevice] ?? [],
                isProblem: !(ownership[.routeDevice] ?? []).isEmpty
            ),
        ]

        let assignedIssueCount = projected.reduce(0) { $0 + $1.issues.count }
        if assignedIssueCount < snapshot.validationIssues.count {
            projected.append(
                SignalPathTimelineNode(
                    kind: .detectedIssues,
                    title: String(localized: "Detected Issues"),
                    summary: String(localized: "Additional validation issues"),
                    systemImage: "exclamationmark.triangle.fill",
                    evidence: [],
                    issues: snapshot.validationIssues.filter {
                        Self.owner(for: $0.type) == nil
                    },
                    isProblem: true
                )
            )
        }

        nodes = projected
    }

    static func owner(for issue: ValidationIssueType) -> SignalPathTimelineNodeKind? {
        switch issue {
        case .codecIssue:
            .source
        case .configurationError:
            .decoded
        case .processingDetected, .volumeScaling:
            .dsp
        case .formatMismatch, .bufferMismatch, .noiseFloor:
            .engineOutput
        case .deviceLimitation, .systemLimitation, .clockDrift:
            .routeDevice
        @unknown default:
            nil
        }
    }

    static func formatSummary(_ format: SignalPathFormatSnapshot) -> String {
        var values: [String] = []
        if let codec = format.codec, !codec.isEmpty {
            values.append(codec)
        }
        var technical: [String] = []
        if let sampleRate = format.sampleRate, sampleRate.isFinite, sampleRate > 0 {
            technical.append(LocalizedFormatters.sampleRateKilohertz(sampleRate))
        }
        if let bitDepth = format.bitDepth, bitDepth > 0 {
            technical.append(String(localized: "\(bitDepth)-bit"))
        }
        if let channels = format.channels, channels > 0 {
            technical.append(channelDescription(channels))
        }
        if !technical.isEmpty {
            values.append(technical.joined(separator: " / "))
        }
        return values.isEmpty ? String(localized: "Not available") : values.joined(separator: " · ")
    }

    private static func evidence(for format: SignalPathFormatSnapshot) -> [SignalPathTimelineEvidence] {
        [
            SignalPathTimelineEvidence(
                id: "sample-rate",
                value: Self.sampleRateValue(format.sampleRate),
                level: Self.isValidSampleRate(format.sampleRate) ? format.sampleRateEvidence : .unavailable
            ),
            SignalPathTimelineEvidence(
                id: "bit-depth",
                value: Self.bitDepthValue(format.bitDepth),
                level: Self.isValidBitDepth(format.bitDepth) ? format.bitDepthEvidence : .unavailable
            ),
            SignalPathTimelineEvidence(
                id: "channels",
                value: Self.channelValue(format.channels),
                level: Self.isValidChannels(format.channels) ? format.channelEvidence : .unavailable
            ),
        ]
    }

    /// The session negotiation is shown as one evidence row in the diagnostics
    /// detail: what the session settled on, how many settle windows it took,
    /// and how long that was. It is reported session state, not a measurement.
    private static func negotiationEvidence(_ negotiation: OutputNegotiationResult?) -> [SignalPathTimelineEvidence] {
        guard let negotiation else { return [] }
        return [
            SignalPathTimelineEvidence(
                id: "negotiation",
                value: negotiationSummary(negotiation),
                level: negotiation.isVerified ? .reported : .unavailable
            ),
        ]
    }

    static func negotiationSummary(_ negotiation: OutputNegotiationResult) -> String {
        let outcome: String
        switch negotiation.outcome {
        case .matched:
            outcome = String(localized: "Session rate matched")
        case let .resampled(sessionRate):
            outcome = String(localized: "Session resampled to \(LocalizedFormatters.sampleRateKilohertz(sessionRate))")
        case let .channelsReduced(sessionChannels):
            outcome = String(localized: "Session reduced to \(channelDescription(sessionChannels))")
        case let .unverified(reason):
            return SignalPathText.negotiationUnverified(reason: reason)
        }
        let attempts = String(localized: "Settle attempts: \(negotiation.attempts)")
        let settled = String(localized: "Settled in \(negotiation.settledAfter.formatted(.number.precision(.fractionLength(2)))) s")
        return "\(outcome) · \(attempts) · \(settled)"
    }

    private static func sampleRateValue(_ sampleRate: Double?) -> String {
        guard isValidSampleRate(sampleRate), let sampleRate else { return String(localized: "Sample Rate") }
        return LocalizedFormatters.sampleRateKilohertz(sampleRate)
    }

    private static func bitDepthValue(_ bitDepth: Int?) -> String {
        guard isValidBitDepth(bitDepth), let bitDepth else { return String(localized: "Bit Depth") }
        return String(localized: "\(bitDepth)-bit")
    }

    private static func channelValue(_ channels: Int?) -> String {
        guard isValidChannels(channels), let channels else { return String(localized: "Channels") }
        return channelDescription(channels)
    }

    private static func isValidSampleRate(_ sampleRate: Double?) -> Bool {
        guard let sampleRate else { return false }
        return sampleRate.isFinite && sampleRate > 0
    }

    private static func isValidBitDepth(_ bitDepth: Int?) -> Bool {
        guard let bitDepth else { return false }
        return bitDepth > 0
    }

    private static func isValidChannels(_ channels: Int?) -> Bool {
        guard let channels else { return false }
        return channels > 0
    }

    /// The DSP rows: Fonic's own state, then volume and the route codec each
    /// in a row of their own, then every other stage. The volume stage is
    /// carried by the volume row, so it is not listed again.
    static func processingEvidence(_ processing: SignalPathProcessingSnapshot) -> [SignalPathTimelineEvidence] {
        let stages = processing.stages.filter { $0.type != .volumeControl }
        let routeStages = stages.filter { $0.type == .bluetoothCodec }
        let otherStages = stages.filter { $0.type != .bluetoothCodec }
        return [
            SignalPathTimelineEvidence(
                id: "processing",
                value: processingDescription(processing),
                level: processing.engineProcessingActive == nil ? .unavailable : .measured
            ),
            SignalPathTimelineEvidence(id: "volume", value: volumeDescription(processing), level: .reported),
        ] + routeStages.enumerated().map { index, stage in
            SignalPathTimelineEvidence(
                id: "route-\(index)",
                value: "\(SignalPathText.stage(stage)) · \(qualityLabel(stage.quality))",
                level: .reported
            )
        } + otherStages.enumerated().map { index, stage in
            SignalPathTimelineEvidence(
                id: "stage-\(index)",
                value: "\(SignalPathText.stage(stage)) · \(qualityLabel(stage.quality))",
                level: stage.affectsBitPerfect ? .measured : .reported
            )
        }
    }

    /// Software volume below unity scales every sample, which grades high.
    static func volumeDescription(_ processing: SignalPathProcessingSnapshot) -> String {
        let system = String(localized: "System volume \(Int((processing.systemVolume * 100).rounded()))%")
        let app = String(localized: "App volume \(Int((processing.applicationVolume * 100).rounded()))%")
        let atUnity = processing.systemVolume == 1 && processing.applicationVolume == 1
        return "\(system) · \(app) · \(qualityLabel(atUnity ? .lossless : .high))"
    }

    private static func processingSummary(_ processing: SignalPathProcessingSnapshot) -> String {
        let state = processingDescription(processing)
        let grade = qualityLabel(processing.worstQuality)
        let system = String(localized: "System volume \(Int((processing.systemVolume * 100).rounded()))%")
        let app = String(localized: "App volume \(Int((processing.applicationVolume * 100).rounded()))%")
        return "\(state) · \(grade) · \(system) · \(app)"
    }

    /// Grade words are spoken and shown as text, never conveyed by color.
    static func qualityLabel(_ quality: StageQuality) -> String {
        switch quality {
        case .lossless:
            String(localized: "Lossless")
        case .high:
            String(localized: "High")
        case .lossy:
            String(localized: "Lossy")
        }
    }

    /// The shared system output is a graded stage of its own: the grade is a
    /// fact about iOS, not a measurement of this route.
    private static func outputGradeEvidence(_ quality: StageQuality) -> [SignalPathTimelineEvidence] {
        [
            SignalPathTimelineEvidence(
                id: "output-grade",
                value: String(localized: "Shared system output · \(qualityLabel(quality))"),
                level: .estimated
            ),
        ]
    }

    /// Overs are shown on the engine output because that is where they are
    /// measured. The row reports overs that happened, never ones that were
    /// avoided, and a count that stopped part-way cannot vouch for the track.
    static func outputOversEvidence(_ overs: OutputOverSummary?) -> SignalPathTimelineEvidence {
        let isMeasured = overs.map { $0.isCounting || $0.sampleCount > 0 } ?? false
        return SignalPathTimelineEvidence(
            id: "output-overs",
            value: outputOversSummary(overs),
            level: isMeasured ? .measured : .unavailable
        )
    }

    static func outputOversSummary(_ overs: OutputOverSummary?) -> String {
        guard let overs else { return String(localized: "Overs not measured") }
        let count = overs.sampleCount
        if count > 0 {
            guard let peak = overs.peakDBFS, peak > 0 else {
                return String(localized: "Overs detected: \(count) samples above full scale")
            }
            let level = peak.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always()))
            return String(localized: "Overs detected: \(count) samples above full scale, highest \(level) dBFS")
        }
        return overs.isCounting
            ? String(localized: "No overs detected this track")
            : String(localized: "Overs not measured")
    }

    static var outputOversFootnote: String {
        String(
            localized: "Counts samples above full scale leaving Fonic. Peaks between samples and processing after Fonic (system mixer, Bluetooth, DAC) are not measured."
        )
    }

    /// The card is one element whose label and value replace its children's,
    /// so the value carries what a sighted user sees: the problem marker, the
    /// summary and, when expanded, each evidence row with its level, the
    /// issues and the footnote. The expanded state closes the value.
    static func accessibilityValue(for node: SignalPathTimelineNode, isExpanded: Bool) -> String {
        var parts = [node.problemLabel, node.summary].compactMap(\.self)
        if isExpanded {
            parts += node.evidence.map { "\($0.value), \(evidenceDescription($0.level, in: node.kind))" }
            parts += node.issues.flatMap { [SignalPathText.issue($0)] + SignalPathText.resolutions(for: $0) }
            parts += [node.footnote].compactMap(\.self)
        }
        parts.append(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
        // Sentences that end in a period would otherwise join as "..".
        return parts.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }.joined(separator: ". ")
    }

    /// Reported evidence is file metadata on the source node; on every other
    /// node it is state another layer reported (the session, a stage).
    static func evidenceDescription(_ level: SignalPathEvidenceLevel, in kind: SignalPathTimelineNodeKind) -> String {
        switch level {
        case .measured:
            String(localized: "Measured")
        case .reported:
            kind == .source ? String(localized: "File metadata") : String(localized: "Reported")
        case .estimated:
            String(localized: "Estimated")
        case .unavailable:
            String(localized: "Not available")
        }
    }

    /// Fonic's own processing, from application and engine state only:
    /// volume, the route and session modes have rows of their own and never
    /// turn a measured bypass into "Unverified".
    static func processingDescription(_ processing: SignalPathProcessingSnapshot) -> String {
        if processing.applicationDSPActive || processing.engineProcessingActive == true {
            String(localized: "Active")
        } else if processing.engineProcessingActive == false {
            String(localized: "Bypassed")
        } else {
            String(localized: "Unverified")
        }
    }

    /// The full device name (the card wraps it), the connection from the
    /// graded route, and the estimated capability in the readout's style.
    private static func deviceSummary(_ device: AudioDevice?, routes: [OutputRouteClass]) -> String {
        guard let device else { return String(localized: "Not available") }
        let capability = device.isAvailable
            ? SignalPathText.deviceCapability(device)
            : String(localized: "Not available")
        return "\(device.name) · \(connectionName(device, routes: routes)) · \(capability)"
    }

    private static func connectionName(_ device: AudioDevice, routes: [OutputRouteClass]) -> String {
        routes.first.map(SignalPathText.route) ?? SignalPathText.connection(device.connectionType)
    }

    private static func deviceEvidence(_ device: AudioDevice?, routes: [OutputRouteClass]) -> [SignalPathTimelineEvidence] {
        guard let device else {
            return [
                SignalPathTimelineEvidence(
                    id: "device-unavailable",
                    value: String(localized: "Output device"),
                    level: .unavailable
                ),
            ]
        }
        return [
            SignalPathTimelineEvidence(
                id: "connection",
                value: connectionName(device, routes: routes),
                level: .reported
            ),
            SignalPathTimelineEvidence(
                id: "sample-rates",
                value: Self.deviceSampleRatesValue(device.supportedSampleRates),
                level: device.supportedSampleRates.contains(where: Self.isValidSampleRate)
                    ? .estimated
                    : .unavailable
            ),
            SignalPathTimelineEvidence(
                id: "bit-depths",
                value: device.supportedBitDepths.isEmpty
                    ? String(localized: "Bit Depth")
                    : SignalPathText.bitDepths(device.supportedBitDepths),
                level: device.supportedBitDepths.isEmpty ? .unavailable : .estimated
            ),
            SignalPathTimelineEvidence(
                id: "channel-limit",
                value: device.maxChannels > 0
                    ? String(
                        localized: "Up to \(Int(device.maxChannels)) (\(channelDescription(Int(device.maxChannels))))"
                    )
                    : String(localized: "Channels"),
                level: device.maxChannels > 0 ? .estimated : .unavailable
            ),
        ]
    }

    /// How far Fonic can see into the route, from the one port
    /// classification that also grades eligibility. The port type is
    /// reported by the session; nothing past it is measured.
    static func routeVerificationEvidence(_ routes: [OutputRouteClass]) -> [SignalPathTimelineEvidence] {
        guard !routes.isEmpty else { return [] }
        let value = switch routes.verification {
        case .softwareVerifiable:
            String(localized: "Eligibility can be assessed on this route")
        case .unverifiable:
            String(localized: "This route can't be verified")
        case .lossyCodec:
            String(localized: "Lossy codec in this route")
        }
        return [SignalPathTimelineEvidence(id: "route-verification", value: value, level: .reported)]
    }

    /// The banner's explanation. "No conversion in Fonic's path" is said only
    /// when the route alone caps the verdict; an unverified path that lacks
    /// engine evidence says so, and names an unverifiable route as well.
    static func assessmentDetail(for snapshot: SignalPathSnapshot) -> String {
        switch snapshot.eligibility {
        case .eligible:
            return String(
                localized: "The measured engine output matches the source, tracked DSP is bypassed, and software volumes are at unity."
            )
        case .ineligible:
            return String(localized: "At least one measured or reported condition prevents eligibility.")
        case .unavailable where snapshot.routeCapsEligibility:
            return String(localized: "Fonic detects no conversion or processing in its own path.")
                + " " + unverifiableRouteDetail(snapshot.outputRoutes)
        case .unavailable:
            let evidence = String(localized: "Post-load engine output evidence is required before Fonic can assess eligibility.")
            guard snapshot.outputRoutes.verification == .unverifiable else { return evidence }
            return evidence + " " + unverifiableRouteDetail(snapshot.outputRoutes)
        }
    }

    /// Why an unverifiable route keeps the verdict unverified, for the route
    /// that decides it.
    static func unverifiableRouteDetail(_ routes: [OutputRouteClass]) -> String {
        switch routes.first(where: { $0.verification == .unverifiable }) {
        case .builtIn:
            String(localized: "iOS processes the built-in speaker's output, and Fonic can't observe that processing.")
        case .airPlay:
            String(localized: "The AirPlay receiver decides the format and processing, and Fonic can't observe them.")
        case .carAudio:
            String(localized: "The car's audio system decides the format and processing, and Fonic can't observe them.")
        case .hdmi:
            String(localized: "The connected display or receiver decides the format and processing, and Fonic can't observe them.")
        default:
            String(localized: "Fonic can't identify this output, so it can't assess eligibility.")
        }
    }

    private static func deviceSampleRatesValue(_ sampleRates: [Double]) -> String {
        let values = sampleRates
            .filter(isValidSampleRate)
            .map { LocalizedFormatters.sampleRateKilohertz($0) }
        return values.isEmpty ? String(localized: "Sample Rate") : values.joined(separator: ", ")
    }

    private static func deviceSystemImage(_ device: AudioDevice?) -> String {
        switch device?.connectionType {
        case .bluetooth:
            "dot.radiowaves.left.and.right"
        case .usb, .thunderbolt, .lightning:
            "cable.connector"
        case .airPlay:
            "airplay.audio"
        case .headphoneJack:
            "headphones"
        default:
            "hifispeaker.2"
        }
    }

    private static func channelDescription(_ channels: Int) -> String {
        SignalPathText.channels(channels)
    }
}

@MainActor
struct SignalPathTimelineView: View {
    let snapshot: SignalPathSnapshot
    /// Projected once per snapshot: body passes, including every expansion
    /// toggle, reuse it instead of rebuilding it for each node.
    private let model: SignalPathTimelineModel

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedNodes: Set<SignalPathTimelineNodeKind> = []

    init(snapshot: SignalPathSnapshot) {
        self.snapshot = snapshot
        model = SignalPathTimelineModel(snapshot: snapshot)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.large) {
            assessmentBanner

            if dynamicTypeSize.isAccessibilitySize {
                stackedNodes
            } else {
                timelineNodes
            }

            Text(
                "Capabilities are reported or estimated for the active route; physical output is not measured."
            )
                .font(.footnote)
                .foregroundStyle(.secondary)

            Text(
                "Fonic checks software eligibility. iOS, the active route, and connected hardware can still alter output. Physical output is not measured."
            )
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, DesignTokens.Spacing.large)
        .padding(.vertical, DesignTokens.Spacing.large)
        // Only a tap on a card changes the set, so this ticks once per tap.
        .hapticFeedback(.selection, trigger: expandedNodes)
    }

    private var assessmentBanner: some View {
        let presentation = SignalPathBadge.presentation(for: snapshot.eligibility)
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
            Label(assessmentTitle, systemImage: presentation.systemImage)
                .font(.headline)
                .foregroundStyle(assessmentTint)
            Text(assessmentDetail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignTokens.Spacing.large)
        .background(assessmentTint.opacity(0.12), in: RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium, style: .continuous))
        .overlay {
            if differentiateWithoutColor {
                RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium, style: .continuous)
                    .strokeBorder(assessmentTint, lineWidth: 1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var timelineNodes: some View {
        let nodes = model.nodes
        return VStack(spacing: 0) {
            ForEach(Array(nodes.enumerated()), id: \.element.id) { index, node in
                timelineNode(node, isLast: index == nodes.count - 1)
            }
        }
    }

    private var stackedNodes: some View {
        VStack(spacing: DesignTokens.Spacing.medium) {
            ForEach(model.nodes) { node in
                nodeCard(node)
            }
        }
    }

    private func timelineNode(_ node: SignalPathTimelineNode, isLast: Bool) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.medium) {
            VStack(spacing: 0) {
                nodeIcon(node)
                if !isLast {
                    Rectangle()
                        .fill(node.isProblem ? Color.orange.opacity(0.7) : Color.secondary.opacity(0.35))
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                }
            }
            // The same gap the stacked layout has between cards. The icon
            // column stretches with the row, so the connector crosses it.
            nodeCard(node)
                .padding(.bottom, isLast ? 0 : DesignTokens.Spacing.medium)
        }
    }

    private func nodeCard(_ node: SignalPathTimelineNode) -> some View {
        Button {
            withAnimation(
                reduceMotion
                    ? nil
                    : .easeInOut(duration: DesignTokens.Animation.quickFadeDuration)
            ) {
                if expandedNodes.contains(node.kind) {
                    expandedNodes.remove(node.kind)
                } else {
                    expandedNodes.insert(node.kind)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
                HStack(alignment: .firstTextBaseline) {
                    Text(node.title)
                        .font(.headline)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: DesignTokens.Spacing.small)
                    // One glyph that turns, so it animates with the card
                    // under the tap's transaction (none with Reduce Motion).
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(expandedNodes.contains(node.kind) ? 180 : 0))
                        .accessibilityHidden(true)
                }

                Text(node.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)

                if let problemLabel = node.problemLabel {
                    // Glyph and text inside the card, in both layouts.
                    Label(problemLabel, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }

                if expandedNodes.contains(node.kind) {
                    evidenceDetails(for: node)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DesignTokens.Spacing.medium)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium, style: .continuous))
            .overlay {
                if differentiateWithoutColor && node.isProblem {
                    RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium, style: .continuous)
                        .strokeBorder(.orange, lineWidth: 1.5)
                }
            }
        }
        .buttonStyle(PlaybackPressStyle(pressedScale: 0.98))
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(node.title)
        .accessibilityValue(
            SignalPathTimelineModel.accessibilityValue(for: node, isExpanded: expandedNodes.contains(node.kind))
        )
        .accessibilityHint(
            expandedNodes.contains(node.kind)
                ? String(localized: "Double tap to hide evidence details")
                : String(localized: "Double tap to show evidence details")
        )
    }

    private func nodeIcon(_ node: SignalPathTimelineNode) -> some View {
        ZStack {
            Circle()
                .fill(node.isProblem ? Color.orange.opacity(0.18) : Color.secondary.opacity(0.15))
                .frame(width: 40, height: 40)
            Image(systemName: node.systemImage)
                .foregroundStyle(node.isProblem ? .orange : .secondary)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func evidenceDetails(for node: SignalPathTimelineNode) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
            ForEach(node.evidence) { item in
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.small) {
                    Circle()
                        .fill(evidenceColor(item.level))
                        .frame(width: 7, height: 7)
                        .overlay {
                            if item.level == .estimated {
                                Circle().strokeBorder(.secondary, style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                            }
                        }
                    Text(item.value)
                        .font(.caption)
                    Text(SignalPathTimelineModel.evidenceDescription(item.level, in: node.kind))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(Array(node.issues.enumerated()), id: \.offset) { _, issue in
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
                    Label(SignalPathText.issue(issue), systemImage: "exclamationmark.triangle.fill")
                        .fixedSize(horizontal: false, vertical: true)
                        .font(.caption)
                        .foregroundStyle(.orange)
                    // What would clear the issue, from the validator's causes.
                    ForEach(SignalPathText.resolutions(for: issue), id: \.self) { resolution in
                        Label(resolution, systemImage: "arrow.turn.down.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let footnote = node.footnote {
                Text(footnote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, DesignTokens.Spacing.xSmall)
    }

    private var assessmentTitle: String {
        switch snapshot.eligibility {
        case .eligible:
            String(localized: "No detected conversion")
        case .ineligible:
            snapshot.mismatchReason.map(SignalPathText.mismatchReason) ?? String(localized: "Conversion or processing detected")
        case .unavailable:
            String(localized: "Signal path unverified")
        }
    }

    private var assessmentDetail: String {
        SignalPathTimelineModel.assessmentDetail(for: snapshot)
    }

    private var assessmentTint: Color {
        switch snapshot.eligibility {
        case .eligible:
            .green
        case .ineligible:
            .orange
        case .unavailable:
            .secondary
        }
    }

    private func evidenceColor(_ level: SignalPathEvidenceLevel) -> Color {
        switch level {
        case .measured:
            .green
        case .reported:
            .secondary
        case .estimated:
            .secondary
        case .unavailable:
            .gray
        }
    }
}
