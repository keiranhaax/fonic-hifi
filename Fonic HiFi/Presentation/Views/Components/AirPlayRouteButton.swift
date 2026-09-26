//
//  AirPlayRouteButton.swift
//  Fonic HiFi
//
//  Created by Codex on 10/5/25.
//

import AVKit
import SwiftUI

@MainActor
struct AirPlayRouteButton: UIViewRepresentable {
    /// Tint while audio plays through an AirPlay route. The idle glyph stays
    /// white, so the active tint must differ from it.
    var activeTint: Color = .accentColor

    /// Accents too close to white would hide the active state against the
    /// white idle glyph; those fall back to the app accent.
    static func distinctActiveTint(for accent: Color) -> Color {
        guard let components = ThemePalette.RGB(accent) else { return .accentColor }
        let contrastWithIdleGlyph = ThemePalette.contrastRatio(
            ThemePalette.relativeLuminance(components),
            1
        )
        return contrastWithIdleGlyph >= minimumContrastWithIdleGlyph ? accent : .accentColor
    }

    /// Smallest contrast against the white idle glyph that still reads as a
    /// different state.
    static let minimumContrastWithIdleGlyph = 1.5

    func makeUIView(context _: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.prioritizesVideoDevices = false
        picker.backgroundColor = .clear
        picker.accessibilityLabel = NSLocalizedString("Select AirPlay device", comment: "AirPlay route picker")
        applyTints(to: picker)
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context _: Context) {
        applyTints(to: uiView)
    }

    private func applyTints(to picker: AVRoutePickerView) {
        picker.tintColor = UIColor.white
        picker.activeTintColor = UIColor(Self.distinctActiveTint(for: activeTint))
    }
}
