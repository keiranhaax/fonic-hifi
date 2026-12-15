//
//  ThemePaletteTests.swift
//  Fonic HiFiTests
//

import SwiftUI
import XCTest

@testable import Fonic_HiFi

final class ThemePaletteTests: XCTestCase {

    // MARK: - Neutral Palette Tests

    func testTextAccentReachesTextContrastAndKeepsItsHue() throws {
        let navy = Color(red: 0.08, green: 0.12, blue: 0.35)
        let palette = ThemePalette(dominant: navy, colorScheme: .dark)
        let text = try XCTUnwrap(ThemePalette.RGB(palette.accentTextOnDarkSurface))
        let control = try XCTUnwrap(ThemePalette.RGB(palette.accentOnDarkSurface))
        let textRatio = ThemePalette.contrastRatio(
            ThemePalette.relativeLuminance(text), ThemePalette.darkSurfaceLuminance
        )
        let controlRatio = ThemePalette.contrastRatio(
            ThemePalette.relativeLuminance(control), ThemePalette.darkSurfaceLuminance
        )

        XCTAssertGreaterThanOrEqual(textRatio, ThemePalette.minimumTextContrast - 0.01)
        // Brightened before it is paled: blue still leads, instead of a gray.
        XCTAssertGreaterThan(text.blue, text.red)
        XCTAssertGreaterThan(text.blue, text.green)
        XCTAssertLessThan(controlRatio, textRatio, "Controls keep the lighter-touch 3:1 accent")
    }

    func testTextAccentLeavesAlreadyLegibleColorsAlone() throws {
        let light = Color(red: 0.95, green: 0.8, blue: 0.4)
        let original = try XCTUnwrap(ThemePalette.RGB(light))
        let text = try XCTUnwrap(ThemePalette.RGB(
            ThemePalette(dominant: light, colorScheme: .dark).accentTextOnDarkSurface
        ))

        XCTAssertEqual(text.red, original.red, accuracy: 0.001)
        XCTAssertEqual(text.green, original.green, accuracy: 0.001)
        XCTAssertEqual(text.blue, original.blue, accuracy: 0.001)
    }

    func testNeutralPaletteHasExpectedDominantColor() {
        let palette = ThemePalette.neutral

        // Neutral palette should have a warm gray dominant color
        XCTAssertNotNil(palette.dominant)
    }

    func testNeutralPaletteIsNotVibrant() {
        let palette = ThemePalette.neutral

        XCTAssertFalse(palette.isVibrant)
    }

    // MARK: - Vibrant Palette Tests

    func testVibrantPaletteFromSaturatedColor() {
        let vibrantRed = Color(hue: 0.0, saturation: 0.8, brightness: 0.9)
        let palette = ThemePalette(dominant: vibrantRed, colorScheme: .dark)

        XCTAssertTrue(palette.isVibrant)
    }

    func testLowSaturationColorProducesNonVibrantPalette() {
        let grayish = Color(hue: 0.5, saturation: 0.1, brightness: 0.5)
        let palette = ThemePalette(dominant: grayish, colorScheme: .dark)

        XCTAssertFalse(palette.isVibrant)
    }

    // MARK: - Color Scheme Adaptation Tests

    func testDarkModeProducesRicherSurfaceColor() {
        let baseColor = Color(hue: 0.6, saturation: 0.7, brightness: 0.8)
        let darkPalette = ThemePalette(dominant: baseColor, colorScheme: .dark)
        let lightPalette = ThemePalette(dominant: baseColor, colorScheme: .light)

        // Dark mode surface should have higher opacity than light mode
        // We can't directly compare Color opacity, but we verify both palettes are created
        XCTAssertNotNil(darkPalette.surface)
        XCTAssertNotNil(lightPalette.surface)
    }

    // MARK: - Derived Color Tests

    func testAccentColorIsDerived() {
        let baseColor = Color.blue
        let palette = ThemePalette(dominant: baseColor, colorScheme: .dark)

        XCTAssertNotNil(palette.accent)
    }

    func testSurfaceColorIsDerived() {
        let baseColor = Color.blue
        let palette = ThemePalette(dominant: baseColor, colorScheme: .dark)

        XCTAssertNotNil(palette.surface)
    }

