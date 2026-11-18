import SwiftUI

/// A confirmation that tracks went into the queue.
struct QueueFeedbackMessage: Identifiable, Equatable {
    enum Kind: Equatable {
        case playNext
        case addToQueue
    }

    let id = UUID()
    let kind: Kind
    /// The track's title, or a track count for several tracks.
    let subject: String

    var headline: String {
        switch kind {
        case .playNext: String(localized: "Playing Next")
        case .addToQueue: String(localized: "Added to Queue")
        }
    }

    /// What VoiceOver announces.
    var announcement: String {
        String(localized: "\(headline): \(subject)")
    }
}

/// Holds the latest queue confirmation. The root view owns it and shows it;
/// `QueueCommands` posts to it, so every screen that queues through them
/// gets the same feedback.
@MainActor
final class QueueFeedbackCenter: ObservableObject {
    @Published private(set) var message: QueueFeedbackMessage?
    /// Counts posts. The haptic and the announcement follow this, not the
    /// message, which also changes when it dismisses itself.
    @Published private(set) var postCount = 0

    func post(_ kind: QueueFeedbackMessage.Kind, subject: String) {
        message = QueueFeedbackMessage(kind: kind, subject: subject)
        postCount &+= 1
    }

    func dismiss(_ id: UUID) {
        guard message?.id == id else { return }
        message = nil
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

/// The root view's queue confirmation: a haptic gated by the Haptic
/// Feedback setting, a VoiceOver announcement, and a brief message at the
/// top that never takes taps and leaves after three seconds, long enough to
/// read a track title.
struct QueueFeedbackPresenter: ViewModifier {
    @ObservedObject var center: QueueFeedbackCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let message = center.message {
                    QueueFeedbackBanner(message: message)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                        .task(id: message.id) {
                            guard (try? await Task.sleep(for: .seconds(3))) != nil else { return }
                            center.dismiss(message.id)
                        }
                }
            }
            .animation(reduceMotion ? nil : .snappy, value: center.message?.id)
            .hapticFeedback(.success, trigger: center.postCount)
            .onChange(of: center.postCount) {
                guard let message = center.message else { return }
                AccessibilityNotification.Announcement(message.announcement).post()
            }
    }
}

private struct QueueFeedbackBanner: View {
    let message: QueueFeedbackMessage

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: message.kind == .playNext ? "text.line.first.and.arrowtriangle.forward" : "text.badge.plus")
                .font(.body.weight(.semibold))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: message.headline)
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: message.subject)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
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
