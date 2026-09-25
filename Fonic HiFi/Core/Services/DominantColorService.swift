//
//  DominantColorService.swift
//  Fonic HiFi
//
//  Centralized color extraction service that provides ThemePalette
//  for full-app artwork-reactive theming.
//

import CoreGraphics
import ImageIO
import SwiftUI

/// Centralized service for extracting dominant colors and generating theme palettes.
/// Shared across the app to ensure color consistency during transitions.
@MainActor
final class DominantColorService: ObservableObject {
    typealias ArtworkDataProvider = @MainActor @Sendable (UUID) async -> Data?
    /// Shared singleton instance
    static let shared = DominantColorService()

    /// Current theme palette derived from the active track's artwork
    @Published private(set) var palette: ThemePalette = .neutral

    /// Current dominant color (for backward compatibility)
    var dominantColor: Color { palette.dominant }

    /// Track ID of the currently extracted color (for cache validation)
    @Published private(set) var currentTrackID: UUID?

    // MARK: - Private State

    private var colorCache: [UUID: Color] = [:]
    private var extractionGeneration = 0
    private let maxCacheSize = 50

    /// Current color scheme for palette adaptation
    private var currentColorScheme: ColorScheme = .dark

    /// Whether artwork theming is enabled
    private var themingEnabled: Bool = true

    /// Whether theming is enabled for light mode specifically
    private var lightModeThemingEnabled: Bool = true

    /// The raw dominant color before palette derivation
    private var rawDominantColor: Color = .accentColor

    /// Animation duration for palette transitions
    private let transitionDuration: Double = 2.5

    /// Whether app-authored palette transitions should be suppressed
    private var reduceMotionEnabled = false
    private var artworkDataProvider: ArtworkDataProvider?

    var paletteTransitionAnimation: Animation? {
        reduceMotionEnabled ? nil : .easeInOut(duration: transitionDuration)
    }

    // MARK: - Initialization

    private init() {
        rebuildPalette()
    }

    // MARK: - Public API

    /// Update the current color scheme (call from views observing colorScheme)
    func updateColorScheme(_ colorScheme: ColorScheme) {
        guard colorScheme != currentColorScheme else { return }
        currentColorScheme = colorScheme
        publishPaletteChange()
    }

    /// Update whether theming is globally enabled
    func updateThemingEnabled(_ enabled: Bool) {
        guard enabled != themingEnabled else { return }
        themingEnabled = enabled
        publishPaletteChange()
    }

    /// Update whether theming is enabled for light mode
    func updateLightModeThemingEnabled(_ enabled: Bool) {
        guard enabled != lightModeThemingEnabled else { return }
        lightModeThemingEnabled = enabled
        publishPaletteChange()
    }

    /// Update whether palette transitions should honor Reduce Motion.
    func updateReduceMotion(_ enabled: Bool) {
        reduceMotionEnabled = enabled
    }

    /// Inject the cached SwiftData artwork reader used by production
    /// composition. The provider is intentionally optional for previews/tests.
    func setArtworkDataProvider(_ provider: ArtworkDataProvider?) {
        artworkDataProvider = provider
    }

    /// Extract dominant color for the given track.
    /// Uses cache if available, otherwise extracts asynchronously.
    func extractColor(for track: Track?, refreshArtwork: Bool = false) async {
        if refreshArtwork, let id = track?.id {
            colorCache.removeValue(forKey: id)
            currentTrackID = nil
        }
        extractionGeneration += 1
        let generation = extractionGeneration
        guard let track else {
            rawDominantColor = .accentColor
            currentTrackID = nil
            publishPaletteChange()
            return
        }

        // Skip if already extracted for this track
        guard track.id != currentTrackID else { return }

        // Check cache first
        if let cached = colorCache[track.id] {
            rawDominantColor = cached
            currentTrackID = track.id
            publishPaletteChange()
            return
        }

        let provider = artworkDataProvider
        let providerArtwork = await provider?(track.id)
        guard generation == extractionGeneration else { return }

        // Resolve the cached provider first, then use embedded track artwork.
        guard let artworkData = providerArtwork ?? track.artwork else {
            rawDominantColor = .accentColor
            currentTrackID = track.id
            publishPaletteChange()
            return
        }

        let extractedColor = await Self.extractDominantColor(from: artworkData)

        guard !Task.isCancelled, generation == extractionGeneration else { return }

        // Cache result
        colorCache[track.id] = extractedColor
        maintainCacheSize()

        // Apply with animation
        rawDominantColor = extractedColor
        currentTrackID = track.id
        publishPaletteChange()
    }

    /// Extract dominant color for the given album.
    /// Uses cache if available, otherwise extracts asynchronously.
    func extractColor(for album: Album?) async {
        extractionGeneration += 1
        let generation = extractionGeneration
        guard let album else {
            rawDominantColor = .accentColor
            currentTrackID = nil
            publishPaletteChange()
            return
        }

        // Check cache first (reusing same cache as tracks)
        if let cached = colorCache[album.id] {
            rawDominantColor = cached
            currentTrackID = album.id
            publishPaletteChange()
            return
        }

        // No artwork - use default
        guard let artworkData = album.artwork else {
            rawDominantColor = .accentColor
            currentTrackID = album.id
            publishPaletteChange()
            return
        }

        let extractedColor = await Self.extractDominantColor(from: artworkData)

        guard !Task.isCancelled, generation == extractionGeneration else { return }

        // Cache result
        colorCache[album.id] = extractedColor
        maintainCacheSize()

        // Apply with animation
        rawDominantColor = extractedColor
        currentTrackID = album.id
        publishPaletteChange()
    }

