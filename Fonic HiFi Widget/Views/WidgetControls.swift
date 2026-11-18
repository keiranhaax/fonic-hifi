//
//  WidgetControls.swift
//  Fonic HiFi Widget
//
//  Shared control metrics and glyphs so widget buttons get a hit area larger
//  than the glyph and toggle state does not rely on color alone.
//

import SwiftUI

enum WidgetControlMetrics {
    /// Minimum control height, following the 44-point hit-target guideline.
    static let minimumHitSize: CGFloat = 44
}

/// A control glyph that fills an equal share of its row and is at least
/// `WidgetControlMetrics.minimumHitSize` tall, so the whole cell is the target.
struct WidgetControlGlyph: View {
    let systemName: String
    let size: CGFloat
    let color: Color

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, minHeight: WidgetControlMetrics.minimumHitSize)
            .contentShape(.rect)
    }
}

/// A shuffle or repeat glyph whose active state also draws a filled backing
/// shape, so it reads in vibrant and tinted rendering where the tint and the
/// secondary color are nearly the same.
struct WidgetToggleGlyph: View {
    let systemName: String
    let size: CGFloat
    let isOn: Bool
    let onColor: Color
    let offColor: Color
    /// A button fills an equal share of its row; a status indicator that is not
    /// a button keeps its glyph width and leaves the rest to the buttons.
    var fillsCell = true

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size, weight: isOn ? .bold : .regular))
            .foregroundStyle(isOn ? onColor : offColor)
            .padding(size * 0.35)
            .background {
                if isOn {
                    RoundedRectangle(cornerRadius: size * 0.4, style: .continuous)
                        .fill(onColor.opacity(0.22))
                }
            }
            .frame(
                maxWidth: fillsCell ? .infinity : nil,
                minHeight: WidgetControlMetrics.minimumHitSize
            )
            .contentShape(.rect)
    }
}
