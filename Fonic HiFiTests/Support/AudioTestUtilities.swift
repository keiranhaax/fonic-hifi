@testable import Fonic_HiFi
import AVFoundation
import Foundation
import XCTest

/// The default ten bands, enabled, with gains keyed by band index.
func makeEqualizerConfiguration(gains: [Int: Float], bandwidth: Float = 1) -> EqualizerConfiguration {
    let bands = EqualizerConfiguration.default.bands.enumerated().map { index, band in
        EQBand(frequency: band.frequency, gain: gains[index] ?? 0, bandwidth: bandwidth)
    }
    return EqualizerConfiguration(bands: bands, isEnabled: true)
}

@MainActor
func makePCMTestAudioFile(
    duration: TimeInterval = 0.25,
    sampleRate: Double = 44_100,
    channels: AVAudioChannelCount = 2,
    fileExtension: String = "caf",
    testCase: XCTestCase
) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let url = directory.appendingPathComponent("test-audio.").appendingPathExtension(fileExtension)
    let buffer = try makeSineTestBuffer(duration: duration, sampleRate: sampleRate, channels: channels)

    let file = try AVAudioFile(forWriting: url, settings: buffer.format.settings)
    try file.write(from: buffer)

    testCase.addTeardownBlock {
        try? FileManager.default.removeItem(at: directory)
    }

    return url
}

/// Encodes a short tone with the system FLAC encoder, so decoder tests read a
/// real FLAC stream rather than PCM behind a `.flac` extension.
@MainActor
func makeFLACTestAudioFile(
    duration: TimeInterval = 0.25,
    sampleRate: Double = 44_100,
    channels: AVAudioChannelCount = 2,
    testCase: XCTestCase
) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    testCase.addTeardownBlock {
        try? FileManager.default.removeItem(at: directory)
    }

    let url = directory.appendingPathComponent("test-audio.flac")
    let buffer = try makeSineTestBuffer(duration: duration, sampleRate: sampleRate, channels: channels)
    let settings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatFLAC),
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: Int(channels),
        AVEncoderBitDepthHintKey: 16,
    ]

    let file = try AVAudioFile(forWriting: url, settings: settings)
    try file.write(from: buffer)
    // Closing finalizes the stream header before tests reopen the file.
    file.close()

    return url
}

private func makeSineTestBuffer(
    duration: TimeInterval,
    sampleRate: Double,
    channels: AVAudioChannelCount
) throws -> AVAudioPCMBuffer {
    let format = try XCTUnwrap(
        AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels),
        "The standard test environment must create a PCM audio format"
    )

    let frameCount = AVAudioFrameCount(duration * sampleRate)
    let buffer = try XCTUnwrap(
        AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
        "The standard test environment must allocate a PCM buffer"
    )

    buffer.frameLength = frameCount
    if let channelData = buffer.floatChannelData {
        let totalSamples = Int(buffer.frameLength)
        for channel in 0..<Int(channels) {
            let samples = channelData[channel]
            for index in 0..<totalSamples {
                samples[index] = sinf(2.0 * .pi * Float(index) / Float(sampleRate / 440.0)) * 0.1
            }
        }
    }

    return buffer
}
