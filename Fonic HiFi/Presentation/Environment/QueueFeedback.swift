import SwiftUI

/// A brief confirmation that an action took effect, or a notice that it did
/// not: tracks queued, a favorite changed, a playlist created.
struct QueueFeedbackMessage: Identifiable, Equatable {
    enum Kind: Equatable {
        case playNext
        case addToQueue
        case favorited
        case unfavorited
        /// The favorite change was not saved.
        case favoriteFailed
        case playlistCreated
        /// The track left the library but the app's copy of its file stayed.
        case fileNotDeleted

        /// A failure plays the error haptic instead of the success one.
        var isFailure: Bool {
            self == .favoriteFailed || self == .fileNotDeleted
        }

        var systemImage: String {
            switch self {
            case .playNext: "text.line.first.and.arrowtriangle.forward"
            case .addToQueue: "text.badge.plus"
            case .favorited: "heart.fill"
            case .unfavorited: "heart.slash"
            case .favoriteFailed: "exclamationmark.triangle.fill"
            case .playlistCreated: "music.note.list"
            case .fileNotDeleted: "exclamationmark.triangle.fill"
            }
        }
    }

    let id = UUID()
    let kind: Kind
    /// The track's title, a track count for several tracks, or the
    /// playlist's name.
    let subject: String

    var headline: String {
        switch kind {
        case .playNext: String(localized: "Playing Next")
        case .addToQueue: String(localized: "Added to Queue")
        case .favorited: String(localized: "Added to Favorites")
        case .unfavorited: String(localized: "Removed from Favorites")
        case .favoriteFailed: String(localized: "Couldn't Update Favorite")
        case .playlistCreated: String(localized: "Playlist Created")
        case .fileNotDeleted: String(localized: "File Not Deleted")
        }
    }

    /// What VoiceOver announces.
    var announcement: String {
        String(localized: "\(headline): \(subject)")
    }
}

/// Stands for one sheet that shows feedback, for as long as its view lives.
final class FeedbackSheetToken {}

/// Holds the latest confirmation. The root view owns it; `QueueCommands`,
/// `TrackFavorites` and the root view's own actions post to it, so every
/// screen gives the same feedback. The root view shows it, unless a sheet
/// carrying `sheetFeedback()` is open: that sheet covers the root view, so
/// the topmost such sheet shows it instead.
@MainActor
final class QueueFeedbackCenter: ObservableObject {
    @Published private(set) var message: QueueFeedbackMessage?
    /// Counts posts. The haptic and the announcement follow this, not the
    /// message, which also changes when it dismisses itself.
    @Published private(set) var postCount = 0
    /// The open sheets that show feedback themselves, in the order they
    /// opened. The last one is on top; with none open the root view presents.
    /// They are held weakly: a sheet whose view is gone no longer counts,
    /// so a disappearance SwiftUI never reported cannot leave the root view
    /// silent for the rest of the session.
    @Published private var sheetPresenters: [SheetPresenter] = []

    private struct SheetPresenter {
        weak var token: FeedbackSheetToken?
    }

    func post(_ kind: QueueFeedbackMessage.Kind, subject: String) {
        message = QueueFeedbackMessage(kind: kind, subject: subject)
        postCount &+= 1
    }

    func dismiss(_ id: UUID) {
        guard message?.id == id else { return }
        message = nil
    }

    /// A sheet that shows feedback came on screen. Appearing again, as a
    /// sheet does when a cover above it closes, keeps its place.
    func sheetAppeared(_ presenter: FeedbackSheetToken) {
        guard !sheetPresenters.contains(where: { $0.token === presenter }) else { return }
        // A confirmation still on screen belongs to the view underneath; the
        // new sheet would otherwise show it again for a fresh interval. A
        // failure stays, so the listener still gets to read it.
        if message?.kind.isFailure != true { message = nil }
        sheetPresenters.removeAll { $0.token == nil }
        sheetPresenters.append(SheetPresenter(token: presenter))
    }

    func sheetDisappeared(_ presenter: FeedbackSheetToken) {
        sheetPresenters.removeAll { $0.token == nil || $0.token === presenter }
    }

