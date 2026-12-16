import Combine
import Foundation
@testable import Fonic_HiFi
import SwiftData
import Synchronization
import XCTest

/// Property tests for the progress and listening-session clusters: the scrubber and clock
/// maths (P-PRG-*) and the listening sessions behind Continue Listening (P-SES-*).
@MainActor
final class PlaybackProgressPropertyTests: XCTestCase {
    // MARK: - Shared generators

    private static let invalidTimes: [Double] = [
        .nan, .infinity, -.infinity, -1, -0.001, .greatestFiniteMagnitude, Double(Int.max),
    ]

    /// Three in four times are valid, half of those on or next to a boundary of the scrubber
    /// maths (zero, the 0.1 s end margin, a minute).
    private static func time(using generator: inout QueueSeededRandomNumberGenerator) -> TimeInterval {
        if Int.random(in: 0 ..< 4, using: &generator) == 0 {
            return invalidTimes.pick(using: &generator)
        }
        if Bool.random(using: &generator) {
            return Double.random(in: 0 ... 600, using: &generator)
        }
        return [0, 0.05, 0.1, 0.1000001, 0.15, 1, 59.999, 60, 3_600].pick(using: &generator)
    }

    // MARK: - P-PRG-01 scrubber

    /// The parts of a playback state, kept apart from the state itself: a state describes itself
    /// through integer conversions that trap on NaN, and the property helper describes every input.
    private struct StateSpec {
        var kind: Int
        var current: TimeInterval
        var duration: TimeInterval
        var target: TimeInterval
        var progress: Double
        var lastKnown: TimeInterval?

        func makeState() -> PlaybackState {
            switch kind {
            case 0: .playing(currentTime: current, duration: duration)
            case 1: .paused(currentTime: current, duration: duration)
            case 2: .seeking(targetTime: target, currentTime: current)
            case 3: .loading(progress: progress)
            case 4: .buffering(progress: progress, currentTime: current)
            case 5: .idle
            case 6: .stopped
            default: .error(.playbackFailed(reason: "property"), lastKnownTime: lastKnown)
            }
        }
    }

    private struct ProgressInput {
        var spec: StateSpec
        var trackDuration: TimeInterval
        var resumePosition: TimeInterval?
        var progresses: [Double]
    }

    private static func progressInput(using generator: inout QueueSeededRandomNumberGenerator) -> ProgressInput {
        let current = time(using: &generator)
        let duration = time(using: &generator)
        // Playing, paused, seeking, loading and buffering take 15% each, the three states with
        // no track 8% each.
        let kind = switch Int.random(in: 0 ..< 100, using: &generator) {
        case 0 ..< 15: 0
        case 15 ..< 30: 1
        case 30 ..< 45: 2
        case 45 ..< 60: 3
        case 60 ..< 75: 4
        case 75 ..< 83: 5
        case 83 ..< 92: 6
        default: 7
        }
        let spec = StateSpec(
            kind: kind,
            current: current,
            duration: duration,
            target: time(using: &generator),
            progress: Double.random(in: 0 ... 1, using: &generator),
            lastKnown: [nil, current].pick(using: &generator)
        )
        let progressChoices: [Double] = [
            Double.random(in: 0 ... 1, using: &generator), 0, 1, 1.5, -0.5, 0.5, 0.999_999, .nan, .infinity, -.infinity,
        ]
        return ProgressInput(
            spec: spec,
            trackDuration: duration,
            resumePosition: Bool.random(using: &generator) ? time(using: &generator) : nil,
            progresses: (0 ..< 6).map { _ in progressChoices.pick(using: &generator) }
        )
    }

    private static func sane(_ time: TimeInterval) -> TimeInterval {
        time.isFinite && time >= 0 && time < 9.2e18 ? time : 0
    }

