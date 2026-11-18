@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class RecoveryPresentationTests: XCTestCase {
    private func text(_ content: RecoveryBannerContent) -> String {
        [content.headline, content.message, content.guidance].map { String(localized: $0) }.joined(separator: " ")
    }

    func testLibraryFallbackNeverPromisesTheExistingLibrary() {
        for mode in [DataManager.ImportRecoveryMode.ephemeralStorage, .readOnly] {
            let copy = text(.libraryFallback(mode: mode))
            XCTAssertFalse(copy.localizedCaseInsensitiveContains("browse"), "The recovery store is empty: \(copy)")
            XCTAssertFalse(copy.localizedCaseInsensitiveContains("preserve playback queues"), copy)
            XCTAssertTrue(copy.localizedCaseInsensitiveContains("empty"), copy)
            XCTAssertTrue(copy.localizedCaseInsensitiveContains("Importing music"), "The banner says why import is off: \(copy)")
        }
    }

    func testPlaybackStartupFailureIsNotDescribedAsAStorageProblem() {
        let copy = text(.playbackStartupFailed)
        XCTAssertFalse(copy.localizedCaseInsensitiveContains("storage"), copy)
        XCTAssertFalse(copy.localizedCaseInsensitiveContains("restart"), "Playback retries without a restart: \(copy)")
        XCTAssertNotEqual(RecoveryBannerContent.playbackStartupFailed, .libraryFallback(mode: .ephemeralStorage))
    }

    func testDisabledActionsGiveTheirReason() {
        XCTAssertTrue(String(localized: RecoveryActionReason.importUnavailable).hasPrefix("Importing is off"))
        XCTAssertTrue(String(localized: RecoveryActionReason.playlistsUnavailable).hasPrefix("New playlists are off"))
    }
}
