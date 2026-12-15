import SwiftUI
import UIKit

/// A vertical pan stays available to the native zoom dismissal or scrolling.
struct PlaybackPanGesture: UIGestureRecognizerRepresentable {
    enum Phase {
        case changed(translation: CGPoint, began: Bool)
        case ended(velocity: CGPoint)
        case cancelled
    }

    let leftOnly: Bool
    let onPhase: (Phase) -> Void

    func makeCoordinator(converter _: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(leftOnly: leftOnly)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed, .ended:
            // UIKit can deliver the last movement with the release.
            let translation = context.converter.localTranslation ?? recognizer.translation(in: recognizer.view)
            onPhase(.changed(translation: translation, began: recognizer.state == .began))
            if recognizer.state == .ended {
                onPhase(.ended(velocity: recognizer.velocity(in: recognizer.view)))
            }
        case .cancelled, .failed:
            onPhase(.cancelled)
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let leftOnly: Bool

        init(leftOnly: Bool) {
            self.leftOnly = leftOnly
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let translation = pan.translation(in: pan.view)
            let velocity = pan.velocity(in: pan.view)
            if leftOnly {
                return CoverSwipe.begins(translation: translation, velocity: velocity)
            }
            return CustomProgressSlider.beginsScrub(translation: translation, velocity: velocity)
        }

        // Decide the axis before a competing scroll or dismissal pan takes over.
        func gestureRecognizer(
            _: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIPanGestureRecognizer
        }
    }
}
