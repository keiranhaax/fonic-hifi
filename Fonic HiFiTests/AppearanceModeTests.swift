@testable import Fonic_HiFi
import Foundation
import SwiftUI
import Testing

@Suite("Appearance Mode Tests")
struct AppearanceModeTests {
    @Test("Without a stored choice the app follows the system appearance")
    func defaultsToSystem() throws {
        try withIsolatedDefaults { defaults in
            #expect(AppearanceMode.initialValue(defaults: defaults) == .system)
        }
    }

    @Test("An explicit legacy Dark Mode choice carries forward")
    func legacyChoiceCarriesForward() throws {
        try withIsolatedDefaults { defaults in
            defaults.set(true, forKey: AppPreferenceKey.legacyDarkMode)
            #expect(AppearanceMode.initialValue(defaults: defaults) == .dark)

            defaults.set(false, forKey: AppPreferenceKey.legacyDarkMode)
            #expect(AppearanceMode.initialValue(defaults: defaults) == .system)
        }
    }

    @Test("The initial value only consults the legacy key")
    func storedAppearanceDoesNotChangeInitialValue() throws {
        try withIsolatedDefaults { defaults in
            defaults.set(AppearanceMode.light.rawValue, forKey: AppPreferenceKey.appearance)
            #expect(AppearanceMode.initialValue(defaults: defaults) == .system)
        }
    }

    @Test("Each mode forces its scheme, and System forces none")
    func colorSchemes() {
        #expect(AppearanceMode.system.colorScheme == nil)
        #expect(AppearanceMode.light.colorScheme == .light)
        #expect(AppearanceMode.dark.colorScheme == .dark)
    }

    @Test("Stored raw values stay stable")
    func storedRawValues() {
        #expect(AppearanceMode.allCases.map(\.rawValue) == ["system", "light", "dark"])
        #expect(AppearanceMode(rawValue: "dark") == .dark)
        #expect(AppearanceMode(rawValue: "sepia") == nil)
    }

    private func withIsolatedDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suiteName = "AppearanceModeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try body(defaults)
    }
}
