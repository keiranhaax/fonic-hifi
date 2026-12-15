@testable import Fonic_HiFi
import SwiftUI
import XCTest

@MainActor
final class AlbumScrollFeedbackTests: XCTestCase {
    func testScrollTicksOnLeadingRowChangeAndNotOnLayoutOrPagination() {
        var steps = AlbumScrollSteps()
        let start = ContinuousClock.now
        steps.update(visible: [0, 1, 2], now: start)
        steps.update(visible: [2, 3], now: start)
        steps.changePhase(to: .tracking)
        steps.update(visible: [2, 3, 4], now: start)
        steps.changePhase(to: .interacting)
        steps.update(visible: [5, 4, 2, 3], now: start)
        XCTAssertEqual(steps.tick, 0)

        steps.update(visible: [4, 5, 6], now: start)
        XCTAssertEqual(steps.tick, 1)
        steps.changePhase(to: .decelerating)
        steps.update(visible: [6, 7], now: start.advanced(by: .milliseconds(120)))
        XCTAssertEqual(steps.tick, 2)
        steps.changePhase(to: .idle)
        steps.update(visible: [8, 9], now: start.advanced(by: .seconds(1)))
        steps.changePhase(to: .animating)
        steps.update(visible: [0, 1], now: start.advanced(by: .seconds(2)))
        XCTAssertEqual(steps.tick, 2)
    }

    func testFastFlingCoalescesAndEmptyLayoutResetsTheAnchor() {
        var steps = AlbumScrollSteps()
        let start = ContinuousClock.now
        steps.changePhase(to: .interacting)
        steps.update(visible: [0, 1], now: start)
        steps.update(visible: [1, 2], now: start)
        steps.update(visible: [8, 9], now: start.advanced(by: .milliseconds(20)))
        steps.update(visible: [8, 9], now: start.advanced(by: .milliseconds(100)))
        XCTAssertEqual(steps.tick, 1)
        steps.update(visible: [7, 8], now: start.advanced(by: .milliseconds(120)))
        XCTAssertEqual(steps.tick, 2)
        steps.update(visible: [], now: start.advanced(by: .seconds(1)))
        steps.update(visible: [0, 1], now: start.advanced(by: .seconds(2)))
        XCTAssertEqual(steps.tick, 2)
    }
}
