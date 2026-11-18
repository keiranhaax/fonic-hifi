@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class QueueFeedbackTests: XCTestCase {
    private func makeTrack(_ title: String) -> Track {
        Track(url: URL(fileURLWithPath: "/fixture/\(title).flac"), title: title, artist: "Artist", album: "Album", audioFormat: "FLAC")
    }

    func testQueueCommandsQueueAndConfirmInOnePlace() {
        let queueManager = AudioQueueManager()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(enableTransitionValidation: false),
            queueManager: queueManager
        )
        let center = QueueFeedbackCenter()
        let first = makeTrack("First")
        let second = makeTrack("Second")

        QueueCommands.addToQueue([first], audioEngine: facade, feedback: center)
        XCTAssertEqual(queueManager.tracks.map(\.id), [first.id])
        XCTAssertEqual(center.message?.kind, .addToQueue)
        XCTAssertEqual(center.message?.subject, "First")
        XCTAssertEqual(center.message?.announcement, "Added to Queue: First")

        QueueCommands.playNext(second, audioEngine: facade, feedback: center)
        XCTAssertTrue(queueManager.tracks.map(\.id).contains(second.id))
        XCTAssertEqual(center.message?.kind, .playNext)
        XCTAssertEqual(center.message?.headline, "Playing Next")
    }

    func testSeveralTracksAreCountedAndEmptyAdditionsSayNothing() {
        let facade = AudioEngineFacade(stateManager: PlaybackStateManager(enableTransitionValidation: false))
        let center = QueueFeedbackCenter()

        QueueCommands.addToQueue([], audioEngine: facade, feedback: center)
        XCTAssertNil(center.message)

        QueueCommands.addToQueue([makeTrack("A"), makeTrack("B")], audioEngine: facade, feedback: center)
        XCTAssertEqual(center.message?.subject, LocalizedFormatters.trackCount(2, locale: .current))
    }

    func testOnlyTheShownMessageCanDismissItself() throws {
        let center = QueueFeedbackCenter()
        center.post(.addToQueue, subject: "Old")
        let old = try XCTUnwrap(center.message?.id)
        center.post(.playNext, subject: "New")

        center.dismiss(old)
        XCTAssertEqual(center.message?.subject, "New")
        center.dismiss(try XCTUnwrap(center.message?.id))
        XCTAssertNil(center.message)
    }

    func testOnlyPostsTriggerTheHapticNotTheAutomaticDismissal() throws {
        let center = QueueFeedbackCenter()
        center.post(.addToQueue, subject: "One")
        XCTAssertEqual(center.postCount, 1)

        center.dismiss(try XCTUnwrap(center.message?.id))
        XCTAssertEqual(center.postCount, 1, "Dismissing must not count as another confirmation")

        center.post(.playNext, subject: "Two")
        XCTAssertEqual(center.postCount, 2)
    }
}
