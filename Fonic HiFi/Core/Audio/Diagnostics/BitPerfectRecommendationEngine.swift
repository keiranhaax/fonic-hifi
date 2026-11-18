//
//  BitPerfectRecommendationEngine.swift
//  Fonic HiFi
//
//  Created by Factory Droid on 10/6/25.
//

import Foundation

@MainActor
public protocol BitPerfectRecommendationGenerating {
    /// How far the validator's own inputs can be trusted, from 0.1 to 1.
    func validationConfidence(
        deviceInfo: DeviceValidationInfo?,
        sessionAnalysis: AudioSessionAnalysis,
        hasKnownDAC: Bool,
    ) -> Double
}

@MainActor
public final class BitPerfectRecommendationEngine: BitPerfectRecommendationGenerating {
    public init() {}

    public func validationConfidence(
        deviceInfo: DeviceValidationInfo?,
        sessionAnalysis: AudioSessionAnalysis,
        hasKnownDAC: Bool,
    ) -> Double {
        var confidence = 0.8

        if hasKnownDAC {
            confidence += 0.1
        }

        if deviceInfo?.type == .unknown {
            confidence -= 0.2
        }

        if !sessionAnalysis.isOptimal {
            confidence -= 0.1
        }

        return max(0.1, min(1.0, confidence))
    }
}
