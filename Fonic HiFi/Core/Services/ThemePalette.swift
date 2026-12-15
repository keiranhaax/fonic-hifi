//
//  ThemePalette.swift
//  Fonic HiFi
//
//  Theme palette derived from a single dominant color.
//  Provides surface, accent, subtle, and glassTint variants.
//

import SwiftUI

/// A color palette derived from a single dominant color, adapted for light/dark mode.
struct ThemePalette: Equatable, Sendable {

    // MARK: - Properties

    /// The raw extracted dominant color
    let dominant: Color

    /// The color scheme this palette is adapted for
    let colorScheme: ColorScheme

    /// Surface color for backgrounds and cards (low opacity tint)
    var surface: Color {
        let opacity = colorScheme == .dark ? 0.20 : 0.12
        return dominant.opacity(opacity)
    }

    /// Accent color for interactive elements (saturated variant)
    var accent: Color {
        // Return the dominant color with full saturation for interactivity
        dominant
    }

    /// Subtle color for separators and secondary highlights
    var subtle: Color {
        let opacity = colorScheme == .dark ? 0.08 : 0.05
        return dominant.opacity(opacity)
    }

    /// Glass tint optimized for .glassEffect()
    var glassTint: Color {
        let opacity = colorScheme == .dark ? 0.25 : 0.15
        return dominant.opacity(opacity)
    }

    /// Whether this palette has a vibrant (saturated) dominant color
    var isVibrant: Bool {
        // Extract HSB components to check saturation
        guard let components = dominant.hsbaComponents else { return false }
        return components.saturation >= 0.15
    }

    // MARK: - Legibility

    /// The accent adjusted to keep at least 3:1 contrast against the
    /// always-dark Now Playing surface. Dark artwork colors are lightened;
    /// colors that already contrast are returned unchanged.
    var accentOnDarkSurface: Color {
        Self.legible(dominant, onBackgroundLuminance: Self.darkSurfaceLuminance)
    }

    /// The accent adjusted to keep at least 3:1 contrast against this
    /// palette's own background: dark surfaces in dark mode, white in light mode.
    var legibleAccent: Color {
        Self.legible(
            dominant,
            onBackgroundLuminance: colorScheme == .dark ? Self.darkSurfaceLuminance : 1
        )
    }

    /// The accent for small text on the always-dark Now Playing surface:
    /// at least 4.5:1, brightened before it is paled, so a dark cover's hue
    /// stays recognizable instead of turning gray.
    var accentTextOnDarkSurface: Color {
        Self.legibleText(dominant, onBackgroundLuminance: Self.darkSurfaceLuminance)
    }

    /// The accent for small text on this palette's own background, at least 4.5:1.
    var legibleAccentText: Color {
        Self.legibleText(
            dominant,
            onBackgroundLuminance: colorScheme == .dark ? Self.darkSurfaceLuminance : 1
        )
    }

    /// Black or white, whichever reads better as text or a glyph on `color`.
    static func readableForeground(on color: Color) -> Color {
        guard let components = RGB(color) else { return .white }
        let luminance = relativeLuminance(components)
        return contrastRatio(luminance, 1) >= contrastRatio(luminance, 0) ? .white : .black
    }

    /// WCAG 2.x minimum contrast for user-interface components and graphics.
    static let minimumControlContrast = 3.0

    /// WCAG 2.x minimum contrast for normal-size text.
    static let minimumTextContrast = 4.5

    /// Relative luminance of the darkest grouped surface the app draws on
    /// (secondary system background in dark mode), so an accent that passes
    /// here also passes on pure black.
    static let darkSurfaceLuminance = 0.012

    struct RGB: Equatable {
        var red: Double
        var green: Double
        var blue: Double

