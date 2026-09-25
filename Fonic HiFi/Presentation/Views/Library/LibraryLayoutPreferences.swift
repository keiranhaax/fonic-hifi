import Foundation

/// The two presentations available for each Library section.
enum LibraryViewMode: String, CaseIterable, Hashable, Sendable {
    case standard
    case artwork

    var title: String {
        switch self {
        case .standard:
            "Default"
        case .artwork:
            "Artwork"
        }
    }
}
/// Stable UserDefaults keys for Library presentation state.
///
/// Keep these keys centralized: the view stores raw values through
/// `@AppStorage`, while this type prevents per-section key drift.
enum LibraryLayoutPreferenceKey {
    static let viewModeTracks = "library.viewMode.tracks"
    static let viewModeAlbums = "library.viewMode.albums"
    static let viewModeArtists = "library.viewMode.artists"
    static let viewModePlaylists = "library.viewMode.playlists"

    static let gridColumnsTracks = "library.gridColumns.tracks"
    static let gridColumnsAlbums = "library.gridColumns.albums"
    static let gridColumnsArtists = "library.gridColumns.artists"
    static let gridColumnsPlaylists = "library.gridColumns.playlists"

    static func viewModeKey(for section: LibraryViewModel.Section) -> String {
        switch section {
        case .tracks:
            viewModeTracks
        case .albums:
            viewModeAlbums
        case .artists:
            viewModeArtists
        case .playlists:
            viewModePlaylists
        }
    }

    static func gridColumnsKey(for section: LibraryViewModel.Section) -> String {
        switch section {
        case .tracks:
            gridColumnsTracks
        case .albums:
            gridColumnsAlbums
        case .artists:
            gridColumnsArtists
        case .playlists:
            gridColumnsPlaylists
        }
    }
}