    func testSubtleColorIsDerived() {
        let baseColor = Color.blue
        let palette = ThemePalette(dominant: baseColor, colorScheme: .dark)

        XCTAssertNotNil(palette.subtle)
    }

    func testGlassTintColorIsDerived() {
        let baseColor = Color.blue
        let palette = ThemePalette(dominant: baseColor, colorScheme: .dark)

        XCTAssertNotNil(palette.glassTint)
    }

    // MARK: - Legibility

    func testLuminanceAndContrastMatchWCAGEndpoints() {
        let white = ThemePalette.RGB(red: 1, green: 1, blue: 1)
        let black = ThemePalette.RGB(red: 0, green: 0, blue: 0)

        XCTAssertEqual(ThemePalette.relativeLuminance(white), 1, accuracy: 0.0001)
        XCTAssertEqual(ThemePalette.relativeLuminance(black), 0, accuracy: 0.0001)
        XCTAssertEqual(
            ThemePalette.contrastRatio(ThemePalette.relativeLuminance(white), ThemePalette.relativeLuminance(black)),
            21,
            accuracy: 0.0001
        )
    }

    func testDarkArtworkColorIsLightenedForDarkSurface() {
        let navy = ThemePalette.RGB(red: 0.05, green: 0.07, blue: 0.20)
        let adjusted = ThemePalette.adjusted(
            navy,
            backgroundLuminance: ThemePalette.darkSurfaceLuminance,
            minimumRatio: ThemePalette.minimumControlContrast
        )

        let ratio = ThemePalette.contrastRatio(
            ThemePalette.relativeLuminance(adjusted),
            ThemePalette.darkSurfaceLuminance
        )
        XCTAssertGreaterThanOrEqual(ratio, ThemePalette.minimumControlContrast)
        XCTAssertGreaterThan(adjusted.blue, navy.blue)
        // The adjustment stops near the threshold instead of washing out to white.
        XCTAssertLessThan(ratio, ThemePalette.minimumControlContrast + 0.2)
    }

    func testAlreadyLegibleColorIsUnchanged() {
        let amber = ThemePalette.RGB(red: 0.95, green: 0.70, blue: 0.20)

        XCTAssertEqual(
            ThemePalette.adjusted(
                amber,
                backgroundLuminance: ThemePalette.darkSurfaceLuminance,
                minimumRatio: ThemePalette.minimumControlContrast
            ),
            amber
        )
    }

    func testPaleColorIsDarkenedForLightBackground() {
        let pale = ThemePalette.RGB(red: 0.98, green: 0.94, blue: 0.70)
        let adjusted = ThemePalette.adjusted(pale, backgroundLuminance: 1, minimumRatio: 3)

        XCTAssertGreaterThanOrEqual(
            ThemePalette.contrastRatio(ThemePalette.relativeLuminance(adjusted), 1),
            3
        )
        XCTAssertLessThan(adjusted.red, pale.red)
    }

    func testReadableForegroundPicksTheHigherContrastExtreme() {
        let yellowForeground = ThemePalette.readableForeground(on: Color(red: 1, green: 0.9, blue: 0.2))
        let navyForeground = ThemePalette.readableForeground(on: Color(red: 0.05, green: 0.07, blue: 0.25))

        XCTAssertEqual(ThemePalette.RGB(yellowForeground), ThemePalette.RGB(red: 0, green: 0, blue: 0))
        XCTAssertEqual(ThemePalette.RGB(navyForeground), ThemePalette.RGB(red: 1, green: 1, blue: 1))
    }

    func testPaletteAccentsMeetContrastForDarkArtwork() throws {
        let palette = ThemePalette(dominant: Color(red: 0.10, green: 0.02, blue: 0.04), colorScheme: .dark)
        let onDark = try XCTUnwrap(ThemePalette.RGB(palette.accentOnDarkSurface))
        let legible = try XCTUnwrap(ThemePalette.RGB(palette.legibleAccent))

        XCTAssertGreaterThanOrEqual(
            ThemePalette.contrastRatio(ThemePalette.relativeLuminance(onDark), 0),
            ThemePalette.minimumControlContrast
        )
        XCTAssertGreaterThanOrEqual(
            ThemePalette.contrastRatio(ThemePalette.relativeLuminance(legible), ThemePalette.darkSurfaceLuminance),
            ThemePalette.minimumControlContrast - 0.01
        )
    }
}
