@testable import Fonic_HiFi
import Foundation
import Testing

@Suite("Equalizer Preset Selection Tests")
struct EqualizerPresetSelectionTests {
    private let english = Locale(identifier: "en_US")

    @Test("A preset replaces the bands and keeps a disabled equalizer off")
    func presetKeepsDisabledState() throws {
        var current = EqualizerConfiguration.default
        current.isEnabled = false

        let rock = try #require(EqualizerPresetSelection.configuration(applyingPreset: "Rock", to: current))

        #expect(rock.isEnabled == false, "Showing or picking a preset must not switch the DSP on")
        #expect(rock.bands == EqualizerConfiguration.presets["Rock"]?.bands)
        #expect(rock.presetName == "Rock")
    }

    @Test("Flat keeps an enabled equalizer on")
    func flatPresetKeepsEnabledState() throws {
        var current = try #require(EqualizerConfiguration.presets["Bass Boost"])
        current.isEnabled = true

        let flat = try #require(EqualizerPresetSelection.configuration(applyingPreset: "Flat", to: current))

        #expect(flat.isEnabled)
        #expect(flat.bands.allSatisfy { $0.gain == 0 })
    }

    @Test("Reset to Flat zeroes every band without changing the switch", arguments: [false, true])
    func resetKeepsSwitch(isEnabled: Bool) throws {
        var current = try #require(EqualizerConfiguration.presets["Vocal"])
        current.isEnabled = isEnabled

        let reset = EqualizerPresetSelection.flat(keeping: current)

        #expect(reset.isEnabled == isEnabled)
        #expect(reset.bands.allSatisfy { $0.gain == 0 })
        #expect(reset.presetName == "Flat")
    }

    @Test("Custom is not a stock preset and applies nothing")
    func customAppliesNothing() {
        #expect(EqualizerPresetSelection.configuration(applyingPreset: "Custom", to: .default) == nil)
    }

    @Test("Only a failed application produces a retry message")
    func failureMessageOnlyForFailures() throws {
        let message = try #require(EqualizerPresetSelection.failureMessage(
            for: .failed(engine: .avAudioEngine),
            locale: english
        ))
        #expect(message.contains("Native Audio Engine"))
        #expect(EqualizerPresetSelection.failureMessage(for: .applied(engine: .avAudioEngine)) == nil)
        #expect(EqualizerPresetSelection.failureMessage(for: .unsupported(engine: .audioKitEngine)) == nil)
        #expect(EqualizerPresetSelection.failureMessage(for: .waitingForEngine) == nil)
    }

    @Test("The curve has a spoken summary")
    func curveSummary() throws {
        #expect(EQCurveView.accessibilitySummary(for: .default, locale: english) == "Flat")

        let rock = try #require(EqualizerConfiguration.presets["Rock"])
        #expect(
            EQCurveView.accessibilitySummary(for: rock, locale: english)
                == "Bass +3 decibels, mids -0.5 decibels, treble +3.5 decibels"
        )
    }
}
