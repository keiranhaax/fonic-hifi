//
//  EqualizerResponse.swift
//  Fonic HiFi
//
//  Magnitude-response model of the equalizer's AVAudioUnitEQ band chain
//

import Foundation

/// The filter `AVAudioUnitEQ` runs in one equalizer band slot.
enum EQBandShape: Sendable, Equatable {
    case lowShelf
    case peaking
    case highShelf
}

extension EqualizerConfiguration {
    /// Band slots in the engine's `AVAudioUnitEQ`. Bands past the last slot are not applied.
    static let engineBandCount = 10

    /// The filter the engine runs in each slot: shelves on the edge bands for a
    /// smoother response, peaking (`.parametric`) bands in between.
    static func bandShape(at index: Int) -> EQBandShape {
        switch index {
        case 0: .lowShelf
        case engineBandCount - 1: .highShelf
        default: .peaking
        }
    }

    /// Gain in dB of the modelled band cascade at one frequency. Bands outside
    /// the validated region (see `preampGain(sampleRate:)`) are left out.
    func combinedGain(atFrequency frequency: Double, sampleRate: Double) -> Double {
        10 * log10(CombinedBandResponse(configuration: self, sampleRate: sampleRate).power(atFrequency: frequency))
    }

    /// Rounding in the cascade leaves cut-only curves up to about 1e-9 dB above
    /// unity; a peak this close to 0 dB is unity.
    private static let unityPeakTolerance = 1e-6

    /// Peak in dB of the combined band response from DC to Nyquist, never below 0.
    func combinedPeakGain(sampleRate: Double) -> Double {
        let response = CombinedBandResponse(configuration: self, sampleRate: sampleRate)
        let modelledPeak = 10 * log10(response.peakPower())
        return (modelledPeak > Self.unityPeakTolerance ? modelledPeak : 0) + response.boundedBoost
    }
}

/// One band's squared magnitude |H(e^jω)|² as a ratio of quadratics in
/// φ = sin²(ω/2), the cancellation-free form from the Audio EQ Cookbook.
private struct BandPowerResponse {
    /// Apple bypasses a band at about 0.495 × fs; shelves follow the cookbook
    /// up to 0.49 × fs.
    private static let maximumFrequencyRatio = 0.49
    /// Apple's peaking band leaves the cookbook once ln2/2 · BW · ω₀/sin ω₀
    /// passes about 7.8.
    private static let maximumWarpedHalfBandwidth = 7.0

    private typealias Quadratic = (constant: Double, linear: Double, quadratic: Double)

    private let numerator: Quadratic
    private let denominator: Quadratic

    /// Returns nil where `AVAudioUnitEQ` departs from the cookbook model.
    init?(shape: EQBandShape, band: EQBand, sampleRate: Double) {
        let frequency = Double(band.frequency)
        guard frequency < Self.maximumFrequencyRatio * sampleRate else { return nil }

        let amplitude = pow(10, Double(band.gain) / 40)
        let omega = 2 * Double.pi * frequency / sampleRate
        let cosOmega = cos(omega)
        let sinOmega = sin(omega)

        let b0, b1, b2, a0, a1, a2: Double
        switch shape {
        case .peaking:
            // Bandwidth in octaves, with the cookbook's bilinear-transform warp.
            let warpedHalfBandwidth = log(2) / 2 * Double(band.bandwidth) * omega / sinOmega
            guard warpedHalfBandwidth <= Self.maximumWarpedHalfBandwidth else { return nil }
            let alpha = sinOmega * sinh(warpedHalfBandwidth)
            b0 = 1 + alpha * amplitude
            b1 = -2 * cosOmega
            b2 = 1 - alpha * amplitude
            a0 = 1 + alpha / amplitude
            a1 = -2 * cosOmega
            a2 = 1 - alpha / amplitude
        case .lowShelf:
            // Shelf slope S = 1, so 2·√A·α = √(2A)·sin ω₀. AVAudioUnitEQ ignores
            // `bandwidth` for a plain shelf.
            let shelfTerm = sqrt(2 * amplitude) * sinOmega
            b0 = amplitude * ((amplitude + 1) - (amplitude - 1) * cosOmega + shelfTerm)
            b1 = 2 * amplitude * ((amplitude - 1) - (amplitude + 1) * cosOmega)
            b2 = amplitude * ((amplitude + 1) - (amplitude - 1) * cosOmega - shelfTerm)
            a0 = (amplitude + 1) + (amplitude - 1) * cosOmega + shelfTerm
            a1 = -2 * ((amplitude - 1) + (amplitude + 1) * cosOmega)
            a2 = (amplitude + 1) + (amplitude - 1) * cosOmega - shelfTerm
        case .highShelf:
            let shelfTerm = sqrt(2 * amplitude) * sinOmega
            b0 = amplitude * ((amplitude + 1) + (amplitude - 1) * cosOmega + shelfTerm)
            b1 = -2 * amplitude * ((amplitude - 1) + (amplitude + 1) * cosOmega)
            b2 = amplitude * ((amplitude + 1) + (amplitude - 1) * cosOmega - shelfTerm)
            a0 = (amplitude + 1) - (amplitude - 1) * cosOmega + shelfTerm
            a1 = 2 * ((amplitude - 1) - (amplitude + 1) * cosOmega)
            a2 = (amplitude + 1) - (amplitude - 1) * cosOmega - shelfTerm
        }
        numerator = Self.powerCoefficients(b0, b1, b2)
        denominator = Self.powerCoefficients(a0, a1, a2)
    }

