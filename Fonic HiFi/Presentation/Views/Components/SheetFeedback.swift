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
    }
}

/// The playback error banner for one feedback presenter, the root view or a
/// sheet, in a top safe-area inset. Only the topmost presenter shows it: a
/// second banner behind a sheet would move the covered screen for nothing.
struct PlaybackErrorPresenter: ViewModifier {
    @ObservedObject var center: QueueFeedbackCenter
    /// The sheet this presenter belongs to, or `nil` for the root view.
    var presenter: FeedbackSheetToken?
    let accessibilityIdentifier: String
    @EnvironmentObject private var audioEngine: AudioEngineFacade

    func body(content: Content) -> some View {
        content.playbackErrorInset(
            center.isTopmost(presenter) ? audioEngine.playbackError : nil,
            accessibilityIdentifier: accessibilityIdentifier,
            dismiss: { id in audioEngine.dismissPlaybackControlError(id: id) }
        )
    }
}
