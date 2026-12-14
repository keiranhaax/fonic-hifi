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
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
                // The headline leads: larger than the copy under it, with the
                // warning mark the playback error banner uses.
                Label {
                    Text(content.headline)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .accessibilityHidden(true)
                }
                .font(.headline)
                Text(content.message)
                    .font(.footnote)
                Text(content.guidance)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)

            actions()
        }
        .padding(.horizontal, DesignTokens.Spacing.medium)
        .padding(.vertical, DesignTokens.Spacing.small)
        .glassSurface(cornerRadius: 24)
        .padding()
    }
}

extension RecoveryModeBanner where Actions == EmptyView {
    init(content: RecoveryBannerContent) {
        self.init(content: content) { EmptyView() }
    }
}

extension View {
    /// Shows a recovery banner while `isPresented`. It arrives and leaves
    /// the way the playback error banner does: sliding from the top, or at
    /// once with Reduce Motion.
    func recoveryBannerPresentation(isPresented: Bool) -> some View {
        modifier(RecoveryBannerPresentation(isPresented: isPresented))
    }
}

private struct RecoveryBannerPresentation: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let isPresented: Bool

    func body(content: Content) -> some View {
        // A container that stays in the tree is what lets the banner's
        // insertion and removal animate; an empty VStack takes no space.
        VStack(spacing: 0) {
            if isPresented {
                content
                    .transition(PlaybackErrorBanner.presentationTransition(reduceMotion: reduceMotion))
            }
        }
        .animation(PlaybackErrorBanner.presentationAnimation(reduceMotion: reduceMotion), value: isPresented)
    }
}

/// Shown after the audio system failed to start at launch, until playback
/// initializes: through Try Again, or through a later play command, which
/// retries initialization itself. `isReady` is not published, but every
/// successful retry is followed by a published change (the started track
/// or a playback error), which re-evaluates this view.
struct PlaybackStartupIssueBanner: View {
    /// Passed in rather than read from the environment: the app root places
    /// this banner in an inset outside the scope of its environment objects.
    @ObservedObject var audioService: AudioEngineFacade
    @Binding var isPresented: Bool
    let retry: () async -> Void

    @State private var isRetrying = false

    var body: some View {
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
        .recoveryBannerPresentation(isPresented: isPresented && !audioService.isReady)
        .onChange(of: audioService.isReady) { _, isReady in
            if isReady { isPresented = false }
        }
    }
}

struct RecoveryUnavailableView: View {
    let launchError: LaunchError?
    let fallbackError: DataManagerError?

    var body: some View {
        // At large text sizes or in landscape the copy is taller than the
        // screen, so it scrolls. When it fits, the minimum height keeps it
        // centered and the bounce stays off.
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 16) {
                    Spacer()

                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 44))
                        .symbolRenderingMode(.multicolor)

                    Text("Fonic HiFi Could Not Start")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)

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
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}
