import CoreGraphics

/// Widths for Home's horizontally scrolling cards, which grow with Dynamic Type.
enum HomeCardMetrics {
    /// `scaled`, but never wider than the shelf's visible width less
    /// `inset` (the shelf's side padding plus the card's own), so a card at
    /// the largest text sizes still fits on screen. An unmeasured shelf
    /// (`available` of 0) leaves the scaled width as is.
    static func cappedWidth(scaled: CGFloat, available: CGFloat, inset: CGFloat) -> CGFloat {
        guard available > 0 else { return scaled }
        return max(44, min(scaled, available - inset))
    }
}
