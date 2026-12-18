// Fonic HiFi/Core/AI/Recommendations/ListeningPatternAnalyzer.swift
import Foundation

/// Analyzes listening patterns to build context for Foundation Models
public enum ListeningPatternAnalyzer {

    // MARK: - Time Period

    public enum TimePeriod: String, Sendable {
        case morning
        case afternoon
        case evening
        case lateNight

        public var greeting: String {
            switch self {
            case .morning: return "Good Morning"
            case .afternoon: return "Good Afternoon"
            case .evening: return "Good Evening"
            case .lateNight: return "Late Night"
            }
        }

        public var moodHint: String {
            switch self {
            case .morning: return "energizing, uplifting, fresh start"
            case .afternoon: return "focused, productive, steady rhythm"
            case .evening: return "relaxing, mellow, unwinding"
            case .lateNight: return "calm, ambient, introspective"
            }
        }
    }

    /// Determine time period from hour (0-23)
    public static func timePeriod(for hour: Int) -> TimePeriod {
        switch hour {
        case 5..<12: return .morning
        case 12..<17: return .afternoon
        case 17..<21: return .evening
        default: return .lateNight
        }
    }

    /// Get current time period
    public static var currentTimePeriod: TimePeriod {
        let hour = Calendar.current.component(.hour, from: Date())
        return timePeriod(for: hour)
    }

    // MARK: - Context Building

    /// Build a natural language context string from listening sessions
    public static func buildContext(from sessions: [ListeningSessionData]) -> String {
        guard !sessions.isEmpty else {
            return "No listening history available yet."
        }

        // Analyze time patterns
        let morningCount = sessions.filter { (5..<12).contains($0.hourOfDay) }.count
        let afternoonCount = sessions.filter { (12..<17).contains($0.hourOfDay) }.count
        let eveningCount = sessions.filter { (17..<21).contains($0.hourOfDay) }.count
        let nightCount = sessions.filter { !(5..<21).contains($0.hourOfDay) }.count

        // Analyze completion patterns
        let completedCount = sessions.filter { $0.wasCompleted }.count
        let skippedCount = sessions.filter { $0.wasSkipped }.count
        let avgCompletion = sessions.map(\.completionPercentage).reduce(0, +) / Double(sessions.count)

        // Analyze day patterns
        let weekdayCount = sessions.filter { (2...6).contains($0.dayOfWeek) }.count
        let weekendCount = sessions.count - weekdayCount

        // Shares rounded to tens: one more play rarely changes the summary,
        // so it rarely changes the prompt the recommendation cache keys on.
        var context = "User listening patterns:\n"
        context += "- Prefers \(dominantTimePeriod(morning: morningCount, afternoon: afternoonCount, evening: eveningCount, night: nightCount)) listening\n"
        context += "- Average completion: about \(roundedToTen(avgCompletion * 100))%\n"
        context += "- Completed about \(roundedShare(completedCount, of: sessions.count))% of recent tracks, "
            + "skipped about \(roundedShare(skippedCount, of: sessions.count))%\n"
        context += "- \(weekdayCount > weekendCount ? "Mostly weekday" : "Mostly weekend") listener\n"

        return context
    }

    private static func roundedToTen(_ percent: Double) -> Int {
        Int((percent / 10).rounded()) * 10
    }

    private static func roundedShare(_ count: Int, of total: Int) -> Int {
        roundedToTen(Double(count) / Double(max(total, 1)) * 100)
    }

    private static func dominantTimePeriod(morning: Int, afternoon: Int, evening: Int, night: Int) -> String {
        let max = max(morning, afternoon, evening, night)
        switch max {
        case morning: return "morning"
        case afternoon: return "afternoon"
        case evening: return "evening"
        default: return "late night"
        }
    }

    // MARK: - Track Context

    /// Build context about available tracks for the model
    static func buildTrackContext(
        candidates: [RecommendationPromptCandidate],
        recentlyPlayedTrackIDs: Set<UUID>
    ) -> String {
        var context = "Candidate tracks (return only the token at the start of each line):\n"
        for candidate in candidates {
            let genre = candidate.genre.flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown"
            let year = candidate.year.map(String.init) ?? "Unknown"
            let favorite = candidate.isFavorite ? "yes" : "no"
            let recentlyPlayed = recentlyPlayedTrackIDs.contains(candidate.trackID) ? "yes" : "no"
            let fields = [
                "title=\(candidate.title)",
                "artist=\(candidate.artist)",
                "album=\(candidate.album)",
                "genre=\(genre)",
                "year=\(year)",
                "favorite=\(favorite)",
                "plays=\(playCountBucket(candidate.playCount))",
                "lastPlayed=\(recencyDescription(for: candidate.lastPlayed))",
                "recentlyPlayed=\(recentlyPlayed)",
            ]
            context += "- \(candidate.token): \(fields.joined(separator: "; "))\n"
        }
        return context
    }

    /// Play counts in a few buckets, so one more play rarely changes the prompt.
    static func playCountBucket(_ playCount: Int) -> String {
        switch playCount {
        case ..<1: "0"
        case 1 ..< 5: "1-4"
        case 5 ..< 20: "5-19"
        default: "20+"
        }
    }

    private static func recencyDescription(for date: Date?) -> String {
        guard let date else { return "never" }

        let elapsedDays = max(0, Int(Date().timeIntervalSince(date) / 86_400))
        switch elapsedDays {
        case 0: return "today"
        case 1 ... 7: return "within 7 days"
        case 8 ... 30: return "within 30 days"
        default: return "more than 30 days ago"
        }
    }
}