    func power(atPhi phi: Double) -> Double {
        (numerator.constant + (numerator.linear + numerator.quadratic * phi) * phi)
            / (denominator.constant + (denominator.linear + denominator.quadratic * phi) * phi)
    }

    /// (c0 + c1 + c2)² − 4(c0c1 + 4c0c2 + c1c2)φ + 16c0c2φ²
    private static func powerCoefficients(_ c0: Double, _ c1: Double, _ c2: Double) -> Quadratic {
        let sum = c0 + c1 + c2
        return (sum * sum, -4 * (c0 * c1 + 4 * c0 * c2 + c1 * c2), 16 * c0 * c2)
    }
}

/// The cascade of a configuration's bands at one sample rate.
private struct CombinedBandResponse {
    /// Log-grid density of the peak search.
    private static let gridStepsPerOctave = 48.0
    /// Lowest grid frequency; DC is evaluated separately and the shelves are
    /// within 0.003 dB of their DC plateau here.
    private static let gridStartFrequency = 1.0
    private static let refinementIterations = 24
    /// Local maxima within 0.1 dB (as a power ratio) of the best sample are refined.
    private static let refinementMargin = pow(10, 0.1 / 10)

    private let bands: [BandPowerResponse]
    private let centers: [Double]
    private let sampleRate: Double
    /// Summed boost of bands left out of the cascade. No band exceeds its own
    /// gain, so adding it to the modelled peak bounds the real one.
    let boundedBoost: Double

    init(configuration: EqualizerConfiguration, sampleRate: Double) {
        var bands: [BandPowerResponse] = []
        var centers: [Double] = []
        var boundedBoost = 0.0
        bands.reserveCapacity(EqualizerConfiguration.engineBandCount)
        centers.reserveCapacity(EqualizerConfiguration.engineBandCount)
        for (index, band) in configuration.bands.prefix(EqualizerConfiguration.engineBandCount).enumerated()
            where band.gain != 0 {
            let shape = EqualizerConfiguration.bandShape(at: index)
            if let response = BandPowerResponse(shape: shape, band: band, sampleRate: sampleRate) {
                bands.append(response)
                centers.append(Double(band.frequency))
            } else {
                boundedBoost += max(0, Double(band.gain))
            }
        }
        self.bands = bands
        self.centers = centers
        self.sampleRate = sampleRate
        self.boundedBoost = boundedBoost
    }

    func power(atFrequency frequency: Double) -> Double {
        let sine = sin(Double.pi * frequency / sampleRate)
        let phi = sine * sine
        var power = 1.0
        for band in bands {
            power *= band.power(atPhi: phi)
        }
        return power
    }

    /// Highest squared magnitude from DC to Nyquist: DC, a log grid, Nyquist,
    /// and every band center, then a golden-section search around each grid
    /// local maximum and band center that could overtake the best sample.
    func peakPower() -> Double {
        guard !bands.isEmpty else { return 1 }
        let nyquist = sampleRate / 2
        let gridRatio = pow(2, 1 / Self.gridStepsPerOctave)
        var samples: [(frequency: Double, power: Double)] = [(0, power(atFrequency: 0))]
        samples.reserveCapacity(Int(log2(max(nyquist, 2)) * Self.gridStepsPerOctave) + 2)
        var frequency = Self.gridStartFrequency
        while frequency < nyquist {
            samples.append((frequency, power(atFrequency: frequency)))
            frequency *= gridRatio
        }
        samples.append((nyquist, power(atFrequency: nyquist)))

        var best = samples.reduce(0) { max($0, $1.power) }
        for center in centers {
            best = max(best, power(atFrequency: center))
        }

        // Refinement gains at most the grid's sampling error, well under the margin.
        let refinementFloor = best / Self.refinementMargin
        for index in samples.indices where samples[index].power >= refinementFloor {
            let below = index > 0 ? samples[index - 1].power : 0
            let above = index < samples.count - 1 ? samples[index + 1].power : 0
            guard samples[index].power > below, samples[index].power >= above else { continue }
            let lower = samples[max(index - 1, 0)].frequency
            let upper = samples[min(index + 1, samples.count - 1)].frequency
            best = max(best, maximumPower(between: lower, and: upper))
        }
        // A narrow band can peak between grid samples that all sit below the floor.
        for center in centers where power(atFrequency: center) >= refinementFloor {
            best = max(best, maximumPower(between: center / gridRatio, and: min(center * gridRatio, nyquist)))
        }
        return best
    }

    private func maximumPower(between lowerBound: Double, and upperBound: Double) -> Double {
        let goldenRatio = (sqrt(5) - 1) / 2
        var lower = lowerBound
        var upper = upperBound
        var left = upper - goldenRatio * (upper - lower)
        var right = lower + goldenRatio * (upper - lower)
        var leftPower = power(atFrequency: left)
        var rightPower = power(atFrequency: right)
        for _ in 0 ..< Self.refinementIterations {
            if leftPower > rightPower {
                upper = right
                right = left
                rightPower = leftPower
                left = upper - goldenRatio * (upper - lower)
                leftPower = power(atFrequency: left)
            } else {
                lower = left
                left = right
                leftPower = rightPower
                right = lower + goldenRatio * (upper - lower)
                rightPower = power(atFrequency: right)
            }
        }
        return max(leftPower, rightPower)
    }
}
