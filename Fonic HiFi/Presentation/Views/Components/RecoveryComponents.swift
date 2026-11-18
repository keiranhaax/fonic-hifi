import SwiftUI

/// What a recovery banner says. The copy lives here rather than in the data
/// layer so it is localized and matches what the fallback store can do: it
/// is always empty, and nothing can be imported or saved to it.
struct RecoveryBannerContent: Equatable {
    let headline: LocalizedStringResource
    let message: LocalizedStringResource
    let guidance: LocalizedStringResource

    static func libraryFallback(mode: DataManager.ImportRecoveryMode) -> Self {
        let message: LocalizedStringResource = switch mode {
        case .ephemeralStorage:
            "Fonic HiFi couldn't open your music library, so it is showing an empty temporary library."
        case .readOnly:
            "Fonic HiFi couldn't open your music library, so it is showing an empty library that can't be changed."
        }
        return Self(
            headline: "Library Unavailable",
            message: message,
            guidance: """
            Importing music and changing playlists are off until your library opens. \
            Restart Fonic HiFi after freeing storage space or installing an update.
            """
        )
    }

    /// The audio system failing to start says nothing about storage, and a
    /// later play command or Try Again can still start it.
    static let playbackStartupFailed = Self(
        headline: "Playback Couldn't Start",
        message: "The audio system didn't start. Your library is still available.",
        guidance: "Fonic HiFi tries again when you play a track."
    )
}

/// Why a library action is turned off in recovery mode, shown beside the
/// disabled control.
enum RecoveryActionReason {
    static let importUnavailable: LocalizedStringResource =
        "Importing is off because your music library couldn't be opened."
    static let playlistsUnavailable: LocalizedStringResource =
        "New playlists are off because your music library couldn't be opened."
}

struct RecoveryModeBanner<Actions: View>: View {
    let content: RecoveryBannerContent
    @ViewBuilder let actions: () -> Actions

    init(content: RecoveryBannerContent, @ViewBuilder actions: @escaping () -> Actions) {
        self.content = content
        self.actions = actions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                Text(content.headline)
                    .font(.caption.bold())
                Text(content.message)
                    .font(.footnote)
                Text(content.guidance)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)

            actions()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glassSurface(cornerRadius: 24)
        .padding()
    }
}

extension RecoveryModeBanner where Actions == EmptyView {
    init(content: RecoveryBannerContent) {
        self.init(content: content) { EmptyView() }
    }
}

/// Shown after the audio system failed to start at launch, until playback
/// initializes: through Try Again, or through a later play command, which
/// retries initialization itself. `isReady` is not published, but every
/// successful retry is followed by a published change (the started track
/// or a playback error), which re-evaluates this view.
struct PlaybackStartupIssueBanner: View {
    /// Passed in rather than read from the environment: the app root places
    /// this banner in an overlay outside the scope of its environment objects.
    @ObservedObject var audioService: AudioEngineFacade
    @Binding var isPresented: Bool
    let retry: () async -> Void

    @State private var isRetrying = false

    var body: some View {
        Group {
            if isPresented, !audioService.isReady {
                RecoveryModeBanner(content: .playbackStartupFailed) {
                    Button {
                        Task {
                            isRetrying = true
                            await retry()
                            isRetrying = false
                        }
                    } label: {
                        Text(isRetrying ? "Trying…" : "Try Again")
                            .frame(minHeight: 44)
                    }
                    .disabled(isRetrying)
                    .accessibilityIdentifier("PlaybackStartupRetryButton")
                }
            }
        }
        .onChange(of: audioService.isReady) { _, isReady in
            if isReady { isPresented = false }
        }
    }
}

struct RecoveryUnavailableView: View {
    let launchError: LaunchError?
    let fallbackError: DataManagerError?

    var body: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 44))
                .symbolRenderingMode(.multicolor)

            Text("Fonic HiFi Could Not Start")
                .font(.title2.bold())

            VStack(alignment: .leading, spacing: 8) {
                if let message = launchError?.message {
                    Text(message)
                }

                if let fallbackError {
                    Text(fallbackError.localizedDescription)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Text("Please restart the app after verifying that storage is available and data permissions are granted.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)

            Spacer()
        }
        .padding()
    }
}