    /// P-PRG-01: the scrubber is disabled only when nothing is loaded; a loading or buffering
    /// track keeps the bar but defers the seek; a release seeks only while playing, paused or
    /// already seeking; and a seek target always stays inside [0, duration - 0.1] and never
    /// decreases as the release point moves right. The two kinds of seek never apply together.
    func testScrubberIsEnabledForLoadedTracksAndSeekTargetsStayInsideTheTrack() async {
        let rates = PropertyHitRates(
            ["commitsSeek", "defersSeek", "invalidDuration", "releasedAtTheEnd", "shortTrack"],
            minimumShare: 0.2,
            relaxed: ["defersSeek": 0.15, "shortTrack": 0.03]
        )
        await forAll({ generator in Self.progressInput(using: &generator) }, { input in
            let state = input.spec.makeState()
            let presentation = PlaybackProgressPresentation(
                state: state,
                trackDuration: input.trackDuration,
                resumePosition: input.resumePosition
            )
            let reported: TimeInterval? = switch state {
            case let .playing(_, duration), let .paused(_, duration): duration
            default: nil
            }
            let total = Self.sane(reported ?? input.trackDuration)
            let hasTrack: Bool = switch state {
            case .idle, .stopped, .error: false
            default: true
            }
            let isSeekable: Bool = switch state {
            case .playing, .paused, .seeking: true
            default: false
            }
            rates.beginCase()
            rates.hit("commitsSeek", when: isSeekable && total > 0)
            rates.hit("defersSeek", when: hasTrack && !isSeekable && total > 0)
            rates.hit("invalidDuration", when: total == 0)
            rates.hit("shortTrack", when: total > 0 && total <= 0.1)

            try require(presentation.total == total, "total \(presentation.total) for a duration of \(String(describing: reported ?? input.trackDuration))")
            try require(presentation.canScrub == (hasTrack && total > 0), "canScrub \(presentation.canScrub) for state kind \(input.spec.kind)")
            try require(
                presentation.canCommitSeek == (isSeekable && total > 0),
                "canCommitSeek \(presentation.canCommitSeek) for state kind \(input.spec.kind)"
            )
            try require(presentation.elapsed.isFinite && presentation.elapsed >= 0, "elapsed \(presentation.elapsed) is not a time")
            try require((0 ... 1).contains(presentation.progress), "progress \(presentation.progress) is outside 0 ... 1")
            switch state {
            case let .playing(current, _), let .paused(current, _):
                try require(presentation.elapsed == Self.sane(current), "elapsed \(presentation.elapsed) for a position of \(current)")
            case let .seeking(target, _) where target.isFinite:
                try require(presentation.elapsed == Self.sane(target), "a seeking bar shows \(presentation.elapsed), not its target \(target)")
            case .idle:
                if let resume = input.resumePosition {
                    try require(presentation.elapsed == Self.sane(resume), "a restored track shows \(presentation.elapsed), not its saved position \(resume)")
                }
            default:
                break
            }

            let ceiling = max(0, total - PlaybackProgressPresentation.endMargin)
            var releasedAtTheEnd = false
            var targets: [(progress: Double, target: TimeInterval)] = []
            for progress in input.progresses {
                let seek = presentation.seekTarget(forProgress: progress)
                let deferred = presentation.deferredSeekTarget(forProgress: progress)
                try require(seek == nil || deferred == nil, "both a seek and a deferred seek for \(progress)")
                if progress.isFinite, total > 0, progress >= 1, isSeekable { releasedAtTheEnd = true }
                let expected = progress.isFinite ? min(min(1, max(0, progress)) * total, ceiling) : nil
                try require(
                    seek == (isSeekable && total > 0 ? expected : nil),
                    "seek target \(String(describing: seek)) for \(progress) on a \(total) s track, expected \(String(describing: expected))"
                )
                try require(
                    deferred == (hasTrack && !isSeekable && total > 0 ? expected : nil),
                    "deferred target \(String(describing: deferred)) for \(progress) in state kind \(input.spec.kind)"
                )
                if let value = seek ?? deferred {
                    try require(value >= 0 && value <= ceiling, "target \(value) is outside [0, \(ceiling)]")
                    if progress.isFinite { targets.append((progress, value)) }
                }
            }
            rates.hit("releasedAtTheEnd", when: releasedAtTheEnd)
            let ordered = targets.sorted { $0.progress < $1.progress }
            for (left, right) in zip(ordered, ordered.dropFirst()) {
                try require(left.target <= right.target, "moving the release right from \(left.progress) to \(right.progress) moved the target left")
            }
        })
        rates.assertReached()
    }

