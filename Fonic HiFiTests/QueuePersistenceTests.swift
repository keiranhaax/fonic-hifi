@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class QueuePersistenceTests: XCTestCase {
    private var suiteName = ""
    private var temporaryFiles: [URL] = []

    override func setUp() {
        super.setUp()
        suiteName = "QueuePersistenceTests.\(UUID().uuidString)"
    }

    override func tearDown() {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        for url in temporaryFiles {
            try? FileManager.default.removeItem(at: url)
        }
        temporaryFiles = []
        super.tearDown()
    }

    func testExplicitSaveCompletesWhenItsCallerIsCancelled() async throws {
        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        queue.enqueue(tracks: [try makeStoredTrack(title: "Paused")])
        XCTAssertTrue(queue.setCurrentIndex(0))
        await queue.flushPendingPersistence()

        // Both run on the main actor, so the save starts already cancelled.
        let save = Task { @MainActor in
            await queue.saveState(playbackPosition: 42)
        }
        save.cancel()
        await save.value

        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await restored.restoreState()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restored.queueState.lastPlaybackPosition, 42, accuracy: 0.001)
    }

    // MARK: - Helpers

    private func makeStoredTrack(title: String) throws -> AudioTrack {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("QueuePersistenceTests-\(UUID().uuidString)")
            .appendingPathExtension("flac")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(title.utf8)))
        temporaryFiles.append(url)
        return AudioTrack(
            title: title,
            artist: "Artist",
            album: "Album",
            url: url,
            duration: 180,
            audioFormat: "FLAC"
        )
    }
}
