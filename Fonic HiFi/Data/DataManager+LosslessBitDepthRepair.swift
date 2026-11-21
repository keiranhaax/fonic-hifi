//
//  DataManager+LosslessBitDepthRepair.swift
//  Fonic HiFi
//

import Foundation

@MainActor
extension DataManager {
    static let losslessBitDepthRepairDefaultsKey = "library.losslessSourceBitDepthRepair.v1.completed"
    static let losslessBitDepthRepairAttemptsKey = "library.losslessSourceBitDepthRepair.v1.incompleteAttempts"

    func repairLosslessSourceBitDepthsIfNeeded(
        formatDetector overrideDetector: (any FormatDetectionService)? = nil
    ) async {
        let ledger = OneTimeRepairLedger(
            completionKey: Self.losslessBitDepthRepairDefaultsKey,
            attemptsKey: Self.losslessBitDepthRepairAttemptsKey
        )
        guard mutationPolicy == .normal, !ledger.isComplete else {
            return
        }

        let batchSize = 100
        let detector = overrideDetector ?? AudioFormatDetectionManager()
        var scannedCount = 0
        var failedTrackCount = 0
        var updatedTrackCount = 0
        defer {
            if updatedTrackCount > 0 {
                invalidateLibrary()
            }
        }

        do {
            let candidateIDs = try await trackDataActor.losslessBitDepthRepairCandidateIDs()
            for start in stride(from: 0, to: candidateIDs.count, by: batchSize) {
                try Task.checkCancellation()
                let pageIDs = Array(candidateIDs[start ..< min(start + batchSize, candidateIDs.count)])
                let page = try await trackDataActor.losslessBitDepthRepairCandidates(for: pageIDs)
                var updates: [LosslessBitDepthRepairUpdate] = []
                updates.reserveCapacity(page.count)

                for candidate in page {
                    scannedCount += 1
                    do {
                        try Task.checkCancellation()
                        let info = try await detector.detectFormat(at: candidate.url)
                        guard info.format == .flac || info.format == .alac else { continue }
                        updates.append(
                            LosslessBitDepthRepairUpdate(
                                trackID: candidate.trackID,
                                bitDepth: Int(info.bitDepth)
                            )
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        failedTrackCount += 1
                        logger.warning(
                            "Lossless source-depth repair skipped a track: \(error.localizedDescription, privacy: .private)"
                        )
                    }
                }

                if !updates.isEmpty {
                    updatedTrackCount += try await trackDataActor.repairLosslessBitDepths(updates)
                }
            }

            guard failedTrackCount == 0 else {
                if ledger.recordIncompleteAttempt() {
                    logger.notice(
                        """
                        Lossless source-depth repair stopped retrying after its last allowed incomplete scan \
                        failed=\(failedTrackCount, privacy: .public)
                        """
                    )
                } else {
                    logger.notice("Lossless source-depth repair remains pending after an incomplete scan")
                }
                return
            }

            ledger.markComplete()
            logger.info(
                "Lossless source-depth repair complete scanned=\(scannedCount, privacy: .public) updated=\(updatedTrackCount, privacy: .public)"
            )
        } catch is CancellationError {
            logger.notice("Lossless source-depth repair cancelled; it will retry later")
        } catch {
            _ = ledger.recordIncompleteAttempt()
            logger.error("Lossless source-depth repair failed: \(error.localizedDescription, privacy: .private)")
        }
    }
}
