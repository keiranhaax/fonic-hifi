import Foundation
import MusicKit
import OSLog
import SwiftUI

/// Lets a local repair that only fills empty song numbers keep the lookup
/// schedule it found, instead of making every album due again.
@MainActor
protocol EnrichmentCheckpointCarrying: AnyObject {
    /// Whether any schedule could be affected: lookups are on and at least
    /// one checkpoint exists. When false, a repair skips the carry entirely.
    func needsCheckpointCarry() async -> Bool
    func carryCheckpoints(from previous: [MetadataEnrichmentTarget], to current: [MetadataEnrichmentTarget]) async
}

/// Review lists matches waiting for a decision first, then items with
/// downloaded details, then everything else.
enum MetadataReviewGroup: Int, Comparable {
    case needsReview
    case downloaded
    case unmatched

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Owns the one cancellable library enrichment run, independent of Settings visibility.
@MainActor
final class MetadataEnrichmentService: ObservableObject, EnrichmentCheckpointCarrying {
    static let preferenceKey = "automaticMetadataEnrichment"
    static let musicBrainzPreferenceKey = "musicBrainzMetadataEnrichment"
    static let musicKitPreferenceKey = "musicKitMetadataEnrichment"

    struct ReviewItem: Identifiable {
        let target: MetadataEnrichmentTarget
        let candidate: MetadataEnrichmentResult?
        var id: String { target.cacheKey }

        var group: MetadataReviewGroup {
            if candidate != nil { return .needsReview }
            return target.downloadedSources.isEmpty ? .unmatched : .downloaded
        }
    }

