@testable import Fonic_HiFi
import Foundation
import XCTest

/// Library presentation properties over generated values.
@MainActor
final class LibraryPresentationPropertyTests: XCTestCase {
    /// P-LIB-08: the bitrate text is absent for an unknown (nil) or non-positive stored value,
    /// and otherwise shows the stored bits per second as rounded kilobits per second.
    func testBitrateTextShowsRoundedKilobitsOnlyForPositiveValues() async {
        await forAll(cases: 300, { rng -> Int? in
            [nil, 0, -1, -320_000, 1, 499, 500, 999, 1_000, 1_499, 1_500, Int.random(in: 1 ... 9_216_000, using: &rng)].pick(using: &rng)
        }) { bitrate in
            let track = Track(url: URL(fileURLWithPath: "/fixture/bitrate.flac"), title: "Bitrate", audioFormat: "FLAC")
            track.bitrate = bitrate
            let text = TrackDetailPresentation(track: track).bitrateText
            guard let bitrate, bitrate > 0 else {
                try require(text == nil, "\(String(describing: bitrate)) shows \(text ?? "")")
                return
            }
            let digits = text?.filter(\.isNumber) ?? ""
            try require(Int(digits) == (bitrate + 500) / 1_000 && text?.hasSuffix("kbps") == true, "\(bitrate) shows \(text ?? "nil")")
        }
    }
}
