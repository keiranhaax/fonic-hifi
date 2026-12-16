@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

private struct LoudnessLibraryShape: CustomStringConvertible {
    var unreadableFirst: Int
    var playable: Int
    var unreadableLast: Int
    var sameDateAdded: Bool

    var unreadable: Int { unreadableFirst + unreadableLast }

    var description: String {
        "\(unreadableFirst) unreadable, \(playable) playable, \(unreadableLast) unreadable"
            + (sameDateAdded ? ", all added at one instant" : ", added one second apart")
    }
}

/// Property test for the loudness analysis pass (P-LDN-02), through the real coordinator, store and
/// analyzer on an in-memory library of generated tone files and files that cannot be decoded.
@MainActor
final class AudioProcessingLoudnessPropertyTests: XCTestCase {
    private func makeStore() throws -> (container: ModelContainer, store: LoudnessAnalysisStore) {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        return (container, LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .normal))
    }

    private func insertTrack(url: URL, dateAdded: Date, into container: ModelContainer) -> Track {
        let track = Track(url: url, title: url.lastPathComponent, audioFormat: "CAF", duration: 1)
        track.dateAdded = dateAdded
        container.mainContext.insert(track)
        return track
    }

    private func waitUntilFinished(_ coordinator: LoudnessAnalysisCoordinator, timeout: Duration = .seconds(30)) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while coordinator.isRunning {
            guard clock.now < deadline else {
                coordinator.cancel()
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// P-LDN-02: a pass over a library of any mix of decodable files and files that cannot be
    /// decoded always ends, analyzes every decodable file wherever the broken ones sit (even when
    /// more than a batch of them comes first, and when every track was added at the same instant),
    /// gives the broken ones no profile, and does not visit a failed file again in the same session
    /// even once it has become readable. A later session (a new coordinator) picks those files up.
    func testAPassAlwaysEndsAnalyzesEveryReadableFileAndSkipsFailedOnesForTheSession() async {
        let batch = LoudnessAnalysisCoordinator.batchSize
        let rates = PropertyHitRates(["moreFailuresThanABatchFirst", "failuresAfter", "oneInstant"], minimumShare: 0.15)
        await forAll(cases: 24, { generator in
            LoudnessLibraryShape(
                unreadableFirst: [0, 1, batch - 1, batch, batch + 1, 2 * batch + 3].pick(using: &generator),
                playable: Int.random(in: 0 ... 2, using: &generator),
                unreadableLast: [0, 1, 7].pick(using: &generator),
                sameDateAdded: Bool.random(using: &generator)
            )
        }, { shape in
            let (container, store) = try self.makeStore()
            let sample = try makePCMTestAudioFile(duration: 0.4, testCase: self)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            self.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

            var playableIDs: Set<UUID> = []
            var unreadable: [Track] = []
            let total = shape.unreadableFirst + shape.playable + shape.unreadableLast
            for index in 0 ..< total {
                let added = Date(timeIntervalSince1970: 1_700_000_000 + (shape.sameDateAdded ? 0 : Double(index)))
                if index >= shape.unreadableFirst, index < shape.unreadableFirst + shape.playable {
                    let copy = directory.appendingPathComponent("playable-\(index).caf")
                    try FileManager.default.copyItem(at: sample, to: copy)
                    playableIDs.insert(self.insertTrack(url: copy, dateAdded: added, into: container).id)
                } else {
                    let missing = directory.appendingPathComponent("missing-\(index).caf")
                    if index.isMultiple(of: 2) {
                        // Keep the CAF signature but truncate the format and sample data.
                        try Data(contentsOf: sample).prefix(8).write(to: missing)
                    }
                    unreadable.append(self.insertTrack(url: missing, dateAdded: added, into: container))
                }
            }
            try container.mainContext.save()
            let unreadableIDs = Set(unreadable.map(\.id))

            let coordinator = LoudnessAnalysisCoordinator(store: store)
            coordinator.setEnabled(true)
            coordinator.setActive(true)
            let finished = await self.waitUntilFinished(coordinator)
            try require(finished, "the pass did not end for \(shape)")
            try require(coordinator.analyzedCount == shape.playable, "\(coordinator.analyzedCount) analyzed, \(shape.playable) were readable")
            for id in playableIDs {
                let profile = await store.loudnessProfile(forTrack: id)
                try require(profile != nil, "a readable file has no profile")
            }
            for id in unreadableIDs {
                let profile = await store.loudnessProfile(forTrack: id)
                try require(profile == nil, "a file that could not be decoded has a profile")
            }
            let pending = try await store.pendingCandidates(limit: total + 1)
            try require(Set(pending.map(\.trackID)) == unreadableIDs, "pending is not exactly the files that failed")

            // The failed files become readable. This session already failed them, so another pass
            // leaves them alone.
            for track in unreadable {
                try Data(contentsOf: sample).write(to: track.url, options: .atomic)
            }
            coordinator.requestRun()
            let secondPass = await self.waitUntilFinished(coordinator)
            try require(secondPass, "the second pass did not end")
            try require(coordinator.analyzedCount == shape.playable, "a failed file was visited again in the same session")

            // The next session starts clean and analyzes them.
            let relaunched = LoudnessAnalysisCoordinator(store: store)
            relaunched.setEnabled(true)
            relaunched.setActive(true)
            let relaunchFinished = await self.waitUntilFinished(relaunched)
            try require(relaunchFinished, "the next session's pass did not end")
            try require(relaunched.analyzedCount == unreadable.count, "\(relaunched.analyzedCount) analyzed next session, \(unreadable.count) were pending")

            rates.beginCase()
            rates.hit("moreFailuresThanABatchFirst", when: shape.unreadableFirst >= batch)
            rates.hit("failuresAfter", when: shape.unreadableLast > 0)
            rates.hit("oneInstant", when: shape.sameDateAdded)
        })
        rates.assertReached()
    }
}
