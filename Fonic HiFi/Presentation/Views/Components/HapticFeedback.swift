import SwiftUI

extension View {
    /// Plays `feedback` when `trigger` changes, but only while the Haptic
    /// Feedback setting is on. Use this instead of UIKit feedback generators
    /// so every haptic in the app honors the same setting.
    func hapticFeedback<Trigger: Equatable>(
        _ feedback: SensoryFeedback,
        trigger: Trigger
    ) -> some View {
        modifier(SettingGatedHapticFeedback(feedback: feedback, trigger: trigger))
    }
}

private struct SettingGatedHapticFeedback<Trigger: Equatable>: ViewModifier {
    @AppStorage(AppPreferenceKey.hapticFeedback) private var isEnabled = true

    let feedback: SensoryFeedback
    let trigger: Trigger

    func body(content: Content) -> some View {
        content.sensoryFeedback(feedback, trigger: trigger) { _, _ in
            isEnabled
        }
    }
}
