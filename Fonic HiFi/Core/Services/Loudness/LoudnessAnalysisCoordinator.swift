import Foundation
import OSLog

/// Runs the on-device loudness analysis for tracks that have none, one track
/// at a time at utility priority, only while the user has turned it on and
/// the app is in the foreground. Mirrors the metadata enrichment gating: a
/// request during a run folds into one more pass, and leaving the foreground
/// cancels the run. Nothing leaves the device.
@MainActor
final class LoudnessAnalysisCoordinator: ObservableObject {
    static let preferenceKey = "audio.loudnessAnalysisEnabled"
    static let batchSize = 25

    @Published private(set) var isRunning = false
    @Published private(set) var analyzedCount = 0

    private let store: LoudnessAnalysisStore
    private let analyzer: LoudnessAnalysisService
    private let allowsChanges: Bool
    private let logger = Log.logger(.loudnessAnalysis)
    private var enabled = false
    private var active = false
    private var needsAnotherPass = false
    private var task: Task<Void, Never>?
    /// Tracks whose analysis failed this session. They are skipped until the
    /// next launch so one unreadable file cannot pin every run.
    private var failedTrackIDs: Set<UUID> = []

    init(
        store: LoudnessAnalysisStore,
        analyzer: LoudnessAnalysisService = LoudnessAnalysisService(),
        allowsChanges: Bool = true
    ) {
        self.store = store
        self.analyzer = analyzer
        self.allowsChanges = allowsChanges
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        if enabled {
            requestRun()
        } else {
            needsAnotherPass = false
            task?.cancel()
        }
    }

    func setActive(_ active: Bool) {
        guard self.active != active else { return }
        self.active = active
        if active {
            requestRun()
        } else {
            needsAnotherPass = false
            task?.cancel()
        }
    }

    func requestRun() {
        guard enabled, active, allowsChanges else { return }
        guard task == nil else {
            needsAnotherPass = true
            return
        }
        isRunning = true
        task = Task(priority: .utility) { [weak self] in
            await self?.run()
        }
    }

    func cancel() {
        needsAnotherPass = false
        task?.cancel()
    }

    private func run() async {
        defer {
            task = nil
            isRunning = false
            if needsAnotherPass {
                needsAnotherPass = false
                requestRun()
            }
        }

        // Each batch resumes at the previous batch's last track and skips
        // what this run already attempted, so the run moves through the
        // library once and failed files can never fill a batch.
        var cursor: Date?
        var attemptedTrackIDs: Set<UUID> = []
        while !Task.isCancelled {
            let candidates: [LoudnessAnalysisCandidate]
            do {
                candidates = try await store.pendingCandidates(
                    limit: Self.batchSize,
                    excluding: failedTrackIDs.union(attemptedTrackIDs),
                    addedOnOrAfter: cursor
                )
            } catch {
                logger.error("Could not list tracks for loudness analysis: \(error.localizedDescription, privacy: .private)")
                return
            }
            guard let last = candidates.last else { return }
            cursor = last.dateAdded

            for candidate in candidates {
                guard !Task.isCancelled else { return }
                attemptedTrackIDs.insert(candidate.trackID)
                do {
                    let profile = try await analyzer.analyze(
                        url: candidate.url,
                        trackID: candidate.trackID,
                        fileSize: candidate.fileSize,
                        dateModified: candidate.dateModified
                    )
                    try Task.checkCancellation()
                    if try await store.save(profile) {
                        analyzedCount += 1
                    }
                } catch is CancellationError {
                    return
                } catch {
                    failedTrackIDs.insert(candidate.trackID)
                    logger.warning(
                        """
                        Loudness analysis failed for \(candidate.url.lastPathComponent, privacy: .private(mask: .hash)): \
                        \(error.localizedDescription, privacy: .private)
                        """
                    )
                }
                // One track at a time, with the main actor released between
                // tracks so playback commands are never queued behind a run.
                await Task.yield()
            }
        }
    }
}
