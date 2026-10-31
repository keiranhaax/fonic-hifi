@testable import Fonic_HiFi
import XCTest

final class EqualizerConfigurationTests: XCTestCase {
    func testDefaultConfiguration_has10Bands() {
        let config = EqualizerConfiguration.default
        XCTAssertEqual(config.bands.count, 10)
    }

    func testBands_haveCorrectFrequencies() {
        let config = EqualizerConfiguration.default
        let expectedFrequencies: [Float] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
        for (index, band) in config.bands.enumerated() {
            XCTAssertEqual(band.frequency, expectedFrequencies[index])
        }
    }

    func testEQBand_clampsGainToValidRange() {
        let band = EQBand(frequency: 1000, gain: 20)
        XCTAssertEqual(band.gain, 12) // Max is +12 dB

        let band2 = EQBand(frequency: 1000, gain: -20)
        XCTAssertEqual(band2.gain, -12) // Min is -12 dB
    }

    func testDefaultConfiguration_isDisabled() {
        let config = EqualizerConfiguration.default
        XCTAssertFalse(config.isEnabled)
    }

    func testPresets_containsFlat() {
        XCTAssertNotNil(EqualizerConfiguration.presets["Flat"])
    }

    func testPresets_containsBassBoost() {
        let bassBoost = EqualizerConfiguration.presets["Bass Boost"]
        XCTAssertNotNil(bassBoost)
        // Bass boost should have elevated low frequencies
        XCTAssertGreaterThan(bassBoost?.bands[0].gain ?? 0, 0)
    }

    func testEQBand_clampsBandwidthToAppleValidRange() {
        // Test lower bound
        let tooNarrow = EQBand(frequency: 1000, gain: 0, bandwidth: 0.01)
        XCTAssertEqual(tooNarrow.bandwidth, 0.05, "Bandwidth should be clamped to minimum 0.05")

        // Test upper bound
        let tooWide = EQBand(frequency: 1000, gain: 0, bandwidth: 10.0)
        XCTAssertEqual(tooWide.bandwidth, 5.0, "Bandwidth should be clamped to maximum 5.0")

        // Test valid value passes through
        let valid = EQBand(frequency: 1000, gain: 0, bandwidth: 1.0)
        XCTAssertEqual(valid.bandwidth, 1.0, "Valid bandwidth should pass through unchanged")
    }

    func testEQBand_clampsFrequencyToAudibleRange() {
        // Test lower bound
        let tooLow = EQBand(frequency: 5, gain: 0, bandwidth: 1.0)
        XCTAssertEqual(tooLow.frequency, 20, "Frequency should be clamped to minimum 20 Hz")

        // Test upper bound
        let tooHigh = EQBand(frequency: 25000, gain: 0, bandwidth: 1.0)
        XCTAssertEqual(tooHigh.frequency, 20000, "Frequency should be clamped to maximum 20000 Hz")

        // Test valid value passes through
        let valid = EQBand(frequency: 1000, gain: 0, bandwidth: 1.0)
        XCTAssertEqual(valid.frequency, 1000, "Valid frequency should pass through unchanged")
    }

    // MARK: - Automatic Gain Compensation Tests

    // Reference values match the peak measured by rendering an impulse through
    // AVAudioUnitEQ; EqualizerResponseRenderingTests repeats that measurement.

    func testPreampGain_reducesWhenBoosting() {
        var bands = EqualizerConfiguration.default.bands
        bands[0] = EQBand(frequency: 32, gain: 12.0)  // Max boost
        bands[1] = EQBand(frequency: 64, gain: 6.0)

        let config = EqualizerConfiguration(bands: bands, isEnabled: true)

        // The 64 Hz skirt lifts the shelf plateau, so the old -maxBoost of -12 dB fell short.
        XCTAssertLessThan(config.preampGain, -12.0, "Preamp should cover the shelf and its neighbour together")
        XCTAssertEqual(config.preampGain(sampleRate: 48_000), -12.010, accuracy: 0.002)
    }

    func testPreampGain_adjacentOverlappingBoostsExceedLargestBoost() {
        let config = makeEqualizerConfiguration(gains: [4: 6, 5: 6])  // 500 Hz and 1 kHz, one octave apart

        XCTAssertEqual(config.preampGain(sampleRate: 48_000), -7.186, accuracy: 0.002)
        XCTAssertLessThan(config.preampGain, -7.0, "The overlap must be compensated, not only the 6 dB band gain")
    }

    func testPreampGain_singleIsolatedBoostMatchesItsGain() {
        // A peaking band tops out at its center, a slope-1 shelf on its DC or Nyquist plateau.
        let cases: [(index: Int, bandwidth: Float)] = [(0, 1), (5, 0.05), (5, 1), (5, 5), (9, 1)]
        for (index, bandwidth) in cases {
            let config = makeEqualizerConfiguration(gains: [index: 9], bandwidth: bandwidth)
            for sampleRate in AVAudioEngineConfig.commonSampleRates {
                XCTAssertEqual(
                    config.preampGain(sampleRate: sampleRate),
                    -9,
                    accuracy: 0.001,
                    "Band \(index), \(bandwidth) octaves, \(sampleRate) Hz"
                )
            }
        }
    }

