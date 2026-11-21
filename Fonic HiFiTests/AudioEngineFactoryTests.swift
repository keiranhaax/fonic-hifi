@testable import Fonic_HiFi
import XCTest

@MainActor
final class AudioEngineFactoryTests: XCTestCase {
    private let preferenceKey = AudioEnginePreference.storageKey

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: preferenceKey)
        super.tearDown()
    }

    func testNoStoredPreferenceSelectsNativeEngineForCompatibleFormatInEveryPerformanceMode() throws {
        let preferences = try makePreferences()
        let factory = AudioEngineFactory(preferences: preferences)
        XCTAssertTrue(factory.isEngineAvailable(.audioKitEngine))

        for mode in PerformanceMode.allCases {
            for format in [AudioFormat.aac, .mp3, .alac, .wav, .aiff] {
                let engine = factory.selectEngineType(
                    for: format,
                    configuration: AudioEngineConfiguration(performanceMode: mode)
                )
                XCTAssertEqual(
                    engine,
                    .avAudioEngine,
                    "Automatic selection must match the engine Settings shows (\(mode), \(format))"
                )
            }
        }
        XCTAssertEqual(AudioEnginePreference.defaultEngine, .avAudioEngine)
        XCTAssertNil(
            preferences.string(forKey: preferenceKey),
            "Automatic selection must not persist a preference the facade observes"
        )
    }

    func testNoStoredPreferenceSelectsNativeEngineForFLACInEveryPerformanceMode() throws {
        let preferences = try makePreferences()
        let factory = AudioEngineFactory(preferences: preferences)

        for mode in PerformanceMode.allCases {
            XCTAssertEqual(
                factory.selectEngineType(
                    for: .flac,
                    configuration: AudioEngineConfiguration(performanceMode: mode)
                ),
                .avAudioEngine,
                "FLAC must not switch engines away from the default (\(mode))"
            )
        }
        XCTAssertNil(preferences.string(forKey: preferenceKey))
    }

    func testExplicitAudioKitPreferenceIsHonoredInEveryPerformanceMode() throws {
        let preferences = try makePreferences()
        preferences.set(AudioEngineType.audioKitEngine.rawValue, forKey: preferenceKey)
        let factory = AudioEngineFactory(preferences: preferences)

        for mode in PerformanceMode.allCases {
            XCTAssertEqual(
                factory.selectEngineType(
                    for: .aac,
                    configuration: AudioEngineConfiguration(performanceMode: mode)
                ),
                .audioKitEngine
            )
        }
    }

    func testUnavailableNativeEngineFallsBackToAudioKitWithoutStoredPreference() throws {
        let preferences = try makePreferences()
        let factory = AudioEngineFactory(preferences: preferences)
        factory.registerEngine(.avAudioEngine, isAvailable: false)

        for format in [AudioFormat.aac, .flac] {
            XCTAssertEqual(
                factory.selectEngineType(for: format, configuration: AudioEngineConfiguration()),
                .audioKitEngine,
                "AudioKit remains the availability fallback for \(format)"
            )
        }
        XCTAssertNil(preferences.string(forKey: preferenceKey))
    }

    func testEnabledEQRequiresAVAudioEngineForCompatibleFormat() throws {
        let preferences = try makePreferences()
        preferences.set(AudioEngineType.audioKitEngine.rawValue, forKey: preferenceKey)
        let factory = AudioEngineFactory(preferences: preferences)
        let configuration = AudioEngineConfiguration(
            performanceMode: .balanced,
            equalizerEnabled: true
        )

        for format in [AudioFormat.aac, .flac] {
            XCTAssertEqual(
                factory.selectEngineType(for: format, configuration: configuration),
                .avAudioEngine,
                "Enabled EQ needs the EQ-capable engine for \(format)"
            )
        }
    }

    func testEnabledEQPreservesFormatFallbackWhenNoEQEngineIsAvailable() throws {
        let preferences = try makePreferences()
        preferences.set(AudioEngineType.avAudioEngine.rawValue, forKey: preferenceKey)
        let factory = AudioEngineFactory(preferences: preferences)
        factory.registerEngine(.avAudioEngine, isAvailable: false)
        let configuration = AudioEngineConfiguration(equalizerEnabled: true)

        // The only EQ-capable engine is unavailable. The factory keeps
        // AudioKit for format compatibility and the manager reports EQ
        // unsupported rather than lying about capability.
        XCTAssertEqual(
            factory.selectEngineType(for: .aac, configuration: configuration),
            .audioKitEngine
        )
        XCTAssertEqual(
            preferences.string(forKey: preferenceKey),
            AudioEngineType.avAudioEngine.rawValue,
            "Fallback selection must not rewrite the stored preference"
        )
    }

    func testEfficiencyModeFavorsNativeEngine() {
        let factory = AudioEngineFactory()
        let configuration = AudioEngineConfiguration(performanceMode: .efficiency)

        let engine = factory.selectEngineType(for: .alac, configuration: configuration)

        XCTAssertEqual(engine, .avAudioEngine)
    }

    func testFallsBackToNativeWhenAudioKitUnavailable() throws {
        let preferences = try makePreferences()
        preferences.set(AudioEngineType.audioKitEngine.rawValue, forKey: preferenceKey)
        let factory = AudioEngineFactory(preferences: preferences)
        factory.registerEngine(.audioKitEngine, isAvailable: false)

        let configuration = AudioEngineConfiguration(performanceMode: .quality)
        let engine = factory.selectEngineType(for: .flac, configuration: configuration)

        XCTAssertEqual(engine, .avAudioEngine)
        XCTAssertFalse(factory.isEngineAvailable(.audioKitEngine))
    }

    func testUnsupportedFormatFallsBackToNativeEngine() {
        let factory = AudioEngineFactory()
        let configuration = AudioEngineConfiguration(performanceMode: .quality)

        let engine = factory.selectEngineType(for: .dsd, configuration: configuration)

        XCTAssertEqual(engine, .avAudioEngine)
    }

    func testRegisterEngineUpdatesAvailability() {
        let factory = AudioEngineFactory()
        factory.registerEngine(.audioKitEngine, isAvailable: false)

        XCTAssertFalse(factory.isEngineAvailable(.audioKitEngine))

        factory.registerEngine(.audioKitEngine, isAvailable: true)

        XCTAssertTrue(factory.isEngineAvailable(.audioKitEngine))
    }

    func testLegacyAudioKitPreferenceOverridesPerformanceModeAndMigrates() throws {
        let preferences = try makePreferences()
        preferences.set("AudioKit", forKey: preferenceKey)

        let factory = AudioEngineFactory(preferences: preferences)
        let configuration = AudioEngineConfiguration(performanceMode: .efficiency)

        let engine = factory.selectEngineType(for: .aac, configuration: configuration)

        XCTAssertEqual(engine, .audioKitEngine)
        XCTAssertEqual(preferences.string(forKey: preferenceKey), AudioEngineType.audioKitEngine.rawValue)
    }

    func testCanonicalAudioKitPreferenceSelectsAudioKit() throws {
        let preferences = try makePreferences()
        preferences.set(AudioEngineType.audioKitEngine.rawValue, forKey: preferenceKey)

        let factory = AudioEngineFactory(preferences: preferences)
        let configuration = AudioEngineConfiguration(performanceMode: .efficiency)

        let engine = factory.selectEngineType(for: .flac, configuration: configuration)

        XCTAssertEqual(engine, .audioKitEngine)
    }

    func testAVAudioEnginePreferenceOverridesBalancedModeWhenCompatible() throws {
        let preferences = try makePreferences()
        preferences.set(AudioEngineType.avAudioEngine.rawValue, forKey: preferenceKey)

        let factory = AudioEngineFactory(preferences: preferences)
        let configuration = AudioEngineConfiguration(performanceMode: .balanced)

        let engine = factory.selectEngineType(for: .aac, configuration: configuration)

        XCTAssertEqual(engine, .avAudioEngine)
    }

    func testIncompatibleAVAudioEnginePreferenceFallsBackDeterministically() throws {
        let preferences = try makePreferences()
        preferences.set(AudioEngineType.avAudioEngine.rawValue, forKey: preferenceKey)

        let factory = AudioEngineFactory(preferences: preferences)
        let automaticFactory = try AudioEngineFactory(preferences: makePreferences())
        let configuration = AudioEngineConfiguration(performanceMode: .balanced)

        // Neither engine decodes Monkey's Audio, so the incompatible native
        // preference is ignored and automatic selection ends at its
        // last-resort native attempt.
        let engine = factory.selectEngineType(for: .ape, configuration: configuration)

        XCTAssertEqual(engine, .avAudioEngine)
        XCTAssertEqual(
            engine,
            automaticFactory.selectEngineType(for: .ape, configuration: configuration),
            "An incompatible preference must resolve exactly like automatic selection"
        )
        XCTAssertEqual(
            preferences.string(forKey: preferenceKey),
            AudioEngineType.avAudioEngine.rawValue
        )
    }

    func testUnavailableAudioKitPreferenceFallsBackToNativeEngine() throws {
        let preferences = try makePreferences()
        preferences.set(AudioEngineType.audioKitEngine.rawValue, forKey: preferenceKey)

        let factory = AudioEngineFactory(preferences: preferences)
        factory.registerEngine(.audioKitEngine, isAvailable: false)
        let configuration = AudioEngineConfiguration(performanceMode: .balanced)

        let engine = factory.selectEngineType(for: .aac, configuration: configuration)

        XCTAssertEqual(engine, .avAudioEngine)
    }

    func testUnknownPreferenceProducesTypedFallbackAndUsesAutomaticSelection() throws {
        let preferences = try makePreferences()
        preferences.set("FutureEngine", forKey: preferenceKey)

        let storedPreference = AudioEnginePreference(
            storedValue: preferences.string(forKey: preferenceKey)
        )
        let factory = AudioEngineFactory(preferences: preferences)
        let configuration = AudioEngineConfiguration(performanceMode: .balanced)

        let engine = factory.selectEngineType(for: .aac, configuration: configuration)

        XCTAssertEqual(storedPreference, .unsupported)
        XCTAssertEqual(engine, .avAudioEngine)
        XCTAssertEqual(
            preferences.string(forKey: preferenceKey),
            "FutureEngine",
            "An unsupported value is interpreted, not rewritten, during selection"
        )
    }

    func testMakeEngineCreatesTheSelectedAdapter() async throws {
        let factory = try AudioEngineFactory(preferences: makePreferences())
        let configuration = AudioEngineConfiguration(performanceMode: .efficiency)

        let engine = try await factory.makeEngine(for: .wav, configuration: configuration)

        XCTAssertTrue(engine is AVAudioEngineAdapter)
    }

    private func makePreferences() throws -> UserDefaults {
        let suiteName = "AudioEngineFactoryTests.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        preferences.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return preferences
    }
}
