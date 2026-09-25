//
//  DominantColorServiceTests.swift
//  Fonic HiFiTests
//

import SwiftUI
import UIKit
import XCTest

@testable import Fonic_HiFi

@MainActor
final class DominantColorServiceTests: XCTestCase {

    var sut: DominantColorService!

    override func setUp() async throws {
        sut = DominantColorService.shared
        sut.updateThemingEnabled(true)
        sut.updateLightModeThemingEnabled(true)
        sut.updateColorScheme(.dark)
        sut.updateReduceMotion(false)
        sut.reset()
        sut.setArtworkDataProvider(nil)
    }

    // MARK: - Palette Tests

    func testInitialPaletteIsNeutral() {
        // When no track has been processed, palette should be neutral
        XCTAssertFalse(sut.palette.isVibrant)
    }

    func testPaletteUpdatesWhenColorSchemeChanges() {
        // Update color scheme
        sut.updateColorScheme(.light)
        let lightPalette = sut.palette

        sut.updateColorScheme(.dark)
        let darkPalette = sut.palette

        // Palettes should differ in color scheme
        XCTAssertEqual(lightPalette.colorScheme, .light)
        XCTAssertEqual(darkPalette.colorScheme, .dark)
    }

    func testPaletteRespectsThemingDisabled() {
        // Disable theming
        sut.updateThemingEnabled(false)

        // Palette should be neutral even if a color was extracted
        XCTAssertFalse(sut.palette.isVibrant)
    }

    func testPaletteTransitionAnimationRespectsReduceMotion() {
        sut.updateReduceMotion(true)
        XCTAssertNil(sut.paletteTransitionAnimation)

        sut.updateReduceMotion(false)
        XCTAssertNotNil(sut.paletteTransitionAnimation)
    }

    func testResetClearsPaletteToNeutral() {
        // Reset should clear to neutral
        sut.reset()

        XCTAssertFalse(sut.palette.isVibrant)
        XCTAssertNil(sut.currentTrackID)
    }

    func testDominantColorPrefersVividClusterOverGrayBackground() async {
        let data = makeSyntheticPNG { context, rect in
            UIColor(white: 0.78, alpha: 1).setFill()
            context.fill(rect)
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: rect.midX - 36, y: rect.midY - 36, width: 72, height: 72))
        }

        let color = await DominantColorService.extractDominantColor(from: data)
        let uiColor = UIColor(color)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        XCTAssertTrue(uiColor.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha))
        XCTAssertGreaterThan(saturation, 0.35)
        XCTAssertGreaterThan(brightness, 0.2)
    }

    func testDominantColorUsesNeutralFallbackForInvalidArtwork() async {
        let color = await DominantColorService.extractDominantColor(from: Data([0x01, 0x02]))
        XCTAssertFalse(ThemePalette(dominant: color, colorScheme: .dark).isVibrant)
    }

    func testArtworkProviderWinsOverTrackFallback() async throws {
        let providerData = makeSyntheticPNG { context, rect in
            UIColor.systemRed.setFill()
            context.fill(rect)
        }
        let fallbackData = makeSyntheticPNG { context, rect in
            UIColor(red: 0.05, green: 0.82, blue: 0.18, alpha: 1).setFill()
            context.fill(rect)
        }
        let track = Track(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("provider.flac"),
            title: "Provider",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 1,
            isLossless: true,
        )
        track.artwork = fallbackData
        sut.setArtworkDataProvider { _ in providerData }

        await sut.extractColor(for: track)

        XCTAssertTrue(sut.palette.isVibrant)
        XCTAssertEqual(sut.currentTrackID, track.id)
    }

    func testTrackArtworkIsUsedWhenProviderHasNoData() async {
        let fallbackData = makeSyntheticPNG { context, rect in
            UIColor.systemGreen.setFill()
            context.fill(rect)
        }
        let track = Track(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("fallback.flac"),
            title: "Fallback",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 1,
            isLossless: true,
        )
        track.artwork = fallbackData
        sut.setArtworkDataProvider { _ in nil }

        await sut.extractColor(for: track)

        XCTAssertTrue(sut.palette.isVibrant)
        XCTAssertEqual(sut.currentTrackID, track.id)
    }

    func testStaleProviderResultCannotReplaceNewerGeneration() async {
        let firstData = makeSyntheticPNG { context, rect in
            UIColor.systemRed.setFill()
            context.fill(rect)
        }
        let secondData = makeSyntheticPNG { context, rect in
            UIColor.systemBlue.setFill()
            context.fill(rect)
        }
        let firstTrack = Track(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("first.flac"),
            title: "First",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 1,
            isLossless: true,
        )
        let secondTrack = Track(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("second.flac"),
            title: "Second",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 1,
            isLossless: true,
        )
        let gate = ProviderGate()
        sut.setArtworkDataProvider { trackID in
            if trackID == firstTrack.id {
                return await gate.waitForRelease() ? firstData : nil
            }
            return secondData
        }

        let firstTask = Task { await sut.extractColor(for: firstTrack) }
        let requestReceived = await gate.waitForRequest()
        XCTAssertTrue(requestReceived)
        await sut.extractColor(for: secondTrack)
        await gate.release()
        await firstTask.value

        XCTAssertEqual(sut.currentTrackID, secondTrack.id)
    }

    func testResetInvalidatesInFlightProviderResult() async throws {
        let artwork = makeSyntheticPNG { context, rect in
            UIColor.systemOrange.setFill()
            context.fill(rect)
        }
        let track = Track(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("reset-race.flac"),
            title: "Reset Race",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 1,
            isLossless: true,
        )
        let gate = ProviderGate()
        sut.setArtworkDataProvider { _ in
            await gate.waitForRelease()
            return artwork
        }

        let extractionTask = Task { await sut.extractColor(for: track) }
        let requestReceived = await gate.waitForRequest()
        XCTAssertTrue(requestReceived)
        sut.reset()
        await gate.release()
        await extractionTask.value

        XCTAssertNil(sut.currentTrackID)
        XCTAssertFalse(sut.palette.isVibrant)
    }

    private func makeSyntheticPNG(
        drawing: (UIGraphicsImageRendererContext, CGRect) -> Void,
    ) -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 160))
        let image = renderer.image { context in
            drawing(context, CGRect(x: 0, y: 0, width: 160, height: 160))
        }
        return image.pngData() ?? Data()
    }
}

private actor ProviderGate {
    private var requested = false
    private var released = false
    private var requestContinuation: CheckedContinuation<Bool, Never>?
    private var releaseContinuation: CheckedContinuation<Bool, Never>?

    func waitForRequest() async -> Bool {
        if requested { return true }
        return await withCheckedContinuation { continuation in
            requestContinuation = continuation
        }
    }

    func waitForRelease() async -> Bool {
        requested = true
        requestContinuation?.resume(returning: true)
        requestContinuation = nil
        if released { return true }
        return await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func release() {
        released = true
        releaseContinuation?.resume(returning: true)
        releaseContinuation = nil
    }
}