    /// Clear the cache and reset to default color
    func reset() {
        // Invalidate any provider/quantization task that is still awaiting
        // artwork data so a stale result cannot repopulate state after reset.
        extractionGeneration += 1
        colorCache.removeAll()
        currentTrackID = nil
        rawDominantColor = .accentColor
        rebuildPalette()
    }

    /// Pre-compute and cache album colors without updating the active palette.
    func prewarmColorCache(for albums: [Album]) async {
        for album in albums {
            await prewarmColorCache(for: album)
        }
    }

    // MARK: - Private Helpers

    private func publishPaletteChange() {
        guard let animation = paletteTransitionAnimation else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                rebuildPalette()
            }
            return
        }

        withAnimation(animation) {
            rebuildPalette()
        }
    }

    private func rebuildPalette() {
        // Check if theming should be active
        let shouldApplyTheming: Bool = {
            guard themingEnabled else { return false }
            guard currentTrackID != nil else { return false }
            if currentColorScheme == .light && !lightModeThemingEnabled {
                return false
            }
            return true
        }()

        if shouldApplyTheming {
            palette = ThemePalette(dominant: rawDominantColor, colorScheme: currentColorScheme)
        } else {
            palette = ThemePalette.neutral(for: currentColorScheme)
        }
    }

    private func maintainCacheSize() {
        guard colorCache.count > maxCacheSize else { return }

        let overflow = colorCache.count - maxCacheSize
        let keysToRemove = Array(colorCache.keys.prefix(overflow))
        keysToRemove.forEach { colorCache.removeValue(forKey: $0) }
    }

    private func prewarmColorCache(for album: Album) async {
        if colorCache[album.id] != nil {
            return
        }

        guard let artworkData = album.artwork else {
            colorCache[album.id] = .accentColor
            maintainCacheSize()
            return
        }

        let extractedColor = await Self.extractDominantColor(from: artworkData)

        colorCache[album.id] = extractedColor
        maintainCacheSize()
    }

    /// Deterministic, bounded dominant-color extraction used by production and
    /// focused tests. ImageIO creates at most a 48×48 RGBA buffer; quantized
    /// buckets avoid unbounded clustering allocations while retaining vivid
    /// colors that an arithmetic average would wash out.
    @concurrent
    static func extractDominantColor(from data: Data) async -> Color {
        guard data.count > 8 else { return Color(white: 0.5) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(
                  source,
                  0,
                  [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 48,
                      kCGImageSourceShouldCacheImmediately: true,
                  ] as CFDictionary
              )
        else {
            return Color(white: 0.5)
        }

        let width = 48
        let height = 48
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }

            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return Color(white: 0.5) }

        struct Bucket {
            var count = 0
            var red = 0
            var green = 0
            var blue = 0
        }

        var buckets: [Int: Bucket] = [:]
        buckets.reserveCapacity(64)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Int(pixels[index + 3])
            guard alpha >= 24 else { continue }
            let red = Int(pixels[index])
            let green = Int(pixels[index + 1])
            let blue = Int(pixels[index + 2])
            let key = (red >> 4) << 8 | (green >> 4) << 4 | (blue >> 4)
            var bucket = buckets[key, default: Bucket()]
            bucket.count += 1
            bucket.red += red
            bucket.green += green
            bucket.blue += blue
            buckets[key] = bucket
        }

        guard !buckets.isEmpty else { return Color(white: 0.5) }

        func saturationAndBrightness(_ bucket: Bucket) -> (saturation: Double, brightness: Double) {
            let count = Double(bucket.count)
            let red = Double(bucket.red) / count / 255
            let green = Double(bucket.green) / count / 255
            let blue = Double(bucket.blue) / count / 255
            let maximum = max(red, green, blue)
            let minimum = min(red, green, blue)
            let saturation = maximum == 0 ? 0 : (maximum - minimum) / maximum
            return (saturation, maximum)
        }

        func score(_ bucket: Bucket) -> (Double, Int) {
            let count = Double(bucket.count)
            let (saturation, brightness) = saturationAndBrightness(bucket)
            let contrast = min(abs(brightness - 0.08), abs(brightness - 0.92))
            let exclusionPenalty = brightness < 0.06 || brightness > 0.98 ? 0.08 : 1.0
            return (count * (0.5 + saturation) * max(0.15, contrast) * exclusionPenalty, -bucket.count)
        }

        let vividBuckets = buckets.filter { bucket in
            let (saturation, brightness) = saturationAndBrightness(bucket.value)
            return saturation >= 0.2 && brightness >= 0.08 && brightness <= 0.98
        }
        let candidates = vividBuckets.isEmpty ? buckets : vividBuckets
        let sortedBuckets = candidates.sorted { lhs, rhs in
            let left = score(lhs.value)
            let right = score(rhs.value)
            if left.0 != right.0 { return left.0 > right.0 }
            if left.1 != right.1 { return left.1 < right.1 }
            return lhs.key < rhs.key
        }
        guard let selected = sortedBuckets.first?.value else {
            return .accentColor
        }

        let count = Double(selected.count)
        return Color(
            red: Double(selected.red) / count / 255,
            green: Double(selected.green) / count / 255,
            blue: Double(selected.blue) / count / 255
        )
    }
}
