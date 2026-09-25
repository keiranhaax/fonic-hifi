@testable import Fonic_HiFi
import Combine
import Foundation
import XCTest

@MainActor
final class PlaybackStateManagerTests: XCTestCase {

    func testUpdateStateSkipsDuplicateStates() {
        let manager = PlaybackStateManager(
            initialState: .idle,
            enableTransitionValidation: false
        )

        var stateChanges: [PlaybackStateChange] = []
        let cancellable = manager.statePublisher.sink { stateChanges.append($0) }
        defer { cancellable.cancel() }

        // First update should emit
        manager.updateState(.playing(currentTime: 10.0, duration: 180.0))
        // Duplicate - should NOT emit
        manager.updateState(.playing(currentTime: 10.0, duration: 180.0))
        // Duplicate - should NOT emit
        manager.updateState(.playing(currentTime: 10.0, duration: 180.0))

        XCTAssertEqual(stateChanges.count, 1, "Duplicate states should not emit - got \(stateChanges.count) emissions")
    }

    func testUpdateStateEmitsForDifferentStates() {
        let manager = PlaybackStateManager(
            initialState: .idle,
            enableTransitionValidation: false
        )

        var stateChanges: [PlaybackStateChange] = []
        let cancellable = manager.statePublisher.sink { stateChanges.append($0) }
        defer { cancellable.cancel() }

        // Different states should all emit
        manager.updateState(.playing(currentTime: 10.0, duration: 180.0))
        manager.updateState(.playing(currentTime: 20.0, duration: 180.0))
        manager.updateState(.paused(currentTime: 20.0, duration: 180.0))

        XCTAssertEqual(stateChanges.count, 3, "Different states should all emit - got \(stateChanges.count) emissions")
    }

    func testUpdateStateReturnsTrueForDuplicates() {
        let manager = PlaybackStateManager(
            initialState: .idle,
            enableTransitionValidation: false
        )

        let firstResult = manager.updateState(.playing(currentTime: 10.0, duration: 180.0))
        let secondResult = manager.updateState(.playing(currentTime: 10.0, duration: 180.0))

        XCTAssertTrue(firstResult, "First update should succeed")
        XCTAssertTrue(secondResult, "Duplicate update should return true (no-op success)")
    }

    func testUpdateTimeDebouncesSmallPlayingDeltas() {
        let manager = PlaybackStateManager(
            initialState: .playing(currentTime: 10.0, duration: 180.0),
            enableTransitionValidation: false
        )

        var stateChanges: [PlaybackStateChange] = []
        let cancellable = manager.statePublisher.sink { stateChanges.append($0) }
        defer { cancellable.cancel() }

        manager.updateTime(10.1, duration: 180.0)
        manager.updateTime(10.2, duration: 180.0)

        XCTAssertEqual(stateChanges.count, 0, "Expected no emissions for tiny playing deltas")
        XCTAssertEqual(manager.currentState, .playing(currentTime: 10.0, duration: 180.0))
    }

    func testUpdateTimeEmitsWhenPlayingDeltaExceedsThreshold() {
        let manager = PlaybackStateManager(
            initialState: .playing(currentTime: 10.0, duration: 180.0),
            enableTransitionValidation: false
        )

        var stateChanges: [PlaybackStateChange] = []
        let cancellable = manager.statePublisher.sink { stateChanges.append($0) }
        defer { cancellable.cancel() }

        manager.updateTime(10.35, duration: 180.0)

        XCTAssertEqual(stateChanges.count, 1, "Expected one emission when delta exceeds debounce threshold")
        XCTAssertEqual(manager.currentState, .playing(currentTime: 10.35, duration: 180.0))
    }

    func testContinuousProgressClassificationBoundaries() {
        let duration = 180.0
        let cases: [(PlaybackState, PlaybackState, Bool)] = [
            (.playing(currentTime: 10, duration: duration), .playing(currentTime: 10, duration: duration), true),
            (.playing(currentTime: 10, duration: duration), .playing(currentTime: 11.9, duration: duration), true),
            (.playing(currentTime: 10, duration: duration), .playing(currentTime: 12, duration: duration), false),
            (.playing(currentTime: 10, duration: duration), .playing(currentTime: 12.1, duration: duration), false),
            (.playing(currentTime: 10, duration: duration), .playing(currentTime: 9, duration: duration), false),
            (.playing(currentTime: 10, duration: duration), .playing(currentTime: 11, duration: 200), false),
            (.idle, .playing(currentTime: 0, duration: duration), false),
            (.paused(currentTime: 10, duration: duration), .playing(currentTime: 10, duration: duration), false),
            (.playing(currentTime: 10, duration: duration), .paused(currentTime: 10, duration: duration), false),
            (.loading(), .playing(currentTime: 0, duration: duration), false),
            (.playing(currentTime: 10, duration: duration), .stopped, false),
        ]

        for (from, to, expected) in cases {
            let change = PlaybackStateChange(from: from, to: to, timestamp: Date())
            XCTAssertEqual(change.isContinuousProgressUpdate, expected, "\(from) -> \(to)")
        }
    }
}
