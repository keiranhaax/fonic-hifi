import SwiftUI

extension View {
    /// Shows queue and favorite confirmations and playback errors inside a
    /// sheet, which covers the root view's. One line on the sheet's
    /// outermost view, its navigation stack, is all a new sheet needs.
    ///
    /// While the sheet is open it is the topmost presenter: the root view
    /// and any sheet beneath it stay quiet, so each message is shown, felt
    /// and announced once.
    func sheetFeedback() -> some View {
        modifier(SheetFeedback())
    }
}

private struct SheetFeedback: ViewModifier {
    @Environment(\.queueFeedback) private var shared
    /// Stands in where no root view supplied a center, such as a preview,
    /// so the sheet still shows playback errors.
    @StateObject private var standalone = QueueFeedbackCenter()
    @State private var presenter = FeedbackSheetToken()

    func body(content: Content) -> some View {
        let center = shared ?? standalone
        content
            .modifier(QueueFeedbackPresenter(center: center, presenter: presenter))
            .modifier(
                PlaybackErrorPresenter(
                    center: center,
                    presenter: presenter,
                    accessibilityIdentifier: "SheetPlaybackErrorBanner"
                )
            )
            .onAppear { center.sheetAppeared(presenter) }
            .onDisappear { center.sheetDisappeared(presenter) }
            // Each sheet is its own presentation; see uiTestAccessibilityTextPreview().
            .uiTestAccessibilityTextPreview()
    }
}

/// The playback error banner for one feedback presenter, the root view or a
/// sheet. Only the topmost presenter shows it: a second banner behind a sheet
/// would move the covered screen for nothing. A sheet takes it in a top
/// safe-area inset; the root view stacks it above its tabs, whose navigation
/// bars an inset did not move.
struct PlaybackErrorPresenter: ViewModifier {
    @ObservedObject var center: QueueFeedbackCenter
    /// The sheet this presenter belongs to, or `nil` for the root view.
    var presenter: FeedbackSheetToken?
    let accessibilityIdentifier: String
    @EnvironmentObject private var audioEngine: AudioEngineFacade

    func body(content: Content) -> some View {
        let error = center.isTopmost(presenter) ? audioEngine.playbackError : nil
        let dismiss: (UUID) -> Void = { id in audioEngine.dismissPlaybackControlError(id: id) }
        if presenter == nil {
            content.playbackErrorStack(error, accessibilityIdentifier: accessibilityIdentifier, dismiss: dismiss)
        } else {
            content.playbackErrorInset(error, accessibilityIdentifier: accessibilityIdentifier, dismiss: dismiss)
        }
    }
}
