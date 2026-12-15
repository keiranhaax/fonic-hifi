// Fonic HiFi/Core/Audio/Analytics/ListeningSessionService.swift
import Combine
import Foundation
import OSLog

/// Protocol for session recording (enables testing with mock)
public protocol ListeningSessionRecording: Sendable {
    func recordListeningSession(
        trackId: UUID,
        startedAt: Date,
        durationListened: TimeInterval,
        trackDuration: TimeInterval,
        completionPercentage: Double,
        wasSkipped: Bool,
        wasCompleted: Bool
    ) async throws

    func incrementPlayCount(for trackId: UUID) async throws
}

/// Tracks listening sessions and persists them via TrackDataActor
@MainActor
public final class ListeningSessionService {
    // MARK: - Dependencies

    private let dataActor: ListeningSessionRecording
    private let logger = Log.logger(.audioAnalytics)

    // MARK: - Active Session State

    /// Currently active listening session
    public private(set) var activeSession: ActiveSession?

    /// Minimum completion percentage to count as a "play"
    private let playCountThreshold: Double

    /// Minimum seconds to record a session at all
    private let minimumSessionDuration: TimeInterval

    private let now: () -> Date
    private let resumeDefaults: UserDefaults?
    nonisolated private static let positionsKey = "audio.continueListeningPositions"

    /// A position belongs only to the session that produced it. Listening
    /// duration excludes seeks and cannot be used as a playback cursor.
    struct ResumePoint: Codable {
        let trackID: UUID
        let startedAt: Date
        let position: TimeInterval

        static func load(from defaults: UserDefaults) -> [Self] {
            guard let data = defaults.data(forKey: ListeningSessionService.positionsKey) else { return [] }
            return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
        }
    }
    private var sessionGeneration: UInt = 0

    /// Reads the playback rate when a listening segment starts. Listened
    /// time is media time, so a full listen at 2x counts as a full listen.
    private var playbackRate: @MainActor () -> Double = { 1 }
    private var playbackRateSubscription: AnyCancellable?

    // MARK: - Types

    public struct ActiveSession {
        let trackId: UUID
        let startedAt: Date
        let trackDuration: TimeInterval
        /// Media time listened, accrued at each segment's playback rate.
        fileprivate var durationListened: TimeInterval
        fileprivate var resumedAt: Date?
        /// Playback rate of the running listening segment.
        fileprivate var segmentRate: Double
        fileprivate var position: TimeInterval?
    }

    // MARK: - Initialization

    public init(dataActor: ListeningSessionRecording) {
        self.dataActor = dataActor
        playCountThreshold = 0.5
        minimumSessionDuration = 10
        now = Date.init
        resumeDefaults = .standard
    }

    init(
        dataActor: ListeningSessionRecording,
        playCountThreshold: Double = 0.5,
        minimumSessionDuration: TimeInterval = 10,
        now: @escaping () -> Date,
        resumeDefaults: UserDefaults? = nil
    ) {
        self.dataActor = dataActor
        self.playCountThreshold = playCountThreshold
        self.minimumSessionDuration = minimumSessionDuration
        self.now = now
        self.resumeDefaults = resumeDefaults
    }

    /// Accrues listened time at the playback rate. `rate` is read whenever
    /// a listening segment starts; each value from `changes` closes the
    /// running segment at the old rate and continues at the new one.
    func observePlaybackRate(
        _ rate: @escaping @MainActor () -> Double,
        changes: AnyPublisher<Double, Never>
    ) {
        playbackRate = rate
        playbackRateSubscription = changes.sink { [weak self] newRate in
            self?.playbackRateDidChange(to: newRate)
        }
    }

    // MARK: - Session Lifecycle

    /// Start tracking a new listening session
    /// - Parameters:
    ///   - trackId: UUID of the track being played
    ///   - duration: Total duration of the track in seconds
    public func startSession(trackId: UUID, duration: TimeInterval) async {
        sessionGeneration &+= 1
        let generation = sessionGeneration

        if let previousSession = takeActiveSession() {
            await persist(
                previousSession,
                wasSkipped: true,
                wasCompleted: false
            )
        }

        guard generation == sessionGeneration else { return }
        let startedAt = now()
        activeSession = ActiveSession(
            trackId: trackId,
            startedAt: startedAt,
            trackDuration: duration,
            durationListened: 0,
            resumedAt: startedAt,
            segmentRate: currentPlaybackRate()
        )

        logger.debug("Started listening session")
    }

    func recordPosition(_ position: TimeInterval, for trackID: UUID) {
        guard activeSession?.trackId == trackID, position.isFinite, position >= 0 else { return }
        activeSession?.position = position
    }

    /// Accrue listening time and suspend tracking while playback is paused.
    public func pauseSession() {
        guard var session = activeSession else { return }
        accrueListeningTime(in: &session)
        session.resumedAt = nil
        activeSession = session
    }

    /// Resume time accounting without changing the playback position.
    public func resumeSession() {
        guard var session = activeSession, session.resumedAt == nil else { return }
        session.resumedAt = now()
        session.segmentRate = currentPlaybackRate()
        activeSession = session
    }

