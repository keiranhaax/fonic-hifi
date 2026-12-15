// Fonic HiFiTests/ListeningSessionServiceTests.swift
import Combine
import Foundation
import Testing

@testable import Fonic_HiFi

@Suite("ListeningSessionService Tests")
struct ListeningSessionServiceTests {
    @Test("Resume uses media position after a seek and ignores other tracks")
    @MainActor
    func resumeAfterSeek() async throws {
        let suite = "ResumeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let actor = MockTrackDataActor()
        var now = Date(timeIntervalSince1970: 2_000)
        let service = ListeningSessionService(dataActor: actor, now: { now }, resumeDefaults: defaults)
        let id = UUID()
        await service.startSession(trackId: id, duration: 120)
        now.addTimeInterval(20)
        service.recordSeek()
        service.recordPosition(72, for: id)
        service.recordPosition(5, for: UUID())
        await service.endSession(wasSkipped: true, wasCompleted: false)
        #expect(actor.recordedSessions.first?.durationListened == 20)
        #expect(ListeningSessionService.ResumePoint.load(from: defaults).first?.position == 72)
        await service.startSession(trackId: id, duration: 120)
        now.addTimeInterval(48)
        await service.endSession(wasSkipped: false, wasCompleted: true)
        #expect(ListeningSessionService.ResumePoint.load(from: defaults).isEmpty)
    }

    @Test("Starts session on track play")
    @MainActor
    func testStartSession() async throws {
        let mockActor = MockTrackDataActor()
        let service = ListeningSessionService(dataActor: mockActor)

        let trackId = UUID()
        await service.startSession(trackId: trackId, duration: 240.0)

        #expect(service.activeSession != nil)
        #expect(service.activeSession?.trackId == trackId)
    }

    @Test("Records session on track complete")
    @MainActor
    func testCompleteSession() async throws {
        let mockActor = MockTrackDataActor()
        var now = Date(timeIntervalSince1970: 1_000)
        let service = makeService(mockActor: mockActor, now: { now })

        let trackId = UUID()
        await service.startSession(trackId: trackId, duration: 240.0)
        now.addTimeInterval(240)

        await service.endSession(
            wasSkipped: false,
            wasCompleted: true
        )

        #expect(service.activeSession == nil)
        #expect(mockActor.recordedSessions.count == 1)
        #expect(mockActor.recordedSessions.first?.wasCompleted == true)
        #expect(mockActor.incrementedTrackIds.contains(trackId))
    }

    @Test("Records skip with partial listen")
    @MainActor
    func testSkipSession() async throws {
        let mockActor = MockTrackDataActor()
        var now = Date(timeIntervalSince1970: 1_000)
        let service = makeService(mockActor: mockActor, now: { now })

        let trackId = UUID()
        await service.startSession(trackId: trackId, duration: 240.0)
        now.addTimeInterval(60)

        await service.endSession(
            wasSkipped: true,
            wasCompleted: false
        )

        #expect(mockActor.recordedSessions.first?.wasSkipped == true)
        #expect(mockActor.recordedSessions.first?.completionPercentage == 0.25)
        // Should NOT increment play count for skips under threshold
        #expect(mockActor.incrementedTrackIds.isEmpty)
    }

    @Test("Increments play count when over 50% listened")
    @MainActor
    func testPlayCountThreshold() async throws {
        let mockActor = MockTrackDataActor()
        var now = Date(timeIntervalSince1970: 1_000)
        let service = makeService(mockActor: mockActor, now: { now })

        let trackId = UUID()
        await service.startSession(trackId: trackId, duration: 200.0)
        now.addTimeInterval(120)

        // Listen to 60% of track
        await service.endSession(
            wasSkipped: true,
            wasCompleted: false
        )

        // Should increment because > 50%
        #expect(mockActor.incrementedTrackIds.contains(trackId))
    }