    func testPreampGain_isZeroForFlatAndCutOnlyCurves() {
        let configurations = [
            EqualizerConfiguration.default,
            makeEqualizerConfiguration(gains: Dictionary(uniqueKeysWithValues: (0 ..< 10).map { ($0, Float(-12)) })),
            makeEqualizerConfiguration(gains: [0: -3, 4: -12, 9: -6], bandwidth: 2),
        ]
        for config in configurations {
            XCTAssertEqual(config.preampGain, 0)
            for sampleRate in AVAudioEngineConfig.commonSampleRates {
                XCTAssertEqual(config.preampGain(sampleRate: sampleRate), 0, "\(sampleRate) Hz")
            }
        }
    }

    func testPreampGain_doesNotDependOnEnabledState() {
        var config = makeEqualizerConfiguration(gains: [4: 6, 5: 6])
        let enabledPreamp = config.preampGain

        config.isEnabled = false

        // Whether the preamp is applied is the engine's decision, as before.
        XCTAssertEqual(config.preampGain, enabledPreamp)
    }

    func testPreampGain_presetsAreFiniteAndNeverPositive() {
        for (name, preset) in EqualizerConfiguration.presets {
            let largestBoost = preset.bands.map(\.gain).max() ?? 0
            XCTAssertLessThanOrEqual(preset.preampGain, 0, name)
            for sampleRate in AVAudioEngineConfig.commonSampleRates {
                let preamp = preset.preampGain(sampleRate: sampleRate)
                XCTAssertTrue(preamp.isFinite, "\(name) at \(sampleRate) Hz")
                XCTAssertLessThanOrEqual(preamp, 0, "\(name) at \(sampleRate) Hz")
                XCTAssertLessThanOrEqual(preamp, -largestBoost + 0.001, "\(name) must cover at least its largest boost")
            }
        }
    }

    func testPreampGain_keepsCombinedCurveAtOrBelowZero() {
        let configurations = Array(EqualizerConfiguration.presets.values) + [
            makeEqualizerConfiguration(gains: [4: 6, 5: 6]),
            makeEqualizerConfiguration(gains: [0: 12, 1: 6]),
            makeEqualizerConfiguration(gains: [8: 12, 9: 12]),
        ]
        let step = pow(2, 1.0 / 96)
        for config in configurations {
            for sampleRate in AVAudioEngineConfig.commonSampleRates {
                let preamp = Double(config.preampGain(sampleRate: sampleRate))
                var worst = (gain: -Double.infinity, frequency: 0.0)
                var frequency = 1.0
                while frequency < sampleRate / 2 {
                    let gain = config.combinedGain(atFrequency: frequency, sampleRate: sampleRate) + preamp
                    if gain > worst.gain {
                        worst = (gain, frequency)
                    }
                    frequency *= step
                }
                XCTAssertLessThanOrEqual(worst.gain, 1e-4, "\(config.presetName ?? "Custom") at \(sampleRate) Hz peaks at \(worst.frequency) Hz")
            }
        }
    }

    func testPreampGain_conservativeValueCoversEveryCommonRate() {
        let config = makeEqualizerConfiguration(gains: [8: 12, 9: 12])
        let perRate = AVAudioEngineConfig.commonSampleRates.map { config.preampGain(sampleRate: $0) }

        XCTAssertEqual(config.preampGain, perRate.min())
        // Bilinear warping near Nyquist moves the 8 kHz/high-shelf overlap with the rate.
        XCTAssertEqual(config.preampGain(sampleRate: 44_100), -12.121, accuracy: 0.002)
        XCTAssertEqual(config.preampGain(sampleRate: 96_000), -12.700, accuracy: 0.002)
    }

    func testPreampGain_boundsBandsAtNyquistByTheirBoost() {
        // At 32 kHz the 16 kHz shelf sits on Nyquist, where AVAudioUnitEQ stops
        // following the cookbook, so its boost is added to the modelled peak.
        let config = makeEqualizerConfiguration(gains: [5: 6, 9: 6])

        XCTAssertEqual(config.preampGain(sampleRate: 32_000), -12, accuracy: 0.001)
        XCTAssertEqual(config.preampGain(sampleRate: 48_000), -6, accuracy: 0.001)
    }

    func testPreampGain_invalidSampleRateFallsBackToConservativeValue() {
        let config = makeEqualizerConfiguration(gains: [8: 12, 9: 12])

        for sampleRate in [0, -44_100, .nan, .infinity] as [Double] {
            XCTAssertEqual(config.preampGain(sampleRate: sampleRate), config.preampGain, "\(sampleRate)")
        }
    }

    func testPreampGain_zeroWhenCutting() {
        var bands = EqualizerConfiguration.default.bands
        bands[0] = EQBand(frequency: 32, gain: -12.0)  // Cut only

        let config = EqualizerConfiguration(bands: bands, isEnabled: true)

        XCTAssertEqual(config.preampGain, 0.0, "Preamp should be 0 when only cutting")
    }
}
