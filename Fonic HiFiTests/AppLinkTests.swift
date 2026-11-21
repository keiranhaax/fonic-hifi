@testable import Fonic_HiFi
import Foundation
import XCTest

final class AppLinkTests: XCTestCase {
    func testWidgetLinksParse() throws {
        XCTAssertEqual(AppLink(url: try XCTUnwrap(URL(string: "fonichifi://nowplaying"))), .nowPlaying)
        XCTAssertEqual(AppLink(url: try XCTUnwrap(URL(string: "fonichifi://library"))), .library)
    }

    func testUnknownLinksAreIgnored() throws {
        for link in ["fonichifi://settings", "fonichifi://nowplaying/extra", "https://nowplaying", "otherapp://library"] {
            XCTAssertNil(AppLink(url: try XCTUnwrap(URL(string: link))), link)
        }
    }

    func testLibraryLinkSelectsLibraryWhateverIsPlaying() {
        for hasTrack in [false, true] {
            for isComplete in [false, true] {
                XCTAssertEqual(
                    AppLinkAction.resolve(.library, hasCurrentTrack: hasTrack, isLaunchPreparationComplete: isComplete),
                    .selectLibrary
                )
            }
        }
    }

    func testNowPlayingOpensOnlyOverACurrentTrack() {
        XCTAssertEqual(
            AppLinkAction.resolve(.nowPlaying, hasCurrentTrack: true, isLaunchPreparationComplete: true),
            .openNowPlaying
        )
        XCTAssertEqual(
            AppLinkAction.resolve(.nowPlaying, hasCurrentTrack: false, isLaunchPreparationComplete: true),
            .ignore,
            "A widget showing Not Playing must not open an empty player"
        )
    }

    func testColdStartNowPlayingWaitsForLaunchRestoration() {
        XCTAssertEqual(
            AppLinkAction.resolve(.nowPlaying, hasCurrentTrack: false, isLaunchPreparationComplete: false),
            .waitForLaunch
        )
        XCTAssertEqual(
            AppLinkAction.resolve(.nowPlaying, hasCurrentTrack: true, isLaunchPreparationComplete: false),
            .openNowPlaying
        )
    }
}
