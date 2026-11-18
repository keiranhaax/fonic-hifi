import Foundation
import SwiftUI

/// The Home header's time-of-day line. The hour boundaries come from
/// `ListeningPatternAnalyzer`, the same table the recommendations use, so the
/// header and the For You mix always describe the same part of the day.
enum HomeGreeting {
    static func timePeriod(
        at date: Date,
        calendar: Calendar = .current
    ) -> ListeningPatternAnalyzer.TimePeriod {
        ListeningPatternAnalyzer.timePeriod(for: calendar.component(.hour, from: date))
    }

    static func title(at date: Date, calendar: Calendar = .current) -> LocalizedStringResource {
        title(for: timePeriod(at: date, calendar: calendar))
    }

    static func title(for period: ListeningPatternAnalyzer.TimePeriod) -> LocalizedStringResource {
        switch period {
        case .morning:
            LocalizedStringResource("Good morning", comment: "Home header from 5 AM until noon")
        case .afternoon:
            LocalizedStringResource("Good afternoon", comment: "Home header from noon until 5 PM")
        case .evening:
            LocalizedStringResource("Good evening", comment: "Home header from 5 PM until 9 PM")
        case .lateNight:
            LocalizedStringResource("Late-night listening", comment: "Home header from 9 PM until 5 AM")
        }
    }
}

/// Recent additions split between the spotlight and the shelf below it, so a
/// track is featured once instead of in both places.
struct HomeRecentAdditions {
    let spotlight: [Track]
    let shelf: [Track]

    init(tracks: [Track], spotlightLimit: Int) {
        let count = min(max(spotlightLimit, 0), tracks.count)
        spotlight = Array(tracks.prefix(count))
        shelf = Array(tracks.dropFirst(count))
    }

    /// Standard sizes page through several spotlight cards; accessibility
    /// sizes show one full-width card, so the shelf starts at the second track.
    static func spotlightLimit(isAccessibilitySize: Bool) -> Int {
        isAccessibilitySize ? 1 : 5
    }
}

/// A playable "Made for You" collection. Each kind draws on its own library
/// set; an empty set hides its card instead of borrowing another shelf's tracks.
struct HomeCollection: Identifiable {
    enum Kind {
        case mix
        case favorites
        case rediscover
    }

    let kind: Kind
    let tracks: [Track]

    var id: Kind {
        kind
    }

    var title: LocalizedStringKey {
        switch kind {
        case .mix: "My Mix"
        case .favorites: "Favorites"
        case .rediscover: "Rediscover"
        }
    }

    var subtitle: LocalizedStringKey {
        switch kind {
        case .mix: "Your most played"
        case .favorites: "Tracks you love"
        case .rediscover: "Worth another listen"
        }
    }

    /// Home shows these sets only here: no other section repeats most played,
    /// favorite, or rediscover tracks.
    static func madeForYou(
        mostListened: [Track],
        favorites: [Track],
        rediscover: [Track]
    ) -> [HomeCollection] {
        [
            HomeCollection(kind: .mix, tracks: mostListened),
            HomeCollection(kind: .favorites, tracks: favorites),
            HomeCollection(kind: .rediscover, tracks: rediscover),
        ].filter { !$0.tracks.isEmpty }
    }
}

/// What the For You card shows while a new recommendation is generated.
enum HomeGreetingCard {
    /// Keeps the current card when the model will refresh it, with `keptTracks`
    /// (its tracks read again) so a deleted track drops out; falls back to the
    /// local mix when there is no card, none of its tracks remain, or the model
    /// cannot run.
    static func interim<TrackValue>(
        current: TimeBasedGreeting?,
        keptTracks: [TrackValue],
        local: TimeBasedGreeting,
        localTracks: [TrackValue],
        modelAvailable: Bool
    ) -> (greeting: TimeBasedGreeting?, tracks: [TrackValue]) {
        if modelAvailable, let current, !keptTracks.isEmpty {
            return (current, keptTracks)
        }
        return (localTracks.isEmpty ? nil : local, localTracks)
    }
}

/// Copy for the For You card. The header already carries the time of day, so
/// the card describes the mix instead of repeating the greeting.
struct HomeRecommendationCopy {
    let title: String
    let subtitle: String
    /// Marks copy or picks that came from the on-device model.
    let isGeneratedOnDevice: Bool
    let accessibilityValue: String

    init(
        greeting: TimeBasedGreeting,
        trackCount: Int,
        locale: Locale = .current,
        bundle: Bundle = .main
    ) {
        let isGeneratedOnDevice = greeting.source == .onDeviceModel
        let mood = greeting.moodDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        // Model output is shown as generated. The local fallback carries fixed
        // English copy, so its localized equivalent is shown instead.
        let title = isGeneratedOnDevice && !mood.isEmpty
            ? mood
            : String(
                localized: "A mix from your library",
                bundle: bundle,
                locale: locale,
                comment: "Title of the Home recommendations card built from the local library"
            )
        let subtitle = LocalizedFormatters.trackCount(trackCount, locale: locale, bundle: bundle)
        let generatedNote = String(
            localized: "Generated on device",
            bundle: bundle,
            locale: locale,
            comment: "Marks Home recommendations chosen or described by the on-device model"
        )

        self.title = title
        self.subtitle = subtitle
        self.isGeneratedOnDevice = isGeneratedOnDevice
        accessibilityValue = ([title, subtitle] + (isGeneratedOnDevice ? [generatedNote] : []))
            .joined(separator: ", ")
    }
}