    /// Seeking changes position, not actual time listened, so it must not accrue skipped media.
    public func recordSeek() {
        guard var session = activeSession else { return }
        let wasPlaying = session.resumedAt != nil
        accrueListeningTime(in: &session)
        session.resumedAt = wasPlaying ? now() : nil
        activeSession = session
    }

    /// End the current listening session and persist it
    /// - Parameters:
    ///   - wasSkipped: Whether user manually skipped
    ///   - wasCompleted: Whether track played to natural completion
    public func endSession(
        wasSkipped: Bool,
        wasCompleted: Bool
    ) async {
        guard let persistenceTask = endSessionInBackground(
            wasSkipped: wasSkipped,
            wasCompleted: wasCompleted
        ) else { return }
        await persistenceTask.value
    }

    /// Ends the active session synchronously from the facade's point of view,
    /// then persists it without delaying the next playback transition.
    @discardableResult
    func endSessionInBackground(
        wasSkipped: Bool,
        wasCompleted: Bool
    ) -> Task<Void, Never>? {
        sessionGeneration &+= 1
        guard let session = takeActiveSession() else {
            logger.debug("No active session to end")
            return nil
        }

        return Task { @MainActor in
            await persist(
                session,
                wasSkipped: wasSkipped,
                wasCompleted: wasCompleted
            )
        }
    }

    private func persist(
        _ activeSession: ActiveSession,
        wasSkipped: Bool,
        wasCompleted: Bool
    ) async {
        var session = activeSession
        accrueListeningTime(in: &session)
        let durationListened = session.trackDuration > 0
            ? min(session.durationListened, session.trackDuration)
            : session.durationListened
        let completionPercentage = session.trackDuration > 0
            ? min(1.0, durationListened / session.trackDuration)
            : 0.0

        // Only record sessions that lasted at least the minimum duration. A
        // track that played to its end needs only the play-count share of its
        // length when that is shorter, so a track at or below the minimum
        // still counts although measured time falls a little short of its
        // length. A long track reached by seeking to its end still needs the
        // minimum.
        let requiredDuration = wasCompleted && session.trackDuration > 0
            ? min(minimumSessionDuration, session.trackDuration * playCountThreshold)
            : minimumSessionDuration
        guard durationListened >= requiredDuration else {
            logger.debug("Session too short to record: \(durationListened, privacy: .private)s")
            return
        }

        do {
            // Record the session
            try await dataActor.recordListeningSession(
                trackId: session.trackId,
                startedAt: session.startedAt,
                durationListened: durationListened,
                trackDuration: session.trackDuration,
                completionPercentage: completionPercentage,
                wasSkipped: wasSkipped,
                wasCompleted: wasCompleted
            )

            saveResumePoint(for: session, completed: wasCompleted)

            // Increment play count if user listened to enough of the track
            if completionPercentage >= playCountThreshold || wasCompleted {
                try await dataActor.incrementPlayCount(for: session.trackId)
                logger.debug("Incremented play count after listening session")
            }

            let completionPercent = Int(completionPercentage * 100)
            logger.info("Recorded session: \(completionPercent, privacy: .private)% of track, skipped=\(wasSkipped, privacy: .private), completed=\(wasCompleted, privacy: .private)")
        } catch {
            logger.error("Failed to record listening session: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func saveResumePoint(for session: ActiveSession, completed: Bool) {
        guard let resumeDefaults else { return }
        var points = ResumePoint.load(from: resumeDefaults)
        guard !points.contains(where: { $0.trackID == session.trackId && $0.startedAt > session.startedAt }) else { return }
        points.removeAll { $0.trackID == session.trackId }
        if !completed, let position = session.position, position > 0, position < session.trackDuration {
            points.append(ResumePoint(trackID: session.trackId, startedAt: session.startedAt, position: position))
        }
        points.sort { $0.startedAt > $1.startedAt }
        if let data = try? JSONEncoder().encode(Array(points.prefix(50))) {
            resumeDefaults.set(data, forKey: Self.positionsKey)
        }
    }

    /// Cancel the current session without recording
    public func cancelSession() {
        if activeSession != nil {
            sessionGeneration &+= 1
            logger.debug("Cancelled listening session")
            activeSession = nil
        }
    }

    private func takeActiveSession() -> ActiveSession? {
        let session = activeSession
        activeSession = nil
        return session
    }

    private func accrueListeningTime(in session: inout ActiveSession) {
        guard let resumedAt = session.resumedAt else { return }
        let timestamp = now()
        session.durationListened += max(0, timestamp.timeIntervalSince(resumedAt)) * session.segmentRate
        session.resumedAt = timestamp
    }

    private func playbackRateDidChange(to rate: Double) {
        guard var session = activeSession else { return }
        accrueListeningTime(in: &session)
        session.segmentRate = Self.validRate(rate)
        activeSession = session
    }

    private func currentPlaybackRate() -> Double {
        Self.validRate(playbackRate())
    }

    private static func validRate(_ rate: Double) -> Double {
        rate.isFinite && rate > 0 ? rate : 1
    }
}
