@testable import Fonic_HiFi
import CoreGraphics
import Foundation
import XCTest

/// Navigation and layout properties over generated links and sizes.
final class NavigationPropertyTests: XCTestCase {
    private struct LinkInput: CustomStringConvertible {
        let url: URL
        let hasCurrentTrack: Bool
        let launchComplete: Bool

        var description: String {
            "\(url.absoluteString) current \(hasCurrentTrack) launched \(launchComplete)"
        }
    }

    /// P-INT-01: link parsing is total and exact, Now Playing opens only over a current
    /// track (waiting for launch restoration first), and Library always selects the tab.
    func testWidgetLinksParseExactlyAndResolveByCurrentTrack() async {
        let schemes = ["fonichifi", "FONICHIFI", "fonic", "https", "file"]
        let hosts = ["nowplaying", "library", "NowPlaying", "Library", "settings", "", "nowplaying.extra"]
        let paths = ["", "/", "/x", "/nowplaying"]
        await forAll(cases: 400, { rng -> LinkInput? in
            var components = URLComponents()
            if Bool.random(using: &rng) {
                // Half the cases are well-formed links, so both destinations are exercised.
                components.scheme = "fonichifi"
                components.host = ["nowplaying", "library"].pick(using: &rng)
            } else {
                components.scheme = schemes.pick(using: &rng)
                components.host = Bool.random(using: &rng) ? hosts.pick(using: &rng) : nil
                components.path = paths.pick(using: &rng)
            }
            if Bool.random(using: &rng) { components.query = "source=widget" }
            guard let url = components.url else { return nil }
            return LinkInput(url: url, hasCurrentTrack: Bool.random(using: &rng), launchComplete: Bool.random(using: &rng))
        }) { input in
            guard let input else { return }
            let link = AppLink(url: input.url)
            let shapeValid = input.url.scheme == "fonichifi" && input.url.path.isEmpty
            let expected: AppLink? = switch (shapeValid, input.url.host) {
            case (true, "nowplaying"): .nowPlaying
            case (true, "library"): .library
            default: nil
            }
            try require(link == expected, "parsed \(String(describing: link)), expected \(String(describing: expected))")
            guard let link else { return }
            let action = AppLinkAction.resolve(
                link,
                hasCurrentTrack: input.hasCurrentTrack,
                isLaunchPreparationComplete: input.launchComplete
            )
            let expectedAction: AppLinkAction = switch link {
            case .library: .selectLibrary
            case .nowPlaying: input.hasCurrentTrack ? .openNowPlaying : (input.launchComplete ? .ignore : .waitForLaunch)
            }
            try require(action == expectedAction, "resolved \(action), expected \(expectedAction)")
        }
    }

    /// P-HOM-01: a measured shelf caps a scaled card at the shelf less its inset, never
    /// below the 44 pt minimum, and leaves a card that fits at its scaled width; an
    /// unmeasured shelf keeps the scaled width.
    func testScaledCardWidthStaysInsideAMeasuredShelf() async {
        await forAll(cases: 500, { rng -> (scaled: CGFloat, available: CGFloat, inset: CGFloat) in
            let available: CGFloat = Bool.random(using: &rng) ? 0 : CGFloat.random(in: -10 ... 1_400, using: &rng)
            return (CGFloat.random(in: 44 ... 900, using: &rng), available, [0, 16, 32].pick(using: &rng))
        }) { input in
            let width = HomeCardMetrics.cappedWidth(scaled: input.scaled, available: input.available, inset: input.inset)
            guard input.available > 0 else {
                try require(width == input.scaled, "unmeasured shelf changed width to \(width)")
                return
            }
            let room = input.available - input.inset
            try require(width >= 44, "width \(width) below the minimum")
            if room >= 44 { try require(width <= room, "width \(width) beyond room \(room)") }
            if input.scaled <= room { try require(width == input.scaled, "fitting card changed to \(width)") }
        }
    }
}
