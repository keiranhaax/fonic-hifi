@testable import Fonic_HiFi
import SwiftUI
import XCTest

@MainActor
final class SuspensionSaveTests: XCTestCase {
    func testBackgroundSaveFinishesAfterAQuickReturnToTheForeground() async throws {
        let gate = SaveGate()
        let outcome = SaveOutcome()
        let save = SuspensionSave {
            await gate.wait()
            outcome.finished = true
            outcome.wasCancelled = Task.isCancelled
        }

        let task = try XCTUnwrap(save.sceneDidChange(to: .background))
        XCTAssertNil(save.sceneDidChange(to: .inactive))
        XCTAssertNil(save.sceneDidChange(to: .active), "Returning starts nothing and cancels nothing")

        await gate.open()
        await task.value
        XCTAssertTrue(outcome.finished)
        XCTAssertFalse(outcome.wasCancelled)
    }
}

@MainActor
private final class SaveOutcome {
    var finished = false
    var wasCancelled = false
}

private actor SaveGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