    @Test("Paused time and seek-skipped position are excluded from listened duration")
    @MainActor
    func pausedAndSeekedTimeAreExcluded() async throws {
        let mockActor = MockTrackDataActor()
        var now = Date(timeIntervalSince1970: 1_000)
        let service = makeService(mockActor: mockActor, now: { now })
        let trackId = UUID()

        await service.startSession(trackId: trackId, duration: 300)
        now.addTimeInterval(20)
        service.pauseSession()
        now.addTimeInterval(100)
        service.resumeSession()
        now.addTimeInterval(10)
        service.recordSeek()
        now.addTimeInterval(5)
        await service.endSession(wasSkipped: true, wasCompleted: false)

        let session = try #require(mockActor.recordedSessions.first)
        #expect(session.durationListened == 35)
        #expect(session.completionPercentage == 35.0 / 300.0)
    }

    @Test("An older transition cannot overwrite a newer active session")
    @MainActor
    func rapidTransitionsRetainNewestSession() async throws {
        let mockActor = MockTrackDataActor()
        mockActor.shouldBlockRecording = true
        var now = Date(timeIntervalSince1970: 1_000)
        let service = makeService(mockActor: mockActor, now: { now })
        let firstTrackID = UUID()
        let secondTrackID = UUID()
        let newestTrackID = UUID()

        await service.startSession(trackId: firstTrackID, duration: 300)
        now.addTimeInterval(12)

        let olderTransition = Task { @MainActor in
            await service.startSession(trackId: secondTrackID, duration: 300)
        }
        await mockActor.waitForRecordAttempt()
        await service.startSession(trackId: newestTrackID, duration: 300)
        mockActor.releaseBlockedRecording()
        await olderTransition.value

        #expect(service.activeSession?.trackId == newestTrackID)
        #expect(mockActor.recordedSessions.map(\.trackId) == [firstTrackID])
    }

    @Test("A track shorter than the minimum that plays to its end counts as played")
    @MainActor
    func completedShortTrackCounts() async throws {
        let mockActor = MockTrackDataActor()
        var now = Date(timeIntervalSince1970: 1_000)
        let service = makeService(mockActor: mockActor, now: { now })
        let trackId = UUID()

        await service.startSession(trackId: trackId, duration: 6)
        now.addTimeInterval(6)
        await service.endSession(wasSkipped: false, wasCompleted: true)

        let session = try #require(mockActor.recordedSessions.first)
        #expect(session.wasCompleted)
        #expect(session.completionPercentage == 1)
        #expect(mockActor.incrementedTrackIds.contains(trackId))
    }

    @Test("A completed track at the minimum length counts although measured slightly short")
    @MainActor
    func completedTrackAtTheMinimumCounts() async throws {
        let mockActor = MockTrackDataActor()
        var now = Date(timeIntervalSince1970: 1_000)
        let service = makeService(mockActor: mockActor, now: { now })
        let exactlyMinimum = UUID()
        let slightlyLonger = UUID()

        await service.startSession(trackId: exactlyMinimum, duration: 10)
        now.addTimeInterval(9.95)
        await service.endSession(wasSkipped: false, wasCompleted: true)
        await service.startSession(trackId: slightlyLonger, duration: 12)
        now.addTimeInterval(9.5)
        await service.endSession(wasSkipped: false, wasCompleted: true)

        #expect(mockActor.recordedSessions.map(\.trackId) == [exactlyMinimum, slightlyLonger])
        #expect(mockActor.incrementedTrackIds == [exactlyMinimum, slightlyLonger])
    }

    @Test("Short or seeked-through listens below the minimum are still not recorded")
    @MainActor
    func minimumStillAppliesToPartialListens() async {
        let mockActor = MockTrackDataActor()
        var now = Date(timeIntervalSince1970: 1_000)
        let service = makeService(mockActor: mockActor, now: { now })

        // A short track skipped before its end.
        await service.startSession(trackId: UUID(), duration: 6)
        now.addTimeInterval(3)
        await service.endSession(wasSkipped: true, wasCompleted: false)
        // A long track that reached its end after a seek to the last seconds.
        await service.startSession(trackId: UUID(), duration: 240)
        now.addTimeInterval(2)
        await service.endSession(wasSkipped: false, wasCompleted: true)

        #expect(mockActor.recordedSessions.isEmpty)
        #expect(mockActor.incrementedTrackIds.isEmpty)
    }

