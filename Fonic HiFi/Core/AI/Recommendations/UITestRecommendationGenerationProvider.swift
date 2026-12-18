#if DEBUG
import Foundation

/// The UI tests' mix provider, compiled in DEBUG only. Every launch with
/// `-UITestPreviewData` reports the model unavailable, so the UI tests that
/// land on Home see the same local tiles on every Mac. `-UITestGeneratedMix`
/// reports it available instead, seeds five more tracks and answers with fixed
/// picks and a mood. The argument after it chooses how: `ready` (the default)
/// answers at once, `delayed` after a pause that shows the placeholder, and
/// `failing` throws after the same pause.
@MainActor
final class UITestRecommendationGenerationProvider: RecommendationGenerationProviding {
    enum Mode: String {
        case ready
        case delayed
        case failing
    }

    struct InjectedFailure: Error {}

    static let launchArgument = "-UITestGeneratedMix"
    /// The seeded tracks the provider picks, in its order.
    static let pickedTitles = ["Mix Track 3", "Mix Track 1", "Mix Track 5", "Mix Track 2", "Mix Track 4"]
    static let mood = "Night Drive"

    private let mode: Mode

    init(mode: Mode) {
        self.mode = mode
    }

    /// The mode a launch asks for, or `nil` without the argument.
    static func mode(in arguments: [String]) -> Mode? {
        guard let index = arguments.firstIndex(of: launchArgument) else { return nil }
        let next = arguments.index(after: index)
        guard next < arguments.endIndex else { return .ready }
        return Mode(rawValue: arguments[next]) ?? .ready
    }

    func generateGreeting(prompt: String) async throws -> GeneratedTimeBasedGreeting {
        if mode != .ready {
            try await Task.sleep(for: .seconds(6))
        }
        if mode == .failing {
            throw InjectedFailure()
        }
        return GeneratedTimeBasedGreeting(
            candidateTokens: Self.pickedTitles.compactMap { Self.token(forTitle: $0, in: prompt) },
            moodDescription: Self.mood
        )
    }

    /// The token the prompt offers for a seeded title. Each candidate line
    /// reads "- T01: title=…; artist=…", so the picks hold whatever order
    /// the candidates arrive in.
    private static func token(forTitle title: String, in prompt: String) -> String? {
        for line in prompt.split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("- "), let colon = line.firstIndex(of: ":") else { continue }
            if line[colon...].hasPrefix(": title=\(title);") {
                return String(line[line.index(line.startIndex, offsetBy: 2) ..< colon])
            }
        }
        return nil
    }
}

/// Preview launches default to manual creation unless the generated playlist
/// fixture is explicitly selected. DEBUG only.
struct UITestUnavailablePlaylistModel: PlaylistModelProviding {
    static func forLaunch(arguments: [String]) -> UITestUnavailablePlaylistModel? {
        arguments.contains("-UITestPreviewData") ? UITestUnavailablePlaylistModel() : nil
    }

    func availability() async -> PlaylistModelAvailability {
        .unavailable
    }

    func promptCapacity(for call: PlaylistModelCall) async throws -> Int {
        throw PlaylistGenerationError.unavailable(.unavailable)
    }

    func tokenCount(for prompt: String) async throws -> Int {
        throw PlaylistGenerationError.unavailable(.unavailable)
    }

    func interpret(_ prompt: String) async throws -> GeneratedPlaylist {
        throw PlaylistGenerationError.unavailable(.unavailable)
    }

    func rank(_ prompt: String) async throws -> GeneratedPlaylistOrder {
        throw PlaylistGenerationError.unavailable(.unavailable)
    }
}

extension RecommendationService {
    /// The service a UI-test launch uses, or `nil` outside `-UITestPreviewData`.
    static func uiTestService(launchArguments arguments: [String]) -> RecommendationService? {
        guard arguments.contains("-UITestPreviewData") else { return nil }
        let mode = UITestRecommendationGenerationProvider.mode(in: arguments)
        return RecommendationService(
            availabilityCheck: { mode != nil },
            // Never asked while the model is reported unavailable.
            generationProviderFactory: { UITestRecommendationGenerationProvider(mode: mode ?? .failing) }
        )
    }
}
#endif
