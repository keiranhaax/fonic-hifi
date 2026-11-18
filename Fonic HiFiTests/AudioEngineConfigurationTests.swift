@testable import Fonic_HiFi
import XCTest

final class AudioEngineConfigurationTests: XCTestCase {
    /// Every stored setting by name, read through reflection so a setting
    /// added later is covered without editing this test.
    private func settings(_ configuration: AudioEngineConfiguration) -> [String: String] {
        Dictionary(uniqueKeysWithValues: Mirror(reflecting: configuration).children.compactMap { child in
            child.label.map { ($0, String(describing: child.value)) }
        })
    }

    func testEveryCopyChangesOnlyItsOwnSetting() {
        // Every setting away from its default, so a copy that resets one shows.
        let base = AudioEngineConfiguration(
            enableGapless: false,
            performanceMode: .quality,
            crossfadeDuration: 4,
            replayGainMode: .album,
            playbackRate: 1.25,
            equalizerEnabled: true,
            transitionMode: .smart,
            outputSampleRatePolicy: .fixed,
            fixedOutputSampleRate: 96000,
            positiveGainEnabled: true,
            headroomEnabled: true
        )
        let copies: [(setting: String, copy: AudioEngineConfiguration)] = [
            ("performanceMode", base.with(performanceMode: .efficiency)),
            ("crossfadeDuration", base.with(crossfadeDuration: 7)),
            ("replayGainMode", base.with(replayGainMode: .track)),
            ("playbackRate", base.with(playbackRate: 0.75)),
            ("enableGapless", base.with(enableGapless: true)),
            ("equalizerEnabled", base.with(equalizerEnabled: false)),
            ("transitionMode", base.with(transitionMode: .off)),
            ("outputSampleRatePolicy", base.with(outputSampleRatePolicy: .matchSource)),
            ("fixedOutputSampleRate", base.with(fixedOutputSampleRate: 48000)),
            ("positiveGainEnabled", base.with(positiveGainEnabled: false)),
            ("headroomEnabled", base.with(headroomEnabled: false)),
        ]
        let original = settings(base)

        for (setting, copy) in copies {
            let changed = settings(copy).filter { original[$0.key] != $0.value }.map(\.key)
            XCTAssertEqual(changed, [setting], setting)
        }
    }

    func testConfigurationHoldsOnlySettingsThatAreRead() {
        let names = Set(Mirror(reflecting: AudioEngineConfiguration()).children.compactMap(\.label))
        XCTAssertEqual(names, [
            "enableGapless", "performanceMode", "crossfadeDuration", "replayGainMode", "playbackRate",
            "equalizerEnabled", "transitionMode", "outputSampleRatePolicy", "fixedOutputSampleRate",
            "positiveGainEnabled", "headroomEnabled",
        ])
        XCTAssertEqual(AudioEngineConfiguration.bitPerfect.performanceMode, .quality)
    }

    func testChainedCopiesKeepEarlierChanges() {
        let configuration = AudioEngineConfiguration()
            .with(transitionMode: .smart)
            .with(crossfadeDuration: 6)
            .with(positiveGainEnabled: true)
            .with(outputSampleRatePolicy: .fixed)
            .with(fixedOutputSampleRate: 88200)

        XCTAssertEqual(configuration.transitionMode, .smart)
        XCTAssertEqual(configuration.crossfadeDuration, 6)
        XCTAssertTrue(configuration.positiveGainEnabled)
        XCTAssertEqual(configuration.heldOutputSampleRate, 88200)
        XCTAssertEqual(configuration.effectiveCrossfadeDuration, 6)
    }
}