    // MARK: - P-PRG-02 totality

    private static func clockTime(using generator: inout QueueSeededRandomNumberGenerator) -> TimeInterval {
        switch Int.random(in: 0 ..< 10, using: &generator) {
        case 0 ..< 4:
            return invalidTimes.pick(using: &generator)
        case 4 ..< 6:
            let minutes = Double(Int.random(in: 0 ... 5_000, using: &generator))
            return minutes * 60 + [-0.001, 0, 0.5, 0.999].pick(using: &generator)
        case 6:
            return [1e12, 1e17, 9.0e18].pick(using: &generator)
        default:
            return Double.random(in: 0 ... 100_000, using: &generator)
        }
    }

    /// P-PRG-02: clock formatting and the seek maths are total. Any Double, including NaN,
    /// the infinities, negatives and values beyond Int64, gives a minutes:seconds string with
    /// seconds below 60 that counts whole seconds rounded down, or 0:00 for a time that is
    /// not a position; an invalid duration or release point never enables a seek.
    func testClockFormattingAndSeekMathAreTotalOverAnyDouble() async {
        let rates = PropertyHitRates(
            ["invalidTime", "minuteBoundary", "veryLongTime"],
            minimumShare: 0.3,
            relaxed: ["minuteBoundary": 0.1, "veryLongTime": 0.05]
        )
        await forAll({ generator in Self.clockTime(using: &generator) }, { time in
            rates.beginCase()
            let isPosition = time.isFinite && time >= 0 && time < 9.2e18
            rates.hit("invalidTime", when: !isPosition)
            let secondsPastTheMinute = time.truncatingRemainder(dividingBy: 60)
            rates.hit("minuteBoundary", when: isPosition && (secondsPastTheMinute < 0.01 || secondsPastTheMinute > 59.9))
            rates.hit("veryLongTime", when: isPosition && time >= 1e12)

            let clock = LocalizedFormatters.playbackClock(time)
            let parts = clock.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let minutes = Int64(parts[0]), let seconds = Int64(parts[1]),
                  parts[1].count == 2, seconds >= 0, seconds < 60, minutes >= 0
            else {
                throw PropertyViolation(description: "\"\(clock)\" is not minutes:seconds for \(time)")
            }
            if isPosition {
                try require(
                    Double(minutes * 60 + seconds) == time.rounded(.down),
                    "\"\(clock)\" does not count the whole seconds of \(time)"
                )
            } else {
                try require(clock == "0:00", "\"\(clock)\" for a time that is not a position")
            }

            let presentation = PlaybackProgressPresentation(
                state: .playing(currentTime: time, duration: time),
                trackDuration: time,
                resumePosition: time
            )
            if !isPosition {
                try require(presentation.total == 0 && presentation.elapsed == 0, "an invalid time reached the bar")
                try require(!presentation.canScrub && !presentation.canCommitSeek, "an invalid duration enabled the scrubber")
                try require(presentation.seekTarget(forProgress: 0.5) == nil, "an invalid duration produced a seek target")
            }
            let valid = PlaybackProgressPresentation(
                state: .playing(currentTime: 1, duration: 100),
                trackDuration: 100,
                resumePosition: nil
            )
            try require(valid.seekTarget(forProgress: time) == nil || time.isFinite, "a release point of \(time) produced a target")
        })
        rates.assertReached()
    }

    // MARK: - P-SES-01 played counts

    private enum SessionStep: CustomStringConvertible {
        case elapse(TimeInterval)
        case pause
        case resume
        case seek
        case setRate(Double)

        var description: String {
            switch self {
            case let .elapse(seconds): "elapse(\(seconds))"
            case .pause: "pause"
            case .resume: "resume"
            case .seek: "seek"
            case let .setRate(rate): "rate(\(rate))"
            }
        }
    }