    @Test("Listened time follows the playback rate, including a change mid-track")
    @MainActor
    func listenedTimeFollowsPlaybackRate() async throws {
        let mockActor = MockTrackDataActor()
        var now = Date(timeIntervalSince1970: 1_000)
        var rate = 2.0
        let rateChanges = PassthroughSubject<Double, Never>()
        let service = makeService(mockActor: mockActor, now: { now })
        service.observePlaybackRate({ rate }, changes: rateChanges.eraseToAnyPublisher())

        // A full listen at 2x takes half the track's duration.
        let fastTrack = UUID()
        await service.startSession(trackId: fastTrack, duration: 240)
        now.addTimeInterval(120)
        await service.endSession(wasSkipped: false, wasCompleted: true)

        let fast = try #require(mockActor.recordedSessions.first)
        #expect(fast.durationListened == 240)
        #expect(fast.completionPercentage == 1)

        // 60 s at 1x, then 60 s at 2x: 180 s of a 300 s track.
        rate = 1
        await service.startSession(trackId: UUID(), duration: 300)
        now.addTimeInterval(60)
        rate = 2
        rateChanges.send(2)
        now.addTimeInterval(60)
        await service.endSession(wasSkipped: true, wasCompleted: false)

        let changed = try #require(mockActor.recordedSessions.last)
        #expect(changed.durationListened == 180)
        #expect(changed.completionPercentage == 0.6)
    }

    @Test("Session tracking follows the facade's playback rate")
    @MainActor
    func facadeFeedsPlaybackRateToSessions() async throws {
        let suiteName = "ListeningSessionServiceTests.rate.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(notificationCenter: NotificationCenter()),
            queueManager: AudioQueueManager(queueStateSuiteName: suiteName),
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )
        let mockActor = MockTrackDataActor()
        var now = Date(timeIntervalSince1970: 1_000)
        let service = makeService(mockActor: mockActor, now: { now })
        facade.configureSessionTracking(service: service)

        await facade.updatePlaybackRate(2)
        await service.startSession(trackId: UUID(), duration: 200)
        now.addTimeInterval(50)
        await facade.updatePlaybackRate(1)
        now.addTimeInterval(50)
        await service.endSession(wasSkipped: true, wasCompleted: false)

        let session = try #require(mockActor.recordedSessions.first)
        #expect(session.durationListened == 150)
        await facade.shutdown()
    }

    @MainActor
    private func makeService(
        mockActor: MockTrackDataActor,
        now: @escaping () -> Date
    ) -> ListeningSessionService {
        ListeningSessionService(
            dataActor: mockActor,
            minimumSessionDuration: 10,
            now: now
        )
    }
}

// Mock for testing
@MainActor
final class MockTrackDataActor: ListeningSessionRecording {
    typealias RecordedSession = (
        trackId: UUID,
        durationListened: TimeInterval,
        wasSkipped: Bool,
        wasCompleted: Bool,
        completionPercentage: Double
    )

    var recordedSessions: [RecordedSession] = []
    var incrementedTrackIds: Set<UUID> = []
    var shouldBlockRecording = false
    private var didAttemptRecord = false
    private var recordAttemptContinuation: CheckedContinuation<Void, Never>?
    private var recordReleaseContinuation: CheckedContinuation<Void, Never>?

    func recordListeningSession(
        trackId: UUID,
        startedAt: Date,
        durationListened: TimeInterval,
        trackDuration: TimeInterval,
        completionPercentage: Double,
        wasSkipped: Bool,
        wasCompleted: Bool
    ) async throws {
        didAttemptRecord = true
        recordAttemptContinuation?.resume()
        recordAttemptContinuation = nil

        if shouldBlockRecording {
            await withCheckedContinuation { continuation in
                recordReleaseContinuation = continuation
            }
        }

        recordedSessions.append(
            (trackId, durationListened, wasSkipped, wasCompleted, completionPercentage)
        )
    }

    func incrementPlayCount(for trackId: UUID) async throws {
        incrementedTrackIds.insert(trackId)
    }

    func waitForRecordAttempt() async {
        guard !didAttemptRecord else { return }
        await withCheckedContinuation { continuation in
            recordAttemptContinuation = continuation
        }
    }

    func releaseBlockedRecording() {
        shouldBlockRecording = false
        recordReleaseContinuation?.resume()
        recordReleaseContinuation = nil
    }
}
