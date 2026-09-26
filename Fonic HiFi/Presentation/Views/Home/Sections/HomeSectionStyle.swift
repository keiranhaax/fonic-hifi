import SwiftUI

/// Home's shared section title. One style keeps every shelf at the same level,
/// and the header trait lets VoiceOver move between sections with the rotor.
struct HomeSectionHeader: View {
    let title: LocalizedStringKey

    var body: some View {
        Text(title)
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.Spacing.large)
    }
}

extension View {
    /// The shared surface for Home cards. Cards scroll with the content, so
    /// they use a system fill rather than glass or a material; glass stays on
    /// the bars and controls that float above them.
    func homeCardSurface() -> some View {
        background(
            .fill.tertiary,
            in: .rect(cornerRadius: DesignTokens.CornerRadius.medium, style: .continuous)
        )
    }
}