    private struct SessionScript {
        var trackDuration: TimeInterval
        var initialRate: Double
        var steps: [SessionStep]
        var wasCompleted: Bool
        var wasSkipped: Bool
    }

    private static func validRate(_ rate: Double) -> Double {
        rate.isFinite && rate > 0 ? rate : 1
    }

    /// The media time listened: wall time while playing, times the rate in force. A resume reads
    /// the current rate, a rate change applies at once, seeks change position only.
    private static func listenedTime(_ steps: [SessionStep], initialRate: Double) -> TimeInterval {
        var listened = 0.0
        var playing = true
        var requested = initialRate
        var rate = validRate(initialRate)
        for step in steps {
            switch step {
            case let .elapse(seconds):
                if playing { listened += seconds * rate }
            case .pause:
                playing = false
            case .resume:
                if !playing {
                    playing = true
                    rate = validRate(requested)
                }
            case .seek:
                break
            case let .setRate(newRate):
                requested = newRate
                rate = validRate(newRate)
            }
        }
        return listened
    }

    private static let sessionRates: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2, 0, -1, .nan, .infinity]

    /// Scripts that land the media time listened within a quarter second of the length a session
    /// needs to count (and often exactly on it), with pauses, seeks and rate changes on the way.
    /// Times are multiples of a sixteenth of a second, so every sum is exact.
    private static func sessionScript(using generator: inout QueueSeededRandomNumberGenerator) -> SessionScript {
        let trackDuration = [0, 3, 6, 9.75, 10, 12, 19.75, 20, 30, 60, 240].pick(using: &generator)
        let wasCompleted = Bool.random(using: &generator)
        let required = wasCompleted && trackDuration > 0 ? min(10, trackDuration * 0.5) : 10
        let offsets: [Double] = [-0.5, -0.25, 0, 0, 0.25, 0.5, Double(Int.random(in: -40 ... 80, using: &generator)) / 4]
        let aim = max(0, required + offsets.pick(using: &generator))
        let initialRate = sessionRates.pick(using: &generator)
        var steps: [SessionStep] = []
        for _ in 0 ..< Int.random(in: 0 ... 10, using: &generator) {
            let step: SessionStep = switch Int.random(in: 0 ..< 6, using: &generator) {
            case 0: .pause
            case 1: .resume
            case 2: .seek
            case 3: .setRate(sessionRates.pick(using: &generator))
            default: .elapse(Double(Int.random(in: 0 ... 24, using: &generator)) / 4)
            }
            if listenedTime(steps + [step], initialRate: initialRate) <= aim { steps.append(step) }
        }
        let listened = listenedTime(steps, initialRate: initialRate)
        steps += [.setRate(1), .resume, .elapse(aim - listened)]
        if Int.random(in: 0 ..< 4, using: &generator) == 0 {
            steps += [.pause, .elapse(7.25)]
        }
        return SessionScript(
            trackDuration: trackDuration,
            initialRate: initialRate,
            steps: steps,
            wasCompleted: wasCompleted,
            wasSkipped: !wasCompleted && Bool.random(using: &generator)
        )
    }

    /// P-SES-01: a session counts as played exactly when the media time listened (wall time
    /// times the playback rate, never time spent paused) reaches the lesser of the 10 s minimum
    /// and the play-count share of the track when the track completed, or the minimum when it
    /// did not; the recorded time is capped at the track length, and the play count rises when
    /// the recorded share reaches half the track or the track completed.
    func testASessionCountsOnlyWhenTheMediaTimeListenedReachesTheThreshold() async {
        let rates = PropertyHitRates(
            ["recorded", "notRecorded", "withinAQuarterSecond", "completedShortTrack", "cappedAtTrackLength"],
            minimumShare: 0.2,
            relaxed: ["cappedAtTrackLength": 0.05]
        )
        await forAll({ generator in Self.sessionScript(using: &generator) }, { script in
            let recorder = SessionRecorder()
            let clock = SessionClock()
            let service = ListeningSessionService(
                dataActor: recorder,
                playCountThreshold: 0.5,
                minimumSessionDuration: 10,
                now: { clock.now }
            )
            let rate = RateBox(script.initialRate)
            let changes = PassthroughSubject<Double, Never>()
            service.observePlaybackRate({ rate.value }, changes: changes.eraseToAnyPublisher())
            let trackID = UUID()
            await service.startSession(trackId: trackID, duration: script.trackDuration)
            for step in script.steps {
                switch step {
                case let .elapse(seconds): clock.now.addTimeInterval(seconds)
                case .pause: service.pauseSession()
                case .resume: service.resumeSession()
                case .seek: service.recordSeek()
                case let .setRate(newRate):
                    rate.value = newRate
                    changes.send(newRate)
                }
            }
            await service.endSession(wasSkipped: script.wasSkipped, wasCompleted: script.wasCompleted)

            let listened = Self.listenedTime(script.steps, initialRate: script.initialRate)
            let recordedTime = script.trackDuration > 0 ? min(listened, script.trackDuration) : listened
            let required = script.wasCompleted && script.trackDuration > 0 ? min(10, script.trackDuration * 0.5) : 10
            let shouldRecord = recordedTime >= required
            rates.beginCase()
            rates.hit("recorded", when: shouldRecord)
            rates.hit("notRecorded", when: !shouldRecord)
            rates.hit("withinAQuarterSecond", when: abs(recordedTime - required) <= 0.25)
            rates.hit("completedShortTrack", when: script.wasCompleted && script.trackDuration > 0 && script.trackDuration < 20)
            rates.hit("cappedAtTrackLength", when: script.trackDuration > 0 && listened > script.trackDuration)

            try require(
                recorder.sessions.count == (shouldRecord ? 1 : 0),
                """
                \(recorder.sessions.count) sessions recorded after \(recordedTime) s listened of \(required) s required \
                (track \(script.trackDuration) s, completed \(script.wasCompleted), steps \(script.steps))
                """
            )
            guard let session = recorder.sessions.first else {
                try require(recorder.playCountTracks.isEmpty, "a play was counted for a session that was not recorded")
                return
            }
            let share = script.trackDuration > 0 ? min(1, recordedTime / script.trackDuration) : 0
            try require(session.durationListened == recordedTime, "recorded \(session.durationListened) s, expected \(recordedTime) s")
            try require(session.completionPercentage == share, "recorded share \(session.completionPercentage), expected \(share)")
            try require(session.wasCompleted == script.wasCompleted && session.wasSkipped == script.wasSkipped, "the end flags changed")
            try require(
                recorder.playCountTracks == (share >= 0.5 || script.wasCompleted ? [trackID] : []),
                "play count \(recorder.playCountTracks.count) at share \(share), completed \(script.wasCompleted)"
            )
        })
        rates.assertReached()
    }

    // MARK: - P-SES-02 saved positions

    private struct ResumeSessionPlan {
        var trackIndex: Int
        var persisted: Bool
        var completed: Bool
        var position: TimeInterval?
        var strayPosition: Bool
    }

    private static let resumeTrackDuration: TimeInterval = 120

    private static func resumePlan(using generator: inout QueueSeededRandomNumberGenerator) -> [ResumeSessionPlan] {
        // A third of the runs are long and spread over many tracks, so the 50-position cap is
        // reached; the rest are short and revisit four tracks, so replacement and clearing happen.
        let long = Int.random(in: 0 ..< 3, using: &generator) == 0
        let positions: [TimeInterval?] = long
            ? (0 ..< 9).map { _ in Double(Int.random(in: 4 ... 476, using: &generator)) / 4 } + [nil]
            : [nil, 30, 60.25, 119.75, 0, 120, 130, -5, .nan, Double(Int.random(in: 4 ... 476, using: &generator)) / 4]
        let count = long ? Int.random(in: 75 ... 95, using: &generator) : Int.random(in: 2 ... 12, using: &generator)
        return (0 ..< count).map { index in
            ResumeSessionPlan(
                // Long runs mostly visit a new track each time and revisit an old one now and then.
                trackIndex: !long ? Int.random(in: 0 ..< 4, using: &generator)
                    : Int.random(in: 0 ..< 10, using: &generator) == 0 ? Int.random(in: 0 ... index, using: &generator) : index,
                persisted: Int.random(in: 0 ..< (long ? 20 : 5), using: &generator) != 0,
                completed: Int.random(in: 0 ..< (long ? 20 : 3), using: &generator) == 0,
                position: positions.pick(using: &generator),
                strayPosition: Int.random(in: 0 ..< 4, using: &generator) == 0
            )
        }
    }

    /// P-SES-02: Continue Listening keeps at most 50 saved positions, each belonging to the
    /// newest persisted session of its track: an unfinished session saves the position it
    /// reported (inside the track), a completed one clears the track's position, a session too
    /// short to persist changes nothing, and a position reported for another track is ignored.
    func testSavedPositionsBelongToTheNewestPersistedSessionAndStayWithinFifty() async {
        let rates = PropertyHitRates(
            ["capReached", "trackRevisited", "completionClearsAPosition", "shortSessionIgnored"],
            minimumShare: 0.2
        )
        await forAll(cases: 40, { generator in Self.resumePlan(using: &generator) }, { plan in
            let suite = "property-resume-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let clock = SessionClock()
            let service = ListeningSessionService(
                dataActor: SessionRecorder(),
                playCountThreshold: 0.5,
                minimumSessionDuration: 10,
                now: { clock.now },
                resumeDefaults: defaults
            )
            let tracks = (0 ..< 100).map { _ in UUID() }
            var expected: [UUID: (startedAt: Date, position: TimeInterval)] = [:]
            var persistedPerTrack: [UUID: Int] = [:]
            var cleared = false
            var shortIgnored = false
            for session in plan {
                clock.now.addTimeInterval(100)
                let trackID = tracks[session.trackIndex]
                let startedAt = clock.now
                await service.startSession(trackId: trackID, duration: Self.resumeTrackDuration)
                if let position = session.position { service.recordPosition(position, for: trackID) }
                if session.strayPosition { service.recordPosition(50, for: UUID()) }
                clock.now.addTimeInterval(session.persisted ? 30 : 3)
                await service.endSession(wasSkipped: !session.completed, wasCompleted: session.completed)

                if session.persisted {
                    persistedPerTrack[trackID, default: 0] += 1
                    if session.completed, expected[trackID] != nil { cleared = true }
                    expected[trackID] = nil
                    if !session.completed, let position = session.position, position > 0, position < Self.resumeTrackDuration {
                        expected[trackID] = (startedAt, position)
                    }
                    while expected.count > 50, let oldest = expected.min(by: { $0.value.startedAt < $1.value.startedAt }) {
                        expected[oldest.key] = nil
                    }
                } else if !expected.isEmpty {
                    shortIgnored = true
                }
            }

            let stored = ListeningSessionService.ResumePoint.load(from: defaults)
            let wanted = expected.sorted { $0.value.startedAt > $1.value.startedAt }
            rates.beginCase()
            rates.hit("capReached", when: stored.count == 50)
            rates.hit("trackRevisited", when: persistedPerTrack.values.contains { $0 > 1 })
            rates.hit("completionClearsAPosition", when: cleared)
            rates.hit("shortSessionIgnored", when: shortIgnored)

            try require(stored.count <= 50, "\(stored.count) positions are stored")
            try require(Set(stored.map(\.trackID)).count == stored.count, "a track has two saved positions")
            try require(
                stored.map(\.trackID) == wanted.map(\.key)
                    && stored.map(\.startedAt) == wanted.map(\.value.startedAt)
                    && stored.map(\.position) == wanted.map(\.value.position),
                "the saved positions differ from the newest persisted session of each track (\(stored.count) stored, \(wanted.count) expected)"
            )
        })
        rates.assertReached()
    }

    // MARK: - P-SES-03 Continue Listening per track

    private struct StoredSession {
        var trackIndex: Int
        var startedAt: Date
        var completionPercentage: Double
        var wasCompleted: Bool
    }

    private struct ContinueInput {
        var sessions: [StoredSession]
        var trackCount: Int
        var limit: Int
        var pointKinds: [Int]
        var pointSeed: UInt64
    }

    private static let sessionBase = Date(timeIntervalSince1970: 1_700_000_000)

    private static func continueInput(using generator: inout QueueSeededRandomNumberGenerator) -> ContinueInput {
        // One run in five has more sessions than a page of 50, from only a few tracks.
        let paged = Int.random(in: 0 ..< 3, using: &generator) == 0
        let trackCount = paged ? Int.random(in: 2 ... 4, using: &generator) : Int.random(in: 1 ... 6, using: &generator)
        let shares: [Double] = [0.05, 0.1, 0.100_001, 0.11, 0.5, 0.89, 0.899_999, 0.9, 0.95, 1]
        let count = paged ? Int.random(in: 51 ... 70, using: &generator) : Int.random(in: 1 ... 12, using: &generator)
        let sessions = (0 ..< count).map { index in
            StoredSession(
                trackIndex: Int.random(in: 0 ..< trackCount, using: &generator),
                startedAt: sessionBase.addingTimeInterval(Double(index) * 10),
                completionPercentage: shares.pick(using: &generator),
                wasCompleted: Int.random(in: 0 ..< 6, using: &generator) == 0
            )
        }
        return ContinueInput(
            sessions: sessions.shuffled(using: &generator),
            trackCount: trackCount,
            limit: Int.random(in: 1 ... 7, using: &generator),
            pointKinds: (0 ..< trackCount).map { _ in Int.random(in: 0 ..< 7, using: &generator) },
            pointSeed: generator.next()
        )
    }

    private static func qualifies(_ session: StoredSession) -> Bool {
        !session.wasCompleted && session.completionPercentage > 0.1 && session.completionPercentage < 0.9
    }

    /// P-SES-03: each track is decided by its newest session alone. Continue Listening shows a
    /// track when that session is unfinished (not completed, between 10% and 90% listened),
    /// never brings back a song finished later through an older half-played session, lists the
    /// tracks newest session first, fills the limit with unique tracks across pages of sessions,
    /// and resumes at a saved position only when the position belongs to that newest session.
    func testContinueListeningDecidesEachTrackFromItsNewestSession() async throws {
        let rates = PropertyHitRates(
            ["supersededByANewerSession", "repeatedSessions", "resumesAtAPosition", "stalePosition", "morePagesThanOne"],
            minimumShare: 0.15
        )
        await forAll(cases: 30, { generator in Self.continueInput(using: &generator) }, { input in
            let schema = Schema([Track.self, Album.self, Artist.self, Playlist.self, RecentSearch.self, ListeningSession.self])
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let manager = DataManager(container: container, isFallback: false)
            let tracks = (0 ..< input.trackCount).map { index in
                Track(
                    url: URL(fileURLWithPath: "/synthetic/continue-\(index)-\(UUID().uuidString).flac"),
                    title: "Track \(index)",
                    artist: "Artist",
                    album: "Album",
                    audioFormat: "FLAC",
                    duration: 180
                )
            }
            for track in tracks { manager.mainContext.insert(track) }
            for session in input.sessions {
                manager.mainContext.insert(ListeningSession(
                    trackId: tracks[session.trackIndex].id,
                    startedAt: session.startedAt,
                    durationListened: 90,
                    trackDuration: 180,
                    completionPercentage: session.completionPercentage,
                    wasSkipped: !session.wasCompleted,
                    wasCompleted: session.wasCompleted
                ))
            }
            try manager.mainContext.save()

            // The oracle: newest first, the first session of a track decides it.
            let newestFirst = input.sessions.sorted { $0.startedAt > $1.startedAt }
            var seen = Set<Int>()
            var decisive: [Int: StoredSession] = [:]
            var expectedOrder: [Int] = []
            for session in newestFirst where seen.insert(session.trackIndex).inserted {
                decisive[session.trackIndex] = session
                if Self.qualifies(session), expectedOrder.count < input.limit { expectedOrder.append(session.trackIndex) }
            }

            var positions: [ListeningSessionService.ResumePoint] = []
            var expectedPositions: [Int: TimeInterval] = [:]
            var hasStalePoint = false
            var pointGenerator = QueueSeededRandomNumberGenerator(seed: input.pointSeed)
            for (index, kind) in input.pointKinds.enumerated() {
                guard let session = decisive[index] else { continue }
                let trackID = tracks[index].id
                switch kind {
                case 0, 1:
                    let position = ([30, 90.5, 179.75] as [TimeInterval]).pick(using: &pointGenerator)
                    positions.append(.init(trackID: trackID, startedAt: session.startedAt.addingTimeInterval(0.0004), position: position))
                    expectedPositions[index] = position
                case 2:
                    positions.append(.init(trackID: trackID, startedAt: session.startedAt, position: ([0, 180, 200, -1] as [TimeInterval]).pick(using: &pointGenerator)))
                case 3, 4:
                    if let older = input.sessions.filter({ $0.trackIndex == index && $0.startedAt < session.startedAt }).first {
                        positions.append(.init(trackID: trackID, startedAt: older.startedAt, position: 45))
                        hasStalePoint = true
                    }
                default:
                    break
                }
            }

            let shown = try await manager.continueListeningItems(limit: input.limit, positions: positions)
            let plain = try await manager.getContinueListeningTracks(limit: input.limit)
            rates.beginCase()
            rates.hit("supersededByANewerSession", when: input.sessions.contains { older in
                Self.qualifies(older) && (decisive[older.trackIndex].map { $0.startedAt > older.startedAt && !Self.qualifies($0) } ?? false)
            })
            rates.hit("repeatedSessions", when: expectedOrder.contains { index in input.sessions.filter { $0.trackIndex == index }.count > 1 })
            rates.hit("resumesAtAPosition", when: shown.contains { $0.position != nil })
            rates.hit("stalePosition", when: hasStalePoint)
            rates.hit("morePagesThanOne", when: input.sessions.count > 50)

            let wantedIDs = expectedOrder.map { tracks[$0].id }
            try require(shown.map(\.track.id) == wantedIDs, "shown \(shown.count) tracks, expected \(wantedIDs.count) in newest-session order")
            try require(plain.map(\.id) == wantedIDs, "the plain list differs from the list with positions")
            for (item, index) in zip(shown, expectedOrder) {
                try require(
                    item.position == expectedPositions[index],
                    "position \(String(describing: item.position)) for track \(index), expected \(String(describing: expectedPositions[index]))"
                )
            }
        })
        rates.assertReached()
    }
}

private final class SessionClock: Sendable {
    private let storage = Mutex(Date(timeIntervalSince1970: 2_000))

    var now: Date {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

private final class RateBox: Sendable {
    private let storage: Mutex<Double>

    init(_ value: Double) {
        storage = Mutex(value)
    }

    var value: Double {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

@MainActor
private final class SessionRecorder: ListeningSessionRecording {
    struct Recorded {
        var durationListened: TimeInterval
        var completionPercentage: Double
        var wasSkipped: Bool
        var wasCompleted: Bool
    }

    var sessions: [Recorded] = []
    var playCountTracks: [UUID] = []

    func recordListeningSession(
        trackId _: UUID,
        startedAt _: Date,
        durationListened: TimeInterval,
        trackDuration _: TimeInterval,
        completionPercentage: Double,
        wasSkipped: Bool,
        wasCompleted: Bool
    ) async throws {
        sessions.append(Recorded(
            durationListened: durationListened,
            completionPercentage: completionPercentage,
            wasSkipped: wasSkipped,
            wasCompleted: wasCompleted
        ))
    }

    func incrementPlayCount(for trackId: UUID) async throws {
        playCountTracks.append(trackId)
    }
}
