import Foundation

/// The two presentations available for each Library section.
enum LibraryViewMode: String, CaseIterable, Hashable, Sendable {
    case standard
    case artwork

    var title: LocalizedStringResource {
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

    static let sortTracks = "library.sort.tracks"
    static let sortAlbums = "library.sort.albums"
    static let sortArtists = "library.sort.artists"
    static let sortPlaylists = "library.sort.playlists"

    static func sortKey(for section: LibraryViewModel.Section) -> String {
        switch section {
        case .tracks: sortTracks
        case .albums: sortAlbums
        case .artists: sortArtists
        case .playlists: sortPlaylists
        }
    }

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

/// The Library's sort choice per section, kept across launches like the view
/// mode and column count. Search keeps its own title sort and does not use it.
struct LibrarySortPreferences {
    let defaults: UserDefaults

    /// The saved sort, when it is still offered for the section.
    func sort(for section: LibraryViewModel.Section) -> LibrarySortOption? {
        guard let raw = defaults.string(forKey: LibraryLayoutPreferenceKey.sortKey(for: section)),
              let option = LibrarySortOption(rawValue: raw),
              LibrarySortOption.options(for: section.librarySection).contains(option)
        else { return nil }
        return option
    }

    func setSort(_ option: LibrarySortOption, for section: LibraryViewModel.Section) {
        defaults.set(option.rawValue, forKey: LibraryLayoutPreferenceKey.sortKey(for: section))
    }
}
