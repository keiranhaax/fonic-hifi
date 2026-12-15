import Foundation

/// A pending swipe belongs to one queue entry, even if the same song repeats.
struct CoverSwipe {
    let entryID: UUID
    let trackID: UUID
    let width: CGFloat
    var translation: CGPoint

    static func begins(translation: CGPoint, velocity: CGPoint) -> Bool {
        let vector = translation == .zero ? velocity : translation
        return -vector.x > abs(vector.y) * 1.25
    }

    private var distance: CGFloat {
        min(112, max(56, width * 0.25))
    }

    var progress: CGFloat {
        min(1, max(0, -translation.x / distance))
    }

    func shouldAdvance(velocity: CGPoint, entryID: UUID?, trackID: UUID?, hasNext: Bool) -> Bool {
        guard hasNext, self.entryID == entryID, self.trackID == trackID,
              Self.begins(translation: translation, velocity: .zero),
              velocity.x < 100 else { return false }
        // A deliberate flick may finish early. A short nudge or a reversal may not.
        return progress >= 1 || (-translation.x >= 28 && velocity.x < -650 && -velocity.x > abs(velocity.y))
    }
}
