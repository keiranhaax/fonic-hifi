@testable import Fonic_HiFi
import CoreGraphics
import Testing

@Suite("Equalizer Band Slider Presentation Tests")
struct EqualizerSliderPresentationTests {
    private let trackHeight: CGFloat = 140
    /// Track height minus the thumb diameter: the distance the thumb travels
    /// from -12 dB to +12 dB.
    private var travel: CGFloat { trackHeight - EqualizerBandSliderMetrics.thumbDiameter }

    @Test("The 0 dB line sits at the center of the track and the thumb moves around it")
    func zeroLineIsFixed() {
        let zeroLine = EqualizerBandSliderMetrics.zeroLineY(trackHeight: trackHeight)
        #expect(zeroLine == trackHeight / 2)
        #expect(EqualizerBandSliderMetrics.thumbCenterY(for: 0, trackHeight: trackHeight) == zeroLine)
        #expect(EqualizerBandSliderMetrics.thumbCenterY(for: 6, trackHeight: trackHeight) < zeroLine)
        #expect(EqualizerBandSliderMetrics.thumbCenterY(for: -3.5, trackHeight: trackHeight) > zeroLine)
    }

    @Test("The thumb stays on the track at the ends of the gain range")
    func thumbTravelsWithinTrack() {
        let radius = EqualizerBandSliderMetrics.thumbDiameter / 2
        #expect(EqualizerBandSliderMetrics.thumbCenterY(for: 12, trackHeight: trackHeight) == radius)
        #expect(EqualizerBandSliderMetrics.thumbCenterY(for: -12, trackHeight: trackHeight) == trackHeight - radius)
        #expect(EqualizerBandSliderMetrics.thumbCenterY(for: 40, trackHeight: trackHeight) == radius)
        #expect(EqualizerBandSliderMetrics.thumbCenterY(for: -40, trackHeight: trackHeight) == trackHeight - radius)
    }

    @Test("Dragging adjusts relative to the starting gain instead of jumping to the touch")
    func dragIsRelativeToStart() {
        #expect(EqualizerBandSliderMetrics.gain(afterDragging: 0, from: 4.5, trackHeight: trackHeight) == 4.5)

        // Up by a quarter of the travel adds a quarter of the 24 dB span.
        #expect(EqualizerBandSliderMetrics.gain(afterDragging: -travel / 4, from: 0, trackHeight: trackHeight) == 6)
        #expect(EqualizerBandSliderMetrics.gain(afterDragging: travel / 4, from: 3, trackHeight: trackHeight) == -3)
    }

    @Test("Drags clamp to the gain range")
    func dragClamps() {
        #expect(EqualizerBandSliderMetrics.gain(afterDragging: -1_000, from: 10, trackHeight: trackHeight) == 12)
        #expect(EqualizerBandSliderMetrics.gain(afterDragging: 1_000, from: -10, trackHeight: trackHeight) == -12)
    }

    @Test("Gains snap to half-decibel steps with a flat detent at 0 dB")
    func snapping() {
        #expect(EqualizerBandSliderMetrics.snapped(0.3) == 0)
        #expect(EqualizerBandSliderMetrics.snapped(-0.49) == 0)
        #expect(EqualizerBandSliderMetrics.snapped(0.74) == 0.5)
        #expect(EqualizerBandSliderMetrics.snapped(0.76) == 1)
        #expect(EqualizerBandSliderMetrics.snapped(-2.3) == -2.5)
        #expect(EqualizerBandSliderMetrics.snapped(13) == 12)
    }

    @Test("A drag marks flat and both ends of the range; the steps between are plain ticks")
    func hapticLandmarks() {
        #expect(EqualizerBandSliderMetrics.isHapticLandmark(0))
        #expect(EqualizerBandSliderMetrics.isHapticLandmark(12))
        #expect(EqualizerBandSliderMetrics.isHapticLandmark(-12))
        #expect(!EqualizerBandSliderMetrics.isHapticLandmark(0.5))
        #expect(!EqualizerBandSliderMetrics.isHapticLandmark(-11.5))
        #expect(!EqualizerBandSliderMetrics.isHapticLandmark(6))
    }

    @Test("A degenerate track leaves the gain unchanged")
    func degenerateTrack() {
        #expect(EqualizerBandSliderMetrics.gain(afterDragging: -50, from: 2, trackHeight: 10) == 2)
    }

    @Test("A mostly vertical drag on the thumb adjusts the gain; a sideways one is left to scrolling")
    func onlyVerticalDragsAdjust() {
        #expect(EqualizerBandSliderMetrics.beginsAdjustment(translation: CGPoint(x: 1, y: -12), velocity: .zero))
        #expect(EqualizerBandSliderMetrics.beginsAdjustment(translation: CGPoint(x: -3, y: 8), velocity: .zero))
        #expect(!EqualizerBandSliderMetrics.beginsAdjustment(translation: CGPoint(x: 12, y: 3), velocity: .zero))
        #expect(!EqualizerBandSliderMetrics.beginsAdjustment(translation: CGPoint(x: 5, y: -5), velocity: .zero))
    }

    @Test("Before any movement registers, the velocity decides")
    func velocityDecidesWithoutMovement() {
        #expect(EqualizerBandSliderMetrics.beginsAdjustment(translation: .zero, velocity: CGPoint(x: 50, y: -400)))
        #expect(!EqualizerBandSliderMetrics.beginsAdjustment(translation: .zero, velocity: CGPoint(x: 400, y: 50)))
    }
}
