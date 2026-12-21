import AppKit
import ComposableArchitecture
import SwiftUI
import UniformTypeIdentifiers

/// The window a plain launch shows: expand an archive, or inspect one. Each half takes dropped archives or opens a
/// panel; neither depends on the Settings choice for the Finder.
struct LaunchView: View {
    let store: StoreOf<Archiver>

    var body: some View {
        // The two choices alone: the window's title names the app.
        HStack(spacing: Spacing.standard) {
            ForEach([OpenAction.expand, .inspect], id: \.self) { action in
                LaunchDropArea(action: action) {
                    store.send(.chooseArchivesButtonTapped(action))
                } dropped: { urls in
                    store.send(.archivesDropped(urls, action))
                }
            }
        }
        .padding(Spacing.window)
        .frame(width: 520)
    }
}

/// One half of the launch window: a drop target with its button.
private struct LaunchDropArea: View {
    let action: OpenAction
    let choose: () -> Void
    let dropped: ([URL]) -> Void

    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: Spacing.compact) {
            Image(systemName: action == .expand ? "arrow.up.bin" : "square.grid.3x3.square")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(isTargeted ? Color.accentColor : .secondary)
                .accessibilityHidden(true)
            Text(title)
                .textRole(.heading)
            Text(detail)
                .textRole(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                choose()
            } label: {
                Text(buttonTitle)
            }
            .controlSize(.large)
            .keyboardShortcut(action == .expand ? KeyboardShortcut("o") : KeyboardShortcut("o", modifiers: [.command, .shift]))
        }
        .padding(Spacing.inset)
        .frame(maxWidth: .infinity, minHeight: 200)
        .background {
            RoundedRectangle(cornerRadius: Radius.large)
                .strokeBorder(isTargeted ? Color.accentColor : Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: isTargeted ? 2 : 1, dash: [6, 4]))
        }
        .contentShape(RoundedRectangle(cornerRadius: Radius.large))
        .dropDestination(for: URL.self) { urls, _ in
            let archives = urls.filter(\.isFileURL)
            guard !archives.isEmpty else { return false }
            dropped(archives)
            return true
        } isTargeted: { isTargeted = $0 }
        .animation(Motion.quick, value: isTargeted)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier(action == .expand ? AccessibilityID.Launch.expand : AccessibilityID.Launch.inspect)
    }

    private var title: LocalizedStringResource {
        switch action {
        case .expand: .launchExpandHeading
        case .inspect: .launchInspectHeading
        }
    }

    private var detail: LocalizedStringResource {
        switch action {
        case .expand: .launchExpandExplanation
        case .inspect: .launchInspectExplanation
        }
    }

    private var buttonTitle: LocalizedStringResource {
        .launchChooseArchives
    }
}

#Preview {
    LaunchView(store: Store(initialState: Archiver.State(isLaunchWindowVisible: true)) { Archiver() })
}
