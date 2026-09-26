//
//  SystemVolumeSlider.swift
//  Fonic HiFi
//
//  Public system volume control, synchronized with hardware volume buttons.
//

import MediaPlayer
import SwiftUI

/// Hosts Apple's public system-volume control directly.
/// Hardware buttons and touch interaction stay synchronized on a physical device.
@MainActor
struct SystemVolumeSlider: UIViewRepresentable {
    /// Fill color of the slider's track; `nil` keeps the inherited tint.
    var tint: Color?

    func makeUIView(context _: Context) -> MPVolumeView {
        let volumeView = MPVolumeView(frame: .zero)
        volumeView.showsVolumeSlider = true
        volumeView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        volumeView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        volumeView.tintColor = tint.map { UIColor($0) }
        return volumeView
    }

    func updateUIView(_ uiView: MPVolumeView, context _: Context) {
        uiView.tintColor = tint.map { UIColor($0) }
    }
}

// MARK: - Preview

#Preview {
    SystemVolumeSlider(tint: .orange)
        .padding()
        .preferredColorScheme(.dark)
}
