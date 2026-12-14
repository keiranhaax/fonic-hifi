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

    @Test("Flat leads the preset menu and the others follow alphabetically")
    func presetMenuOrder() {
        #expect(
            EqualizerPresetSelection.orderedPresetNames(["Rock", "Flat", "Bass Boost"])
                == ["Flat", "Bass Boost", "Rock"]
        )
        #expect(EqualizerPresetSelection.orderedPresetNames(["Vocal", "Rock"]) == ["Rock", "Vocal"])

        let stock = EqualizerPresetSelection.orderedPresetNames(EqualizerConfiguration.presets.keys)
        #expect(stock.first == "Flat")
        #expect(Set(stock) == Set(EqualizerConfiguration.presets.keys))
        #expect(stock.count == EqualizerConfiguration.presets.count)
    }

    @Test("The curve keeps its stroke and markers inside the canvas at the ends of the range")
    func curveStaysInsideTheCanvas() {
        let height: CGFloat = 120
        let inset = EQCurveGeometry.verticalInset

        #expect(inset >= 4, "A 6 pt marker with a 1 pt stroke needs at least 3.5 pt")
        #expect(EQCurveGeometry.y(forGain: 12, height: height) == inset)
        #expect(EQCurveGeometry.y(forGain: -12, height: height) == height - inset)
        #expect(EQCurveGeometry.y(forGain: 0, height: height) == height / 2)
    }

    @Test("The curve passes through each band's gain and extends flat beyond the outer bands")
    func curveInterpolation() {
        let frequencies: [Double] = [100, 1000, 10000]
        let gains = EQGainVector([6, 0, -4])

        func gain(at frequency: Double) -> Double {
            EQCurveGeometry.interpolatedGain(at: frequency, frequencies: frequencies, gains: gains)
        }

        #expect(abs(gain(at: 100) - 6) < 1e-9)
        #expect(abs(gain(at: 1000)) < 1e-9)
        #expect(abs(gain(at: 10000) + 4) < 1e-9)
        #expect(gain(at: 20) == 6, "Below the first band the curve stays at its gain")
        #expect(gain(at: 20000) == -4, "Above the last band the curve stays at its gain")
        #expect(gain(at: 300) > 0 && gain(at: 300) < 6)
    }

    @Test("Band gains interpolate as one vector, so the curve can animate between settings")
    func gainVectorArithmetic() {
        let from = EQGainVector([6, 0, -4])
        let to = EQGainVector([0, 2, 4])

        var halfway = to - from
        halfway.scale(by: 0.5)
        halfway = from + halfway

        #expect(halfway == EQGainVector([3, 1, 0]))
        #expect(from + .zero == from, "The empty vector is zero for any number of bands")
        #expect(from - from == .zero)
        #expect(EQGainVector([3, 4]).magnitudeSquared == 25)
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
