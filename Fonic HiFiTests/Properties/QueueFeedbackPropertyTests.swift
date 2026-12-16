@testable import Fonic_HiFi
import Foundation
import XCTest

/// Property tests for the queue confirmation (P-FB-01): the haptic and the VoiceOver announcement
/// follow `QueueFeedbackCenter.postCount`, so they fire once per posted addition however the
/// message is dismissed, replaced or covered by a sheet.
@MainActor
final class QueueFeedbackPropertyTests: XCTestCase {
    private enum Operation: CustomStringConvertible {
        case post(QueueFeedbackMessage.Kind, String)
        case dismissShown
        /// The automatic dismissal of a message that a newer post already replaced.
        case dismissRetired(Int)
        case dismissUnknown
        case sheetAppeared(Int)
        case sheetDisappeared(Int)

        var description: String {
            switch self {
            case let .post(kind, subject): "post(\(kind), \(subject))"
            case .dismissShown: "dismissShown"
            case let .dismissRetired(pick): "dismissRetired(\(pick))"
            case .dismissUnknown: "dismissUnknown"
            case let .sheetAppeared(index): "sheetAppeared(\(index))"
            case let .sheetDisappeared(index): "sheetDisappeared(\(index))"
            }
        }
    }

    private static let kinds: [QueueFeedbackMessage.Kind] = [
        .playNext, .addToQueue, .favorited, .unfavorited, .favoriteFailed, .playlistCreated, .fileNotDeleted,
    ]

    private static func operations(using generator: inout QueueSeededRandomNumberGenerator) -> [Operation] {
        var operations: [Operation] = []
        for _ in 0 ..< Int.random(in: 6 ... 16, using: &generator) {
            let operation: Operation = switch Int.random(in: 0 ..< 20, using: &generator) {
            case 0 ..< 7: .post(kinds.pick(using: &generator), ["One", "Two", "Three", "Four"].pick(using: &generator))
            case 7 ..< 10: .dismissShown
            case 10 ..< 13: .dismissRetired(Int.random(in: 0 ..< 8, using: &generator))
            case 13 ..< 14: .dismissUnknown
            case 14 ..< 17: .sheetAppeared(Int.random(in: 0 ..< 2, using: &generator))
            default: .sheetDisappeared(Int.random(in: 0 ..< 2, using: &generator))
            }
            operations.append(operation)
        }
        return operations
    }

    /// P-FB-01: the count the haptic and the announcement follow rises by exactly one for each
    /// post and never otherwise, so a message that dismisses itself, a dismissal of a message a
    /// newer post replaced, or a sheet that opens or closes can neither add nor swallow a
    /// confirmation. Every post shows its own message (a fresh identity), and only the message
    /// that is shown can be dismissed.
    func testEachPostIsExactlyOneConfirmationHoweverItIsDismissedOrCovered() async {
        let rates = PropertyHitRates(["dismissed", "retiredDismissalIgnored", "postedOverAMessage", "sheetOverAMessage"])
        await forAll(cases: 100, { generator in Self.operations(using: &generator) }, { operations in
            let center = QueueFeedbackCenter()
            let tokens = [FeedbackSheetToken(), FeedbackSheetToken()]
            var posts = 0
            var confirmations = 0
            var lastSeenCount = center.postCount
            var shownIDs: Set<UUID> = []
            var retiredIDs: [UUID] = []
            var openSheets: Set<Int> = []
            var dismissed = false
            var retiredIgnored = false
            var postedOver = false
            var sheetOver = false
            for operation in operations {
                let before = center.message
                switch operation {
                case let .post(kind, subject):
                    center.post(kind, subject: subject)
                    posts += 1
                    let shown = center.message
                    try require(shown?.kind == kind && shown?.subject == subject, "the post did not show its own message after \(operation)")
                    try require(shown.map { !shownIDs.contains($0.id) } == true, "a post reused the identity of an earlier message")
                    if let shown { shownIDs.insert(shown.id) }
                    postedOver = postedOver || before != nil
                case .dismissShown:
                    if let id = before?.id {
                        center.dismiss(id)
                        try require(center.message == nil, "the shown message could not be dismissed")
                        dismissed = true
                    }
                case let .dismissRetired(pick):
                    if !retiredIDs.isEmpty {
                        center.dismiss(retiredIDs[pick % retiredIDs.count])
                        try require(center.message == before, "dismissing a replaced message changed the shown one")
                        retiredIgnored = true
                    }
                case .dismissUnknown:
                    center.dismiss(UUID())
                    try require(center.message == before, "dismissing an unknown message changed the shown one")
                case let .sheetAppeared(index):
                    center.sheetAppeared(tokens[index])
                    // Appearing again, as a sheet does when a cover above it closes, keeps its place
                    // and leaves the message alone.
                    let alreadyOpen = !openSheets.insert(index).inserted
                    let kept = alreadyOpen || before?.kind.isFailure == true ? before : nil
                    try require(center.message == kept, "a sheet opening did not clear exactly the confirmations")
                    sheetOver = sheetOver || (!alreadyOpen && before != nil)
                case let .sheetDisappeared(index):
                    center.sheetDisappeared(tokens[index])
                    openSheets.remove(index)
                    try require(center.message == before, "a sheet closing changed the shown message")
                }
                if let before, center.message?.id != before.id { retiredIDs.append(before.id) }

                // What the presenter's postCount observer sees after each operation.
                try require(center.postCount == posts, "postCount is \(center.postCount) after \(posts) posts, in \(operation)")
                if center.postCount != lastSeenCount {
                    try require(center.postCount == lastSeenCount &+ 1, "one operation advanced postCount by more than one")
                    lastSeenCount = center.postCount
                    confirmations += 1
                }
            }
            try require(confirmations == posts, "\(confirmations) confirmations for \(posts) posts")
            rates.beginCase()
            rates.hit("dismissed", when: dismissed)
            rates.hit("retiredDismissalIgnored", when: retiredIgnored)
            rates.hit("postedOverAMessage", when: postedOver)
            rates.hit("sheetOverAMessage", when: sheetOver)
        })
        rates.assertReached()
    }