        init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        init?(_ color: Color) {
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
                return nil
            }
            self.red = min(1, max(0, Double(red)))
            self.green = min(1, max(0, Double(green)))
            self.blue = min(1, max(0, Double(blue)))
        }
    }

    /// WCAG relative luminance of an sRGB color: 0 for black, 1 for white.
    static func relativeLuminance(_ color: RGB) -> Double {
        func linearized(_ component: Double) -> Double {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearized(color.red)
            + 0.7152 * linearized(color.green)
            + 0.0722 * linearized(color.blue)
    }

    /// WCAG contrast ratio between two relative luminances, from 1 to 21.
    static func contrastRatio(_ first: Double, _ second: Double) -> Double {
        (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    /// Moves `color` toward white on dark backgrounds, or toward black on light
    /// ones, just far enough to reach `minimumRatio`, keeping as much of the
    /// original hue as possible.
    static func adjusted(
        _ color: RGB,
        backgroundLuminance: Double,
        minimumRatio: Double
    ) -> RGB {
        func ratio(_ candidate: RGB) -> Double {
            contrastRatio(relativeLuminance(candidate), backgroundLuminance)
        }
        guard ratio(color) < minimumRatio else { return color }

        let lightens = backgroundLuminance < 0.5
        func blended(_ amount: Double) -> RGB {
            lightens
                ? RGB(
                    red: color.red + (1 - color.red) * amount,
                    green: color.green + (1 - color.green) * amount,
                    blue: color.blue + (1 - color.blue) * amount
                )
                : RGB(
                    red: color.red * (1 - amount),
                    green: color.green * (1 - amount),
                    blue: color.blue * (1 - amount)
                )
        }

        // Full white or black always reaches any ratio up to 21:1, so the
        // search converges on the smallest adjustment that passes.
        var lower = 0.0
        var upper = 1.0
        for _ in 0 ..< 16 {
            let middle = (lower + upper) / 2
            if ratio(blended(middle)) >= minimumRatio {
                upper = middle
            } else {
                lower = middle
            }
        }
        return blended(upper)
    }

    /// Like `adjusted`, but on a dark background it first raises the
    /// brightness, keeping hue and saturation, and pales the color toward
    /// white only for what brightness alone cannot reach.
    static func adjustedForText(
        _ color: RGB,
        backgroundLuminance: Double,
        minimumRatio: Double
    ) -> RGB {
        func ratio(_ candidate: RGB) -> Double {
            contrastRatio(relativeLuminance(candidate), backgroundLuminance)
        }
        guard ratio(color) < minimumRatio else { return color }
        guard backgroundLuminance < 0.5 else {
            return adjusted(color, backgroundLuminance: backgroundLuminance, minimumRatio: minimumRatio)
        }

        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        UIColor(red: color.red, green: color.green, blue: color.blue, alpha: 1)
            .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        func brightened(_ value: Double) -> RGB {
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            UIColor(hue: hue, saturation: saturation, brightness: value, alpha: 1)
                .getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return RGB(red: Double(red), green: Double(green), blue: Double(blue))
        }

        let brightest = brightened(1)
        guard ratio(brightest) >= minimumRatio else {
            return adjusted(brightest, backgroundLuminance: backgroundLuminance, minimumRatio: minimumRatio)
        }
        var lower = Double(brightness)
        var upper = 1.0
        for _ in 0 ..< 16 {
            let middle = (lower + upper) / 2
            if ratio(brightened(middle)) >= minimumRatio {
                upper = middle
            } else {
                lower = middle
            }
        }
        return brightened(upper)
    }

    private static func legibleText(_ color: Color, onBackgroundLuminance background: Double) -> Color {
        guard let components = RGB(color) else { return color }
        let adjusted = adjustedForText(
            components,
            backgroundLuminance: background,
            minimumRatio: minimumTextContrast
        )
        guard adjusted != components else { return color }
        return Color(red: adjusted.red, green: adjusted.green, blue: adjusted.blue)
    }

    private static func legible(_ color: Color, onBackgroundLuminance background: Double) -> Color {
        guard let components = RGB(color) else { return color }
        let adjusted = adjusted(
            components,
            backgroundLuminance: background,
            minimumRatio: minimumControlContrast
        )
        guard adjusted != components else { return color }
        return Color(red: adjusted.red, green: adjusted.green, blue: adjusted.blue)
    }

    // MARK: - Initialization

    init(dominant: Color, colorScheme: ColorScheme) {
        self.dominant = dominant
        self.colorScheme = colorScheme
    }

    // MARK: - Static Palettes

    /// Neutral fallback palette for when no artwork color is available
    static let neutral = ThemePalette(
        dominant: Color(white: 0.5),
        colorScheme: .dark
    )

    /// Creates a neutral palette adapted for the given color scheme
    static func neutral(for colorScheme: ColorScheme) -> ThemePalette {
        ThemePalette(
            dominant: Color(white: colorScheme == .dark ? 0.45 : 0.55),
            colorScheme: colorScheme
        )
    }
}

// MARK: - Color HSB Extension

private extension Color {
    /// Extract HSB components from a Color
    var hsbaComponents: (hue: CGFloat, saturation: CGFloat, brightness: CGFloat, alpha: CGFloat)? {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0

        guard UIColor(self).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            return nil
        }

        return (hue, saturation, brightness, alpha)
    }
}
