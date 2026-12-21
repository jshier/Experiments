import SwiftUI

// Unwrap's design tokens: spacing, text roles, corner radii, and motion. The reasons and the rules for using them are
// in Unwrap/DESIGN.md; views use these instead of literal values.

/// Spacing, in points. Named by use, so a value changes everywhere it means the same thing.
enum Spacing {
    /// Between lines of one text group (a title and its counts).
    static let text: CGFloat = 4
    /// Between controls of one group (a field and its buttons), and around a list's rows.
    static let related: CGFloat = 6
    /// Between small items in a bar or a legend.
    static let compact: CGFloat = 8
    /// A row's top and bottom inset.
    static let rowVertical: CGFloat = 10
    /// Between a row's items (its icon, its text, its button), and between sections of a pane.
    static let standard: CGFloat = 12
    /// A row's or a pane's leading and trailing inset.
    static let inset: CGFloat = 16
    /// Around a window's content where the system doesn't inset it (the launch window).
    static let window: CGFloat = 20
    /// Between unrelated groups in a window.
    static let section: CGFloat = 24
}

/// Corner radii, in points.
enum Radius {
    /// Small fills: bars, swatches, a drawn rectangle's corners (where it's large enough to show them).
    static let small: CGFloat = 3
    /// Cards and drop targets.
    static let medium: CGFloat = 8
    /// Large panels (the launch window's drop area).
    static let large: CGFloat = 12
}

/// What a piece of text is, mapped once to a system text style (never a point size: text styles follow the text-size
/// setting and each script's line height) and its foreground style.
enum TextRole {
    /// A window's or a panel's title.
    case title
    /// A group's heading, and a row's title where it must stand out.
    case heading
    /// Most text.
    case body
    /// Explanations, notes, form footers, a row's second line.
    case secondary
    /// Counts and sizes that change while shown, aligned digit for digit.
    case numeric
    /// Commands, paths shown as typed, and archive names shown as stored.
    case code
}

extension View {
    /// Applies a ``TextRole``'s font and foreground style.
    func textRole(_ role: TextRole) -> some View {
        modifier(TextRoleModifier(role: role))
    }
}

private struct TextRoleModifier: ViewModifier {
    let role: TextRole

    func body(content: Content) -> some View {
        switch role {
        case .title: content.font(.title2.weight(.semibold))
        case .heading: content.font(.headline)
        case .body: content.font(.body)
        case .secondary: content.font(.caption).foregroundStyle(.secondary)
        case .numeric: content.font(.caption).foregroundStyle(.secondary).monospacedDigit()
        case .code: content.font(.body).monospaced()
        }
    }
}

/// The app's two animations, and the rule that every one has a Reduce Motion form.
enum Motion {
    /// Things that move or resize: a layout changing scale, a zoom, a panel opening.
    case standard
    /// Small feedback: hover, a selection outline, a button's state.
    case quick

    var animation: Animation {
        switch self {
        case .standard: .smooth(duration: 0.3)
        case .quick: .snappy(duration: 0.15)
        }
    }

    /// Where something would move or scale, a short crossfade instead under Reduce Motion.
    func animation(reducingMotion: Bool) -> Animation {
        reducingMotion ? .linear(duration: 0.1) : animation
    }
}

extension View {
    /// Animates changes of `value` with `motion`, as a crossfade under Reduce Motion.
    func animation(_ motion: Motion, value: some Equatable) -> some View {
        modifier(MotionModifier(motion: motion, value: value))
    }
}

private struct MotionModifier<Value: Equatable>: ViewModifier {
    let motion: Motion
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    func body(content: Content) -> some View {
        content.animation(motion.animation(reducingMotion: reducesMotion), value: value)
    }
}