    /// P-FB-01: the queue commands confirm once per addition that reached the queue: an empty
    /// addition says nothing, a single track names its title, several are counted, and Play Next
    /// is one confirmation however many tracks are already queued.
    func testQueueCommandsConfirmOncePerAdditionThatChangedTheQueue() async {
        await forAll(cases: 40, { generator in
            (0 ..< Int.random(in: 1 ... 6, using: &generator)).map { _ in Int.random(in: 0 ... 4, using: &generator) }
        }, { additions in
            let suite = "QueueFeedbackPropertyTests.\(UUID().uuidString)"
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let queueManager = AudioQueueManager(queueStateSuiteName: suite)
            let notifications = NotificationCenter()
            let facade = AudioEngineFacade(
                sessionManager: AudioSessionManager(notificationCenter: notifications),
                stateManager: PlaybackStateManager(enableTransitionValidation: false),
                queueManager: queueManager,
                playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suite),
                runtimeMonitoringEnabled: false,
                applicationNotificationCenter: notifications
            )
            let center = QueueFeedbackCenter()
            var posts = 0
            var queued = 0
            do {
                for count in additions {
                    let tracks = (0 ..< count).map { _ in Self.makeTrack() }
                    if count == 0 {
                        // Alternate the empty addition with a Play Next so both commands are covered.
                        QueueCommands.addToQueue([], audioEngine: facade, feedback: center)
                        try require(center.postCount == posts, "an empty addition was confirmed")
                        let single = Self.makeTrack()
                        QueueCommands.playNext(single, audioEngine: facade, feedback: center)
                        posts += 1
                        queued += 1
                        try require(center.message?.kind == .playNext && center.message?.subject == single.title, "Play Next did not name its track")
                    } else {
                        QueueCommands.addToQueue(tracks, audioEngine: facade, feedback: center)
                        posts += 1
                        queued += count
                        let expectedSubject = count == 1 ? tracks[0].title : LocalizedFormatters.trackCount(count, locale: .current)
                        try require(center.message?.kind == .addToQueue && center.message?.subject == expectedSubject, "the addition confirmed the wrong subject")
                    }
                    try require(center.postCount == posts, "postCount is \(center.postCount) after \(posts) confirmed commands")
                    try require(queueManager.tracks.count == queued, "the queue holds \(queueManager.tracks.count) entries, expected \(queued)")
                }
            } catch {
                await facade.shutdown()
                throw error
            }
            await facade.shutdown()
        })
    }

    private static func makeTrack() -> Track {
        let id = UUID().uuidString
        return Track(url: URL(fileURLWithPath: "/fixture/\(id).flac"), title: "Title \(id)", artist: "Artist", album: "Album", audioFormat: "FLAC")
    }
}
