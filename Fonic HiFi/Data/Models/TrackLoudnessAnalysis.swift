import Foundation
import SwiftData

/// On-device EBU R128 analysis of one track, keyed by the durable track id.
/// Ramps are packed little-endian Float32 (seconds, LUFS) pairs, a format
/// Fonic controls, rather than a Codable projection of a Swift struct.
@Model
final class TrackLoudnessAnalysis {
    @Attribute(.unique) var trackID: UUID
    var integratedLoudnessLUFS: Float
    var loudnessRangeLU: Float?
    var truePeakDBTP: Float?
    var startRampData: Data
    var endRampData: Data
    var analysisVersion: Int
    var analyzedAt: Date
    /// Invalidation: the row is stale once the file's size or modification
    /// date differs from these.
    var sourceFileSize: Int64
    var sourceDateModified: Date

    init(profile: TrackLoudnessProfile) {
        trackID = profile.trackID
        integratedLoudnessLUFS = profile.integratedLoudnessLUFS
        loudnessRangeLU = profile.loudnessRangeLU
        truePeakDBTP = profile.truePeakDBTP
        startRampData = LoudnessRampPoint.pack(profile.startRamp)
        endRampData = LoudnessRampPoint.pack(profile.endRamp)
        analysisVersion = profile.analysisVersion
        analyzedAt = profile.analyzedAt
        sourceFileSize = profile.sourceFileSize
        sourceDateModified = profile.sourceDateModified
    }

    func apply(_ profile: TrackLoudnessProfile) {
        integratedLoudnessLUFS = profile.integratedLoudnessLUFS
        loudnessRangeLU = profile.loudnessRangeLU
        truePeakDBTP = profile.truePeakDBTP
        startRampData = LoudnessRampPoint.pack(profile.startRamp)
        endRampData = LoudnessRampPoint.pack(profile.endRamp)
        analysisVersion = profile.analysisVersion
        analyzedAt = profile.analyzedAt
        sourceFileSize = profile.sourceFileSize
        sourceDateModified = profile.sourceDateModified
    }

    var profile: TrackLoudnessProfile {
        TrackLoudnessProfile(
            trackID: trackID,
            integratedLoudnessLUFS: integratedLoudnessLUFS,
            loudnessRangeLU: loudnessRangeLU,
            truePeakDBTP: truePeakDBTP,
            startRamp: LoudnessRampPoint.unpack(startRampData),
            endRamp: LoudnessRampPoint.unpack(endRampData),
            analysisVersion: analysisVersion,
            analyzedAt: analyzedAt,
            sourceFileSize: sourceFileSize,
            sourceDateModified: sourceDateModified
        )
    }

    /// Row-level staleness check that avoids unpacking the ramps.
    func isCurrent(fileSize: Int64, dateModified: Date) -> Bool {
        analysisVersion == TrackLoudnessProfile.currentAnalysisVersion &&
            sourceFileSize == fileSize &&
            abs(sourceDateModified.timeIntervalSince(dateModified)) < 1
    }
}
