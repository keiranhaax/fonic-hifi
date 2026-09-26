//
//  GlassModifiers.swift
//  Fonic HiFi
//
//  Created by Factory Droid on 10/7/25.
//

import SwiftUI

// MARK: - Public Modifiers

extension View {
    /// Regular Liquid Glass in a continuous rounded rectangle, for surfaces that
    /// float above content such as banners and overlays. Content cards and list
    /// rows belong to the content layer and should not use glass.
    ///
    /// Pass `tint` only when the color carries meaning; the system keeps
    /// untinted glass legible over any background.
    func glassSurface(
        cornerRadius: CGFloat = DesignTokens.CornerRadius.large,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        glassEffect(
            Glass.regular.tint(tint).interactive(interactive),
            in: .rect(cornerRadius: cornerRadius, style: .continuous)
        )
    }
}
