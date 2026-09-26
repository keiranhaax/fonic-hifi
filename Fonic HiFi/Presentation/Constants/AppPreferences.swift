import SwiftUI

/// UserDefaults keys for presentation preferences that Settings writes and
/// other views honor. Keeping them here prevents a toggle from silently
/// drifting away from the views that read it.
enum AppPreferenceKey {
    static let appearance = "appearanceMode"
    /// Replaced by `appearance`; read only to carry an explicit old choice forward.
    static let legacyDarkMode = "darkModeEnabled"
    static let hapticFeedback = "enableHapticFeedback"
    static let showFileExtensions = "showFileExtensions"
    static let nowPlayingAnimations = "showNowPlayingAnimation"
    static let artworkTheming = "artworkThemingEnabled"
    static let artworkThemingInLightMode = "artworkThemingLightMode"
}

/// The app-wide appearance choice shown in Settings.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: Self { self }

    /// The scheme to force, or `nil` to follow the system setting.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// The mode to use when no appearance has been stored yet. An explicit
    /// choice made with the old Dark Mode switch carries forward: on meant
    /// dark, off meant follow the system. Otherwise the app follows the system.
    static func initialValue(defaults: UserDefaults = .standard) -> Self {
        guard defaults.object(forKey: AppPreferenceKey.legacyDarkMode) != nil else {
            return .system
        }
        return defaults.bool(forKey: AppPreferenceKey.legacyDarkMode) ? .dark : .system
    }
}
