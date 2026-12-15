import SwiftUI

enum DesignTokens {
    enum Grid {
        static let adaptiveMinimum: CGFloat = 150
        static let adaptiveMaximum: CGFloat = 200
        static let spacing: CGFloat = 16
    }

    enum Settings {
        static let iconTileSize: CGFloat = 28
        static let iconTileCornerRadius: CGFloat = 8

        // Warm, muted chips keep the white glyph legible in both appearances.
        static let amber = Color(red: 0.67, green: 0.35, blue: 0.04)
        static let terracotta = Color(red: 0.63, green: 0.25, blue: 0.14)
        static let sage = Color(red: 0.20, green: 0.40, blue: 0.25)
        static let slate = Color(red: 0.22, green: 0.34, blue: 0.50)
        static let warmGrey = Color(red: 0.37, green: 0.35, blue: 0.31)
    }

    enum ImportOverlay {
        static let maxWidth: CGFloat = 360
    }

    enum CornerRadius {
        static let small: CGFloat = 8
        static let medium: CGFloat = 12
        static let large: CGFloat = 16
        static let xLarge: CGFloat = 24
    }

    enum Animation {
        static let metadata = SwiftUI.Animation.easeOut(duration: 0.2)
        static let coverDuration = 0.3
        static let backdropDuration = 0.55
        static let palette = SwiftUI.Animation.easeInOut(duration: 0.8)
        static let press = SwiftUI.Animation.smooth(duration: 0.14)
        static let feedback = SwiftUI.Animation.snappy(duration: 0.2, extraBounce: 0)
        static let expansion = SwiftUI.Animation.smooth(duration: 0.35)
        static let recovery = SwiftUI.Animation.spring(
            response: collapseSpringResponse, dampingFraction: collapseSpringDamping
        )
        static let springResponse: Double = 0.5
        static let springDamping: Double = 0.85
        static let collapseSpringResponse: Double = 0.4
        static let collapseSpringDamping: Double = 0.9
        static let quickFadeDuration: Double = 0.25
        static let standardFadeDuration: Double = 0.3
    }

    enum Spacing {
        static let xSmall: CGFloat = 4
        static let small: CGFloat = 8
        static let medium: CGFloat = 12
        static let large: CGFloat = 16
        static let xLarge: CGFloat = 24
        static let section: CGFloat = 32
        static let horizontal: CGFloat = 12
        static let vertical: CGFloat = 16
    }
}
