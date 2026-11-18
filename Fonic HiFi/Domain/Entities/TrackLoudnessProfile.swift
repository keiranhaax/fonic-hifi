import Foundation

/// One point of a loudness ramp: how many seconds into the track (start ramp)
/// or before its end (end ramp) the momentary loudness first, or last,
/// reached `loudnessLUFS`.
public struct LoudnessRampPoint: Sendable, Equatable {
    public let seconds: Float
    public let loudnessLUFS: Float

    public init(seconds: Float, loudnessLUFS: Float) {
        self.seconds = seconds
        self.loudnessLUFS = loudnessLUFS
    }

    /// Packed little-endian Float32 (seconds, LUFS) pairs. The stored format
    /// is Fonic's own, so a change to this struct can never break a stored row.
    public static func pack(_ points: [LoudnessRampPoint]) -> Data {
        var data = Data(capacity: points.count * 8)
        for point in points {
            for value in [point.seconds, point.loudnessLUFS] {
                var bits = value.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
            }
        }
        return data
    }

    public static func unpack(_ data: Data) -> [LoudnessRampPoint] {
        let pairSize = 8
        guard data.count >= pairSize else { return [] }
        var points: [LoudnessRampPoint] = []
        points.reserveCapacity(data.count / pairSize)
        var offset = data.startIndex
        while data.distance(from: offset, to: data.endIndex) >= pairSize {
            let seconds = readFloat(data, at: offset)
            let loudness = readFloat(data, at: offset + 4)
            points.append(LoudnessRampPoint(seconds: seconds, loudnessLUFS: loudness))
            offset += pairSize
        }
        return points
    }

    private static func readFloat(_ data: Data, at offset: Data.Index) -> Float {
        var bits: UInt32 = 0
        withUnsafeMutableBytes(of: &bits) { buffer in
            data.copyBytes(to: buffer, from: offset ..< offset + 4)
        }
        return Float(bitPattern: UInt32(littleEndian: bits))
    }
}

/// Sendable projection of one track's on-device loudness analysis.
public struct TrackLoudnessProfile: Sendable, Equatable {
    /// Bump when the measurement or ramp extraction changes, so stored rows
    /// are recomputed. Version 2 added the true peak; version 3 put the
    /// momentary hops on the 100 ms sample-clock grid and counted the tail.
    public static let currentAnalysisVersion = 3

    public let trackID: UUID
    public let integratedLoudnessLUFS: Float
    public let loudnessRangeLU: Float?
    /// The decoded file's highest true peak across its channels, in dBTP
    /// (ITU-R BS.1770-4 Annex 2, measured at the file's own rate). `nil` for
    /// analyses before version 2, for digital silence, which has no peak,
    /// and for files whose samples are not finite.
    public let truePeakDBTP: Float?
    public let startRamp: [LoudnessRampPoint]
    public let endRamp: [LoudnessRampPoint]
    public let analysisVersion: Int
    public let analyzedAt: Date
    public let sourceFileSize: Int64
    public let sourceDateModified: Date

    public init(
        trackID: UUID,
        integratedLoudnessLUFS: Float,
        loudnessRangeLU: Float? = nil,
        truePeakDBTP: Float? = nil,
        startRamp: [LoudnessRampPoint],
        endRamp: [LoudnessRampPoint],
        analysisVersion: Int = TrackLoudnessProfile.currentAnalysisVersion,
        analyzedAt: Date,
        sourceFileSize: Int64,
        sourceDateModified: Date
    ) {
        self.trackID = trackID
        self.integratedLoudnessLUFS = integratedLoudnessLUFS
        self.loudnessRangeLU = loudnessRangeLU
        self.truePeakDBTP = truePeakDBTP
        self.startRamp = startRamp
        self.endRamp = endRamp
        self.analysisVersion = analysisVersion
        self.analyzedAt = analyzedAt
        self.sourceFileSize = sourceFileSize
        self.sourceDateModified = sourceDateModified
    }

    /// Whether this analysis still describes a file of `fileSize` bytes last
    /// modified at `dateModified`, under the current analysis version.
    public func isCurrent(fileSize: Int64, dateModified: Date) -> Bool {
        analysisVersion == Self.currentAnalysisVersion &&
            sourceFileSize == fileSize &&
            abs(sourceDateModified.timeIntervalSince(dateModified)) < 1
    }
}
