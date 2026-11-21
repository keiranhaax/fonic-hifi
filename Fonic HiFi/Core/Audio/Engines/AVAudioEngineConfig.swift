//
//  AVAudioEngineConfig.swift
//  Fonic HiFi
//
//  Created by Keiran on 5/27/25.
//

import AVFoundation
import Foundation

/// Configuration helper for AVAudioEngine setup and optimization
public enum AVAudioEngineConfig {
    // MARK: - Buffer Configuration

    /// Calculate optimal buffer size based on performance mode
    public static func optimalBufferSize(for mode: PerformanceMode) -> AVAudioFrameCount {
        switch mode {
        case .balanced:
            512 // Good balance of latency and performance
        case .quality:
            2048 // Larger buffer for stability
        case .efficiency:
            4096 // Maximum efficiency, higher latency
        }
    }

    // MARK: - Sample Rate Configuration

    /// Common sample rates supported by iOS devices
    public static let commonSampleRates: [Double] = [
        44100, // CD quality
        48000, // Professional audio
        88200, // 2x CD quality
        96000, // High-res
        176_400, // 4x CD quality
        192_000, // Maximum high-res
    ]

    // MARK: - Format Validation

    /// Check if a format is natively supported by AVAudioEngine
    public static func isFormatNativelySupported(_ format: AudioFormat) -> Bool {
        switch format {
        // FLAC decodes through AVAudioFile, the same reader the AudioKit adapter uses.
        case .mp3, .aac, .alac, .flac, .wav, .aiff:
            true
        case .ape, .dsd:
            false
        case .unknown:
            false
        }
    }
}
