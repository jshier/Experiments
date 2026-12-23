import AppKit
import SwiftUI

// Unwrap's shared components (Unwrap/DESIGN.md, "Components").

// MARK: - Status

/// A state worth telling apart from ordinary text. Its color is reserved: never a data series, and never shown without
/// its symbol (color alone tells nothing to someone who can't see it).
enum Status {
    case critical
    case warning
    case success
    case info

    var symbol: String {
        switch self {
        case .critical: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .success: "checkmark.circle.fill"
        case .info: "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .critical: .red
        case .warning: .orange
        case .success: .green
        case .info: .secondary
        }
    }
}

/// A one-line note with its status's symbol: a retry prompt, a warning under a control, a failure in a form.
///
/// The symbol carries the status, in its color; the text stays in a text style, readable on any background.
struct StatusNote: View {
    let status: Status
    let text: Text

    init(_ status: Status, _ text: Text) {
        self.status = status
        self.text = text
    }

    init(_ status: Status, _ resource: LocalizedStringResource) {
        self.init(status, Text(resource))
    }

    var body: some View {
        Label {
            text.textRole(.secondary)
        } icon: {
            Image(systemName: status.symbol)
                .foregroundStyle(status.color)
                .font(.caption)
        }
    }
}

// MARK: - Reserved line

/// One line of text that holds its height when there's nothing to say, so what's below it doesn't jump when text
/// arrives (a row's counts before the first poll, a prompt's note before a retry).
struct ReservedLine<Content: View>: View {
    let content: Content?

    init(@ViewBuilder content: () -> Content?) {
        self.content = content()
    }

    var body: some View {
        ZStack(alignment: .leading) {
            // Holds a line of the content's text style; never read by VoiceOver.
            Text(verbatim: " ").hidden().accessibilityHidden(true)
            content
        }
    }
}

// MARK: - Icon button

/// A borderless button showing only its symbol, secondary until the pointer is over it: a row's stop button, a
/// panel's close button. Always give the button a label (its title becomes VoiceOver's label) and a help tag.
struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration)
    }

    private struct IconButtonBody: View {
        let configuration: Configuration
        @State private var isHovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .labelStyle(.iconOnly)
                .imageScale(.large)
                .font(.title3)
                .foregroundStyle(isHovering && isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .opacity(configuration.isPressed ? 0.6 : 1)
                .contentShape(.circle)
                .onHover { isHovering = $0 }
                .animation(.quick, value: isHovering)
        }
    }
}

extension ButtonStyle where Self == IconButtonStyle {
    /// ``IconButtonStyle``.
    static var icon: IconButtonStyle { IconButtonStyle() }
}

// MARK: - Size bar

/// A share of a whole as a short horizontal bar: a list row's size against its folder's, a family's share in the
/// legend. Length is what people compare best; the number beside it gives the exact value.
struct SizeBar: View {
    /// The share, clamped to 0…1.
    let fraction: Double
    var tint: Color = .accentColor

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width * min(max(fraction, 0), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(tint).frame(width: fraction > 0 ? max(width, 2) : 0)
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

// MARK: - Archive icon

/// The Finder's icon for a file, at one of the app's three sizes. A view of its own taking only the URL, so the lookup
/// runs when it appears, not when its parent's state changes.
struct ArchiveIcon: View {
    enum Size: CGFloat {
        /// List rows.
        case small = 16
        /// Progress rows.
        case medium = 32
        /// The launch window and the inspector's header.
        case large = 64
    }

    let archive: URL
    var size: Size = .medium

    /// Its icon is `nil` until it's looked up: its place is empty for those milliseconds.
    @State private var model = ArchiveIconModel()
    /// Times the app became active: the file may have been given another icon meanwhile, as in the Finder's Get Info.
    @State private var activations = 0
    @Environment(\.displayScale) private var displayScale

    /// Looked up when the view appears, and again for another archive, another display's scale, or an activation.
    private var lookup: ArchiveIconModel.Lookup {
        ArchiveIconModel.Lookup(archive: archive, side: size.rawValue, scale: displayScale, turn: activations)
    }

    var body: some View {
        ZStack {
            if let icon = model.icon { Image(decorative: icon, scale: displayScale).resizable() }
        }
        .frame(width: size.rawValue, height: size.rawValue)
        .task(id: lookup) { await model.show(lookup) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in activations += 1 }
        // Decoration: the text beside it names the file.
        .accessibilityHidden(true)
    }
}

extension Animation {
    /// ``Motion/quick``'s animation, for places that take an `Animation` (a style's own hover feedback).
    static var quick: Animation { Motion.quick.animation }
}
