# SwiftUI and Presentation Instructions

These instructions extend the repository root guide for `Presentation/`.

## State and Composition

- Reuse existing `DesignTokens`, `ThemePalette`, navigation patterns, environment wiring, and glass modifiers. Do not create a parallel design system or imitate Liquid Glass with arbitrary material stacks.
- Follow the observation and state-ownership approach used by the surrounding feature. Do not mix paradigms within one view graph without a migration plan.
- Keep persistence, metadata extraction, artwork processing, audio work, and model generation outside SwiftUI `body`.

## Accessibility and Visual Behavior

- Custom controls need meaningful VoiceOver labels, values, and hints or actions where needed, and a 44-point minimum target.
- Support Dynamic Type without truncating essential controls or state, communicate state without relying on color alone, and respect Reduce Motion, Reduce Transparency, and Differentiate Without Color.

## Verification

- Check relevant light/dark, accessibility-size, reduced-motion, reduced-transparency, empty, loading, error, and long-content states.
- Capture screenshots or video for material visual changes when the available harness supports it; report any state that remains manually unverified.
