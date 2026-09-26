//
//  LyricsView.swift
//  Fonic HiFi
//
//  Lyrics shown in place of the artwork. They are content on the dark Now
//  Playing surface rather than a glass panel, so transport stays available.
//

import SwiftUI

struct LyricsView: View {
    let lyrics: String?
    @Binding var isPresented: Bool
    @AccessibilityFocusState private var contentFocused: Bool

    /// Height of the soft scroll edges; the content is inset by the same
    /// amount so nothing is faded at rest.
    private static let edgeFadeHeight = DesignTokens.Spacing.large

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, Self.edgeFadeHeight)
            }
            .scrollBounceBehavior(.basedOnSize)
            .mask {
                // Soften the scroll edges so clipped lines read as more text.
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.edgeFadeHeight)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.edgeFadeHeight)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("LyricsPanel")
        .accessibilityAction(.escape) {
            isPresented = false
        }
        .onAppear {
            contentFocused = true
        }
    }

    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.small) {
            Text("Lyrics")
                .font(.headline)
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: DesignTokens.Spacing.small)

            Button {
                isPresented = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close lyrics")
        }
    }

    @ViewBuilder
    private var content: some View {
        if let lyrics, !lyrics.isEmpty {
            Text(lyrics)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .lineSpacing(DesignTokens.Spacing.xSmall)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityFocused($contentFocused)
        } else {
            VStack(spacing: DesignTokens.Spacing.medium) {
                Image(systemName: "text.quote")
                    .font(.largeTitle)
                    .accessibilityHidden(true)
                Text("No lyrics available")
                    .accessibilityFocused($contentFocused)
            }
            .foregroundStyle(.white.opacity(0.7))
            .frame(maxWidth: .infinity)
            .padding(.top, DesignTokens.Spacing.large)
        }
    }
}

#Preview {
    LyricsView(
        lyrics: "Sample lyrics here\nLine two\nLine three\n\nVerse two begins\nWith more text",
        isPresented: .constant(true)
    )
    .frame(height: 360)
    .padding(.horizontal, DesignTokens.Spacing.xLarge)
    .background(Color.black)
    .preferredColorScheme(.dark)
}
