//
//  BitPerfectValidator.swift
//  Fonic HiFi
//
//  Created by Claude on 5/27/25.
//

import AVFoundation
import Foundation
import OSLog

/// Concrete implementation of bit-perfect validation using AVAudioSession and format analysis
@MainActor
public final class BitPerfectValidator: BitPerfectValidatorService, ObservableObject {
    private let audioSession: AVAudioSession
    private let logger = Log.logger(.diagnosticsBitPerfectValidator)
    private let deviceManager: any BitPerfectDeviceManaging
    private let validationEngine: BitPerfectValidationEngine

    private struct ValidationCacheKey: Equatable {
        let sourceFormat: String
        let sourceSampleRate: Double
        let sourceBitDepth: UInt16
        let sourceChannels: UInt8
        let outputDevice: AudioDevice?
        let routeIdentifiers: [String]
        let sessionSampleRate: Double
        let sessionChannels: Int
        let systemVolume: Float
        let sessionCategory: String
        let sessionMode: String
        let context: BitPerfectEligibilityContext
    }

    private var lastValidation: (key: ValidationCacheKey, result: BitPerfectValidationResult, timestamp: Date)?
    private let validationCacheTimeout: TimeInterval = 5.0

    public init(
        audioSession: AVAudioSession = AVAudioSession.sharedInstance(),
        deviceManager: (any BitPerfectDeviceManaging)? = nil,
        processingAnalyzer: (any BitPerfectProcessingAnalyzing)? = nil,
        recommendationEngine: (any BitPerfectRecommendationGenerating)? = nil,
    ) {
        self.audioSession = audioSession
        let resolvedDeviceManager = deviceManager ?? BitPerfectDeviceManager()
        let resolvedProcessingAnalyzer = processingAnalyzer ?? BitPerfectProcessingAnalyzer()
        let resolvedRecommendationEngine = recommendationEngine ?? BitPerfectRecommendationEngine()

        self.deviceManager = resolvedDeviceManager
        self.validationEngine = BitPerfectValidationEngine(
            deviceManager: resolvedDeviceManager,
            processingAnalyzer: resolvedProcessingAnalyzer,
            recommendationEngine: resolvedRecommendationEngine
        )
    }

    // MARK: - Core Validation

    public func validateBitPerfectPlayback(
        sourceFormat: AudioFileInfo,
        outputDevice: AudioDevice?,
        context: BitPerfectEligibilityContext = .unknown
    ) async -> BitPerfectValidationResult {
        let formatName = sourceFormat.format.displayName
        let sampleRate = sourceFormat.sampleRate
        let bitDepth = sourceFormat.bitDepth
        logger.info("Starting bit-perfect validation for \(formatName, privacy: .public) at \(sampleRate, privacy: .public)Hz/\(bitDepth, privacy: .public)-bit")

        let cacheKey = makeCacheKey(
            sourceFormat: sourceFormat,
            outputDevice: outputDevice,
            context: context
        )
        if let cachedResult = getCachedValidationResult(for: cacheKey) {
            logger.debug("Returning cached validation result")
            return cachedResult
        }

        let result = await validationEngine.validate(
            session: audioSession,
            sourceFormat: sourceFormat,
            context: context
        )

        cacheValidationResult(result, for: cacheKey)

        let eligibility = result.isValid ? "ELIGIBLE" : "INELIGIBLE"
        let confidence = String(format: "%.1f%%", result.confidence * 100)
        logger.info(
            "Eligibility assessment complete: \(eligibility, privacy: .public) (confidence: \(confidence, privacy: .public))"
        )

        return result
    }

    // MARK: - Devices

    public func getAvailableDevicesWithCapabilities() async -> [DeviceWithCapabilities] {
        await deviceManager.availableDevices(using: audioSession)
    }

    public func getDACCompatibility(for deviceIdentifier: String) async -> DACCompatibilityInfo? {
        await deviceManager.dacCompatibility(for: deviceIdentifier)
    }

    // MARK: - Private Helpers

    private func getCachedValidationResult(for key: ValidationCacheKey) -> BitPerfectValidationResult? {
        guard let lastValidation,
              lastValidation.key == key,
              Date().timeIntervalSince(lastValidation.timestamp) < validationCacheTimeout
        else {
            return nil
        }
        return lastValidation.result
    }

    private func cacheValidationResult(_ result: BitPerfectValidationResult, for key: ValidationCacheKey) {
        lastValidation = (key, result, Date())
    }

    private func makeCacheKey(
        sourceFormat: AudioFileInfo,
        outputDevice: AudioDevice?,
        context: BitPerfectEligibilityContext
    ) -> ValidationCacheKey {
        let routeIdentifiers = audioSession.currentRoute.outputs.map {
            "\($0.uid)|\($0.portType.rawValue)"
        }
        return ValidationCacheKey(
            sourceFormat: sourceFormat.format.displayName,
            sourceSampleRate: sourceFormat.sampleRate,
            sourceBitDepth: sourceFormat.bitDepth,
            sourceChannels: sourceFormat.channels,
            outputDevice: outputDevice,
            routeIdentifiers: routeIdentifiers,
            sessionSampleRate: audioSession.sampleRate,
            sessionChannels: Int(audioSession.outputNumberOfChannels),
            systemVolume: audioSession.outputVolume,
            sessionCategory: audioSession.category.rawValue,
            sessionMode: audioSession.mode.rawValue,
            context: context
        )
    }

}