    /// Whether `presenter` is the one the listener sees: the last sheet to
    /// open, or the root view (`nil`) while no such sheet is open. Only that
    /// presenter shows a message, plays its haptic and announces it.
    func isTopmost(_ presenter: FeedbackSheetToken?) -> Bool {
        sheetPresenters.last { $0.token != nil }?.token === presenter
    }
}

private struct QueueFeedbackKey: EnvironmentKey {
    static let defaultValue: QueueFeedbackCenter? = nil
}

extension EnvironmentValues {
    /// Set by the root view.
    var queueFeedback: QueueFeedbackCenter? {
        get { self[QueueFeedbackKey.self] }
        set { self[QueueFeedbackKey.self] = newValue }
    }
}

/// Play Next and Add to Queue with their confirmation, so the queue never
/// changes silently.
@MainActor
enum QueueCommands {
    static func playNext(_ track: Track, audioEngine: AudioEngineFacade, feedback: QueueFeedbackCenter?) {
        audioEngine.enqueueNext(track)
        feedback?.post(.playNext, subject: track.title)
    }

    static func addToQueue(_ tracks: [Track], audioEngine: AudioEngineFacade, feedback: QueueFeedbackCenter?) {
        guard let first = tracks.first else { return }
        audioEngine.enqueue(tracks)
        let subject = tracks.count == 1
            ? first.title
            : LocalizedFormatters.trackCount(tracks.count, locale: .current)
        feedback?.post(.addToQueue, subject: subject)
    }
}

/// One presenter's confirmation: a haptic gated by the Haptic Feedback
/// setting, a VoiceOver announcement, and a brief message that
/// never takes taps and leaves after three seconds, long enough to read a
/// track title. The root view and every `sheetFeedback()` sheet carry one,
/// and only the topmost acts, so a message is never shown behind a sheet,
/// felt twice or announced twice.
struct QueueFeedbackPresenter: ViewModifier {
    @ObservedObject var center: QueueFeedbackCenter
    /// The sheet this presenter belongs to, or `nil` for the root view.
    var presenter: FeedbackSheetToken?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .headline) private var barClearance: CGFloat = 64
    /// The haptics follow these, which only the topmost presenter advances.
    @State private var confirmations = 0
    @State private var failures = 0

    private var shownMessage: QueueFeedbackMessage? {
        center.isTopmost(presenter) ? center.message : nil
    }

    private var feedback: some View {
        ZStack {
            if let message = shownMessage {
                QueueFeedbackBanner(message: message)
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: presenter == nil ? -8 : 8)))
                    .task(id: message.id) {
                        guard (try? await Task.sleep(for: .seconds(3))) != nil else { return }
                        center.dismiss(message.id)
                    }
            }
        }
        // A confirmation must not animate the list or playback controls behind it.
        .animation(reduceMotion ? nil : DesignTokens.Animation.feedback, value: shownMessage?.id)
    }

    func body(content: Content) -> some View {
        Group {
            if presenter == nil {
                content.overlay(alignment: .top) {
                    feedback.padding(.top, barClearance)
                }
            } else {
                content.safeAreaInset(edge: .bottom, spacing: 0) {
                    feedback.padding(.bottom, DesignTokens.Spacing.small)
                }
            }
        }
            .hapticFeedback(.success, trigger: confirmations)
            .hapticFeedback(.error, trigger: failures)
            .onChange(of: center.postCount) {
                guard center.isTopmost(presenter), let message = center.message else { return }
                if message.kind.isFailure {
                    failures &+= 1
                } else {
                    confirmations &+= 1
                }
                AccessibilityNotification.Announcement(message.announcement).post()
            }
    }
}

private struct QueueFeedbackBanner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let message: QueueFeedbackMessage

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: message.kind.systemImage)
                .font(.body.weight(.semibold))
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: message.headline)
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: message.subject)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentTransition(reduceMotion ? .identity : .opacity)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassSurface(cornerRadius: 24)
        .padding(.top, DesignTokens.Spacing.small)
        .padding(.horizontal)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("QueueFeedbackBanner")
    }
}
