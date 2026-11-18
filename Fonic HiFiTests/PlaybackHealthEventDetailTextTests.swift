@testable import Fonic_HiFi
import XCTest

final class PlaybackHealthEventDetailTextTests: XCTestCase {
    private let locale = Locale(identifier: "en_US")

    func testKnownDetailsAreWordedNotShownAsCodes() {
        let position = PlaybackHealthEventDetailText("position=37.042", locale: locale)
        XCTAssertEqual(position.text, "Position 0:37")
        XCTAssertFalse(position.isRaw)

        let long = PlaybackHealthEventDetailText("position=3725.5", locale: locale)
        XCTAssertTrue(long.text.hasPrefix("Position 1:02:0"), long.text)

        let reason = PlaybackHealthEventDetailText("reason=AudioError", locale: locale)
        XCTAssertEqual(reason.text, "Error type: AudioError")
        XCTAssertFalse(reason.isRaw)
    }

    func testUnknownOrMalformedDetailsAreShownAsRecorded() {
        for detail in ["test", "position=abc", "position=-1", "attempt=2"] {
            let presented = PlaybackHealthEventDetailText(detail, locale: locale)
            XCTAssertEqual(presented.text, detail)
            XCTAssertTrue(presented.isRaw, detail)
        }
    }
}