    /// Stable within each group, so artists still precede albums.
    static func orderedForReview(_ items: [ReviewItem]) -> [ReviewItem] {
        items.enumerated()
            .sorted { lhs, rhs in
                lhs.element.group != rhs.element.group ? lhs.element.group < rhs.element.group : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    @Published private(set) var isRunning = false
    @Published private(set) var status = ""
    @Published private(set) var revision: UInt64 = 0
    @Published private(set) var reviewItems: [ReviewItem] = []
    @Published private(set) var musicKitStatus = ""
    @Published private(set) var isConnectingMusicKit = false

    private let dataActor: TrackDataActor
    private let client: AudioDBClient
    private let musicBrainz: MusicBrainzClient
    private let musicKit: MusicKitClient
    private let allowsChanges: Bool
    private let didChangeLibrary: () -> Void
    private var enabled = false
    private var active = false
    private var needsAnotherPass = false
    private var musicBrainzEnabled = false
    private var musicKitEnabled = false
    private var forcedTargets: Set<String> = []
    private var candidates: [String: MetadataEnrichmentResult] = [:]
    private var task: Task<Void, Never>?
    /// Finished lookups not yet written as checkpoints, with their retry delay
    /// and any match that waits for review.
    private var pendingCheckpoints: [String: (retryIn: TimeInterval, candidate: ReviewCandidate?)] = [:]
    private var lastCheckpointFlush = ContinuousClock.now
    private static let checkpointFlushCount = 20
    private static let checkpointFlushInterval: Duration = .seconds(30)

    init(
        dataActor: TrackDataActor,
        client: AudioDBClient = AudioDBClient(),
        musicBrainz: MusicBrainzClient = MusicBrainzClient(),
        musicKit: MusicKitClient = MusicKitClient(),
        allowsChanges: Bool = true,
        didChangeLibrary: @escaping () -> Void = {}
    ) {
        self.dataActor = dataActor
        self.client = client
        self.musicBrainz = musicBrainz
        self.musicKit = musicKit
        self.allowsChanges = allowsChanges
        self.didChangeLibrary = didChangeLibrary
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        if enabled {
            requestRun()
        } else {
            needsAnotherPass = false
            task?.cancel()
            status = ""
            musicKitStatus = ""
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
        guard task == nil, !isRunning else {
            needsAnotherPass = true
            return
        }
        isRunning = true
        status = String(localized: "Finding artwork and details…")
        task = Task { [weak self] in
            await self?.run()
        }
    }

    func setMusicBrainzEnabled(_ enabled: Bool) {
        guard musicBrainzEnabled != enabled else { return }
        musicBrainzEnabled = enabled
        task?.cancel()
        needsAnotherPass = task != nil
        if task == nil { requestRun() }
    }

    func setMusicKitEnabled(_ enabled: Bool) {
        guard musicKitEnabled != enabled else { return }
        musicKitEnabled = enabled
        if !enabled { musicKitStatus = "" }
        task?.cancel()
        needsAnotherPass = task != nil
        if task == nil { requestRun() }
    }

    func connectMusicKit() async -> Bool {
        guard !isConnectingMusicKit, allowsChanges, enabled, active else { return false }
        isConnectingMusicKit = true
        defer { isConnectingMusicKit = false }
        musicKitStatus = String(localized: "Connecting to Apple Music…")
        let authorization = await musicKit.requestAuthorization()
        do {
            try Task.checkCancellation()
            // The system authorization prompt deactivates the scene, so only the enrichment switch ends the attempt.
            guard enabled else {
                musicKitStatus = ""
                return false
            }
            guard authorization == .authorized else {
                musicKitStatus = MusicKitClient.connectionMessage(
                    authorization == .restricted ? MusicKitClient.Failure.restricted : MusicKitClient.Failure.authorizationRequired
                )
                return false
            }
            try await musicKit.verifyAccess()
            try Task.checkCancellation()
            guard enabled else {
                musicKitStatus = ""
                return false
            }
            musicKitStatus = String(localized: "Apple Music catalog connection verified.")
            return true
        } catch {
            guard enabled, !Task.isCancelled else {
                musicKitStatus = ""
                return false
            }
            musicKitStatus = MusicKitClient.connectionMessage(error)
            AudioDBClient.logFailure(error, phase: "apple_connection")
            return false
        }
    }

    func refreshReviewItems() async {
        do {
            let targets = try await dataActor.metadataEnrichmentTargets()
            // Matches found before a relaunch are stored with their checkpoint.
            await client.setCheckpointScope(checkpointScope)
            let stored = await client.reviewCandidates(for: targets)
            reviewItems = Self.orderedForReview(targets.map { target in
                ReviewItem(target: target, candidate: candidates[target.cacheKey] ?? stored[target.cacheKey]?.result)
            })
        } catch {
            status = String(localized: "Unable to load downloaded details. Try again.")
        }
    }

    func retry(_ target: MetadataEnrichmentTarget) {
        forcedTargets.insert(target.cacheKey)
        requestRun()
    }

    func confirm(_ item: ReviewItem) async {
        guard !isRunning, enabled, active, allowsChanges, let candidate = item.candidate else { return }
        isRunning = true
        defer { finishReviewChange() }
        do {
            try await dataActor.confirmMetadataIdentity(item.target, providerIDs: candidate.providerIDs)
            candidates[item.id] = nil
            await client.clearReviewCandidate(item.id)
            forcedTargets.insert(item.id)
            needsAnotherPass = true
        } catch {
            status = String(localized: "Unable to save this match. Try again.")
        }
    }

    func reject(_ item: ReviewItem, removeDownloads: Bool = false) async {
        guard !isRunning, allowsChanges else { return }
        let candidate = removeDownloads ? nil : item.candidate
        let provider = candidate?.source ?? ["TheAudioDB", "MusicBrainz", "Apple Music"].first { item.target.providerIDs[$0] != nil } ?? "TheAudioDB"
        guard let id = candidate?.providerIDs[provider] ?? item.target.providerIDs[provider] else { return }
        isRunning = true
        defer { finishReviewChange() }
        do {
            try await dataActor.rejectMetadataEnrichment(item.target, provider: provider, id: id, removeDownloads: removeDownloads)
            candidates[item.id] = nil
            await client.clearReviewCandidate(item.id)
            didChangeLibrary()
            revision &+= 1
            await refreshReviewItems()
        } catch {
            status = String(localized: "Unable to remove downloaded details. Try again.")
        }
    }

    private func finishReviewChange() {
        isRunning = false
        if needsAnotherPass {
            needsAnotherPass = false
            requestRun()
        }
    }

    private func run() async {
        let logger = Log.logger(.dataMetadataExtraction)
        var attempted = 0
        var matched = 0
        var updated = 0
        var imagesDownloaded = 0
        var imageFailures = 0
        var failures = 0
        var outcome = "completed"
        var phase = "library"
        var needsReview = false
        var unavailable: [Provider: any Error] = [:]
        defer {
            let result = Task.isCancelled ? "cancelled" : outcome
            logger.info(
                """
                Metadata enrichment finished: outcome=\(result, privacy: .public) \
                attempted=\(attempted, privacy: .public) matched=\(matched, privacy: .public) \
                updated=\(updated, privacy: .public) images_downloaded=\(imagesDownloaded, privacy: .public) \
                image_failures=\(imageFailures, privacy: .public) errors=\(failures, privacy: .public)
                """
            )
            task = nil
            isRunning = false
            if needsAnotherPass {
                needsAnotherPass = false
                requestRun()
            }
        }
        pendingCheckpoints = [:]
        lastCheckpointFlush = .now
        do {
            await client.setCheckpointScope(checkpointScope)
            // Check explicit requests first. Then refresh album identities before the artist pass.
            let priority = forcedTargets
            for kind in [MetadataEnrichmentTarget.Kind.album, .artist] {
                let targets = try await dataActor.metadataEnrichmentTargets()
                let due = await client.pendingTargets(targets, force: priority)
                var pending = due.filter { $0.kind == kind && !priority.contains($0.cacheKey) }
                if kind == .album, !priority.isEmpty {
                    pending.insert(contentsOf: due.filter { priority.contains($0.cacheKey) }, at: 0)
                }
                for original in pending {
                    try Task.checkCancellation()
                    var target = original
                    forcedTargets.remove(target.cacheKey)
                    attempted += 1
                    phase = "lookup"
                    let (results, providerRetry) = try await lookup(target, unavailable: &unavailable)
                    try Task.checkCancellation()
                    do {
                        if results.isEmpty, providerRetry != nil {
                            try await retainSuggestion(for: target)
                        } else {
                            candidates[target.cacheKey] = nil
                        }
                        var retryIn: TimeInterval = providerRetry ?? (results.isEmpty ? 24 * 60 * 60 : 7 * 24 * 60 * 60)
                        if providerRetry != nil { failures += 1 }
                        for result in results {
                            try Task.checkCancellation()
                            guard enabled, active else { throw CancellationError() }
                            if result.artworkFailed || result.tracksFailed {
                                retryIn = min(retryIn, max(60 * 60, result.retryAfter ?? 0))
                            }
                            if result.requiresConfirmation {
                                candidates[target.cacheKey] = result
                                retryIn = min(retryIn, 24 * 60 * 60)
                                continue
                            }
                            candidates[target.cacheKey] = nil
                            matched += 1
                            if result.artwork != nil { imagesDownloaded += 1 }
                            if result.artworkFailed { imageFailures += 1 }
                            if result.tracksFailed { failures += 1 }
                            phase = "save"
                            if try await dataActor.applyMetadataEnrichment(result, to: target) {
                                updated += 1
                                didChangeLibrary()
                                revision &+= 1
                                target.year = target.year ?? result.record.integer("intYearReleased")
                                target.providerIDs.merge(result.providerIDs) { _, new in new }
                            }
                        }
                        try Task.checkCancellation()
                        if candidates[target.cacheKey] != nil { needsReview = true }
                        try await recordFinishedLookup(target, retryIn: retryIn)
                    } catch {
                        try Task.checkCancellation()
                        if error is CancellationError { throw error }
                        failures += 1
                        AudioDBClient.logFailure(error, phase: phase)
                        try await recordFinishedLookup(target, retryIn: 60 * 60)
                    }
                }
                try await flushCheckpoints()
            }
            try Task.checkCancellation()
            let hadFailures = failures > 0 || imageFailures > 0
            outcome = hadFailures ? "partial" : "completed"
            status = hadFailures
                ? String(localized: "Some details are unavailable. Fonic will try again later.")
                : needsReview ? String(localized: "Some matches need review. Existing details were kept.")
                : String(localized: "Finished checking the library.")
        } catch {
            // Keep what this run finished, so the next activation continues
            // where it stopped instead of repeating every lookup.
            await flushCheckpointsAfterStop()
            if Task.isCancelled || error is CancellationError {
                outcome = "cancelled"
                return
            }
            outcome = "paused"
            failures += 1
            AudioDBClient.logFailure(error, phase: phase)
            needsAnotherPass = false
            if case AudioDBClient.Failure.throttled = error {
                status = String(localized: "Updates paused. Artwork services are limiting requests. Try again later.")
            } else if let error = error as? URLError, error.networkUnavailableReason == .constrained {
                status = String(localized: "Updates paused by Low Data Mode. Reopen Fonic on an unrestricted connection.")
            } else if error is URLError {
                status = String(localized: "Updates paused. Check your connection and reopen Fonic to retry.")
            } else {
                status = String(localized: "Updates paused. Fonic will retry when next opened.")
            }
            Log.logger(.dataMetadataExtraction).notice("Automatic metadata update paused")
        }
        await refreshReviewItems()
    }

    func needsCheckpointCarry() async -> Bool {
        guard enabled else { return false }
        return await client.hasCheckpoints()
    }

    func carryCheckpoints(from previous: [MetadataEnrichmentTarget], to current: [MetadataEnrichmentTarget]) async {
        await client.carryCheckpoints(from: previous, to: current)
    }

    private var checkpointScope: String {
        "audiodb-v2|mb=\(musicBrainzEnabled)|apple=\(musicKitEnabled)"
    }

    /// An incomplete search cannot invalidate a suggestion from a previous run.
    private func retainSuggestion(for target: MetadataEnrichmentTarget) async throws {
        let stored = await client.reviewCandidates(for: [target])
        try Task.checkCancellation()
        candidates[target.cacheKey] = stored[target.cacheKey]?.result
    }

    private func noteFinishedLookup(_ target: MetadataEnrichmentTarget, retryIn: TimeInterval) {
        let retryIn = min(pendingCheckpoints[target.cacheKey]?.retryIn ?? retryIn, retryIn)
        pendingCheckpoints[target.cacheKey] = (retryIn, candidates[target.cacheKey].map(ReviewCandidate.init))
    }

    /// Records a finished lookup and writes checkpoints in batches, so an
    /// interruption loses little work and the file is not rewritten per target.
    private func recordFinishedLookup(_ target: MetadataEnrichmentTarget, retryIn: TimeInterval) async throws {
        noteFinishedLookup(target, retryIn: retryIn)
        let isDue = pendingCheckpoints.count >= Self.checkpointFlushCount ||
            lastCheckpointFlush.duration(to: .now) >= Self.checkpointFlushInterval
        guard isDue else { return }
        try await flushCheckpoints()
    }

    /// Checkpoints use each target's post-save signature, so filling a year or
    /// image does not make the target look changed and cause an immediate repeat.
    private func flushCheckpoints() async throws {
        guard !pendingCheckpoints.isEmpty else { return }
        let refreshed = try await dataActor.metadataEnrichmentTargets()
        await writeCheckpoints(for: refreshed)
    }

    /// The stopped run's task is cancelled, so the library read that gives each
    /// finished target its current signature runs in its own short task.
    private func flushCheckpointsAfterStop() async {
        guard !pendingCheckpoints.isEmpty else { return }
        let dataActor = dataActor
        let refreshed = await Task { try? await dataActor.metadataEnrichmentTargets() }.value
        guard let refreshed else {
            pendingCheckpoints = [:]
            return
        }
        await writeCheckpoints(for: refreshed)
    }

    private func writeCheckpoints(for refreshed: [MetadataEnrichmentTarget]) async {
        let pending = pendingCheckpoints
        pendingCheckpoints = [:]
        lastCheckpointFlush = .now
        let attempts = refreshed.compactMap { target in
            pending[target.cacheKey].map {
                LookupCheckpoint(target: target, retryIn: $0.retryIn, reviewCandidate: $0.candidate)
            }
        }
        await client.recordAttempts(attempts)
    }

    private enum Provider: String {
        case musicBrainz = "musicbrainz"
        case audioDB = "audiodb"
        case apple = "apple_catalog"
    }

    private func lookup(
        _ target: MetadataEnrichmentTarget,
        unavailable: inout [Provider: any Error]
    ) async throws -> (results: [MetadataEnrichmentResult], retryIn: TimeInterval?) {
        var results: [MetadataEnrichmentResult] = []
        var audioTarget = target
        var itemFailed = false

        func recordFailure(_ error: any Error, from provider: Provider) throws {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            AudioDBClient.logFailure(error, phase: provider.rawValue)
            if provider == .apple { musicKitStatus = MusicKitClient.connectionMessage(error) }
            switch error {
            case is URLError, is MusicTokenRequestError, is MusicKitClient.Failure, AudioDBClient.Failure.throttled:
                unavailable[provider] = error
            case let AudioDBClient.Failure.http(code) where [401, 403, 429].contains(code) || code >= 500:
                unavailable[provider] = error
            case let failure as MusicDataRequest.Error where [401, 403, 429].contains(failure.status) || failure.status >= 500:
                unavailable[provider] = error
            default:
                itemFailed = true
            }
        }

        let canUseMusicBrainz = musicBrainzEnabled && (target.kind == .album || MusicBrainzClient.artistID(for: target) != nil)
        let canUseApple = musicKitEnabled && MusicKitClient.canFetch(target)
        if canUseMusicBrainz, unavailable[.musicBrainz] == nil {
            do {
                if let result = try await musicBrainz.fetch(target) {
                    results.append(result)
                    audioTarget.providerIDs.merge(result.providerIDs) { _, new in new }
                    if result.artwork != nil { audioTarget.needsArtwork = false }
                }
            } catch {
                try recordFailure(error, from: .musicBrainz)
            }
        }
        if unavailable[.audioDB] == nil {
            do {
                if let result = try await client.fetch(audioTarget) {
                    let rejected = result.providerIDs[result.source].map { target.rejectedIDs.contains(result.source + ":" + $0) } ?? false
                    if !rejected { results.append(result) }
                }
            } catch {
                try recordFailure(error, from: .audioDB)
            }
        }
        if canUseApple, unavailable[.apple] == nil {
            var appleTarget = target
            if results.contains(where: { !$0.requiresConfirmation && $0.artwork != nil }) { appleTarget.needsArtwork = false }
            do {
                let result = try await musicKit.fetch(appleTarget)
                try Task.checkCancellation()
                if let result { results.append(result) }
                let verified = String(localized: "Apple Music catalog connection verified.")
                if result?.tracksFailed != true, !isConnectingMusicKit, musicKitStatus != verified {
                    musicKitStatus = verified
                }
            } catch {
                try recordFailure(error, from: .apple)
            }
        }
        // A skipped artist or an empty search says nothing about the next target.
        let failures = [unavailable[.audioDB], canUseMusicBrainz ? unavailable[.musicBrainz] : nil,
                        canUseApple ? unavailable[.apple] : nil].compactMap { $0 }
        guard itemFailed || !failures.isEmpty else { return (results, nil) }
        let delays = failures.compactMap { error -> TimeInterval? in
            if case let AudioDBClient.Failure.throttled(delay) = error { return delay }
            return nil
        }
        if let error = unavailable[.audioDB], !musicBrainzEnabled || unavailable[.musicBrainz] != nil,
           !musicKitEnabled || unavailable[.apple] != nil {
            // Leave transient failures due on activation. If all sources are throttled,
            // resume when the first one can answer again.
            if delays.count == failures.count, let delay = delays.min() {
                try await retainSuggestion(for: target)
                noteFinishedLookup(target, retryIn: delay)
            }
            throw error
        }
        return (results, delays.max() ?? 60 * 60)
    }
}
