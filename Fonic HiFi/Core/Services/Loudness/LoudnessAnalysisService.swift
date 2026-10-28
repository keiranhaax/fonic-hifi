import AVFoundation
import Foundation
import OSLog

/// Decodes one file, measures its true peak at the source rate with
/// `TruePeakMeter`, resamples it to the analysis rate, measures it with
/// `LoudnessMeter`, and derives the transition ramps. Runs off the main
/// actor and reads nothing but the file it is given; nothing leaves the
/// device. Cancellation between chunks throws and leaves no result.
actor LoudnessAnalysisService {
    /// The reference player's analysis rate. Content above its Nyquist
    /// frequency is dropped by the resampler, which the integrated loudness
    /// tolerates for ramps and normalization.
    static let analysisSampleRate: Double = 11_025
    private static let framesPerRead: AVAudioFrameCount = 16_384

    private let logger = Log.logger(.loudnessAnalysis)

    init() {}

    func analyze(
        url: URL,
        trackID: UUID,
        fileSize: Int64,
        dateModified: Date,
        now: Date = Date()
    ) throws -> TrackLoudnessProfile {
        let file = try AVAudioFile(forReading: url)
        let sourceFormat = file.processingFormat
        let channelCount = Int(sourceFormat.channelCount)
        guard channelCount > 0,
              let analysisFormat = AVAudioFormat(
                  standardFormatWithSampleRate: Self.analysisSampleRate,
                  channels: sourceFormat.channelCount
              ),
              let converter = AVAudioConverter(from: sourceFormat, to: analysisFormat),
              let meter = LoudnessMeter(sampleRate: Self.analysisSampleRate, channelCount: channelCount),
              let truePeakMeter = TruePeakMeter(
                  sampleRate: sourceFormat.sampleRate,
                  channelCount: channelCount,
                  maximumFrameCount: Int(Self.framesPerRead)
              )
        else {
            throw LoudnessAnalysisError.unsupportedFormat
        }

        let ratio = Self.analysisSampleRate / sourceFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(Self.framesPerRead) * ratio) + 64
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: Self.framesPerRead),
              let sourceChannels = inputBuffer.floatChannelData,
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: analysisFormat, frameCapacity: outputCapacity)
        else {
            throw LoudnessAnalysisError.unsupportedFormat
        }

        var reachedEnd = false
        while !reachedEnd {
            try Task.checkCancellation()
            try file.read(into: inputBuffer, frameCount: Self.framesPerRead)
            reachedEnd = inputBuffer.frameLength < Self.framesPerRead
            // The true peak needs the source rate: the analysis rate has
            // already dropped everything above 5.5 kHz.
            let sourceFrames = Int(inputBuffer.frameLength)
            for channel in 0 ..< channelCount {
                truePeakMeter.process(
                    UnsafeBufferPointer(start: sourceChannels[channel], count: sourceFrames),
                    channel: channel
                )
            }
            var consumed = false
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                if consumed {
                    outStatus.pointee = reachedEnd ? .endOfStream : .noDataNow
                    return nil
                }
                consumed = true
                if inputBuffer.frameLength == 0 {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return inputBuffer
            }
            if let conversionError {
                throw LoudnessAnalysisError.decodingFailed(conversionError.localizedDescription)
            }
            if status == .error {
                throw LoudnessAnalysisError.decodingFailed("Conversion failed")
            }
            meter.process(channels: Self.planarChannels(of: outputBuffer))
            outputBuffer.frameLength = 0
            if status == .endOfStream {
                break
            }
        }

        // Flush what the resampler still holds.
        try Task.checkCancellation()
        var flushError: NSError?
        let flushStatus = converter.convert(to: outputBuffer, error: &flushError) { _, outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        if flushStatus != .error {
            meter.process(channels: Self.planarChannels(of: outputBuffer))
        }

        let measurement = meter.finish()
        let truePeakDBTP = truePeakMeter.finish()
        try Task.checkCancellation()
        logger.info(
            """
            Analyzed track loudness:
            integrated=\(measurement.integratedLUFS, privacy: .public)
            truePeakDBTP=\(truePeakDBTP ?? -Float.infinity, privacy: .public)
            blocks=\(measurement.momentaryLUFS.count, privacy: .public)
            file=\(url.lastPathComponent, privacy: .private(mask: .hash))
            """
        )
        return TrackLoudnessProfile(
            trackID: trackID,
            integratedLoudnessLUFS: measurement.integratedLUFS.isFinite
                ? measurement.integratedLUFS
                : LoudnessRamps.silenceLUFS,
            truePeakDBTP: truePeakDBTP,
            startRamp: LoudnessRamps.startRamp(momentary: measurement.momentaryLUFS),
            endRamp: LoudnessRamps.endRamp(
                momentary: measurement.momentaryLUFS,
                duration: Float(measurement.duration)
            ),
            analyzedAt: now,
            sourceFileSize: fileSize,
            sourceDateModified: dateModified
        )
    }

    private static func planarChannels(of buffer: AVAudioPCMBuffer) -> [[Float]] {
        guard let data = buffer.floatChannelData else { return [] }
        let frames = Int(buffer.frameLength)
        return (0 ..< Int(buffer.format.channelCount)).map { channel in
            Array(UnsafeBufferPointer(start: data[channel], count: frames))
        }
    }
}

enum LoudnessAnalysisError: Error, Equatable {
    case unsupportedFormat
    case decodingFailed(String)
}
