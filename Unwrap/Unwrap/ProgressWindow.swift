import AppKit
import ComposableArchitecture
import Disk
import NativeAEA
import NativeArchives
import SwiftUI

/// The small progress window, like Archive Utility's: a row per archive in flight.
@MainActor
final class ProgressWindowController {
    private let window: NSWindow

    init(store: StoreOf<Archiver>) {
        let hosting = NSHostingController(rootView: ExpansionsView(store: store))
        hosting.sizingOptions = [.preferredContentSize]
        window = NSWindow(contentViewController: hosting)
        window.title = "Unwrap"
        window.styleMask = [.titled, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName(Self.frameName)
    }

    /// The name the window's position is saved under.
    private static let frameName = "ProgressWindow"

    func setVisible(_ isVisible: Bool) {
        if isVisible {
            if !window.isVisible, !window.setFrameUsingName(Self.frameName) { window.center() }
            // In front of the active app's windows without taking the keyboard: the app usually isn't active (it
            // launches background-only; AppDelegate), and `orderFront` from an inactive app leaves the window
            // behind the active app's.
            window.orderFrontRegardless()
        } else {
            window.orderOut(nil)
        }
    }

    /// Brings the window forward to be typed in: a row is asking for a password or key.
    func focus() {
        AppDelegate.comeForward()
        window.makeKeyAndOrderFront(nil)
    }
}

struct ExpansionsView: View {
    let store: StoreOf<Archiver>

    /// The tallest the list grows before it scrolls: about six rows, as the Finder's copy window grows.
    static let maximumHeight: CGFloat = 400

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(store.scope(\.expansions)) { row in
                    ExpansionRow(store: row)
                        .padding(.horizontal, Spacing.inset)
                        .padding(.vertical, Spacing.rowVertical)
                }
            }
            .padding(.vertical, Spacing.related)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 440)
        // The window takes the rows' height up to the limit, then scrolls.
        .frame(maxHeight: Self.maximumHeight)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// One archive's row: its icon, then its progress or, when it needs a password or key, the prompt.
///
/// This body reads only what changes rarely (the archive, whether a prompt is up). What the poll timer changes four
/// times a second is read by ``ExpansionProgressView``'s body alone, so a tick re-evaluates that and nothing else.
struct ExpansionRow: View {
    let store: StoreOf<Expansion>

    var body: some View {
        HStack(spacing: Spacing.standard) {
            // A view of its own taking only the URL: the icon lookup runs when the row appears, not on every poll.
            ArchiveIcon(archive: store.archive, size: .medium)
            if let request = store.credentialRequest {
                @Bindable var store = store
                CredentialPrompt(
                    name: store.name, request: request, text: $store.credentialText,
                    submitTitle: .credentialExpandButton,
                    cancel: { store.send(.cancelButtonTapped) }, submit: { store.send(.credentialSubmitButtonTapped) }
                )
            } else {
                ExpansionProgressView(store: store)
            }
        }
    }
}

/// The polled part of a row: what's happening to the archive, the bar, the counts, and the cancel button.
struct ExpansionProgressView: View {
    let store: StoreOf<Expansion>

    var body: some View {
        HStack(spacing: Spacing.standard) {
            VStack(alignment: .leading, spacing: Spacing.text) {
                Text(store.title)
                    .textRole(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                // Always a determinate bar, bound to the polled fraction: empty until there is one, full while the
                // last steps finish. (An optional value, indeterminate while `nil`, stayed drawn as indeterminate on
                // screen after it got a value, though the control underneath reported the value.)
                ProgressView(value: store.progress.fraction ?? 0)
                    .progressViewStyle(.linear)
                // The counts, holding their line before there's anything to count.
                ReservedLine {
                    store.caption.map { Text($0) }
                }
                .textRole(.numeric)
            }
            // One element for VoiceOver: "Expanding “Photos.zip”, 40%, 1,234 items — 312 MB/s", not three unrelated
            // ones (the bar alone has no label, and no value while it's indeterminate).
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(store.title))
            .accessibilityValue(accessibilityValue)
            .accessibilityAddTraits(.updatesFrequently)
            Button(.rowStop, systemImage: "xmark.circle.fill") {
                store.send(.cancelButtonTapped)
            }
            .buttonStyle(.icon)
            .help(Text(.rowStopHelp(archive: store.name)))
            .disabled(store.isCancelling)
        }
    }

    /// How far along, and the counts: whichever of the two there are.
    private var accessibilityValue: Text {
        let percent = store.progress.barFraction.map { $0.formatted(.percent.precision(.fractionLength(0))) }
        return switch (percent, store.caption) {
        case let (percent?, caption?): Text(.rowAccessibilityValue(percent: percent, counts: String(localized: caption)))
        case let (percent?, nil): Text(verbatim: percent)
        case let (nil, caption?): Text(caption)
        case (nil, nil): Text(verbatim: "")
        }
    }
}

/// Asking for what an archive needs: a secure field for a password or key (a plain one for a signer's public key,
/// which is no secret), Cancel, and the action's button. A wrong entry comes back here with a note. A progress row's
/// prompt and the inspector's.
struct CredentialPrompt: View {
    let name: String
    let request: CredentialRequest
    @Binding var text: String
    let submitTitle: LocalizedStringResource
    let cancel: () -> Void
    let submit: () -> Void
    @FocusState private var isFocused: Bool

    private var title: LocalizedStringResource {
        switch request.kind {
        case .password: .credentialPasswordTitle(archive: name)
        case .key: .credentialKeyTitle(archive: name)
        case .signingPublicKey: .credentialSigningKeyTitle(archive: name)
        case .recipientPrivateKey: .credentialPrivateKeyTitle(archive: name)
        }
    }

    private var placeholder: LocalizedStringResource {
        switch request.kind {
        case .password: .credentialPasswordPlaceholder
        case .key: .credentialKeyPlaceholder
        case .signingPublicKey: .credentialSigningKeyPlaceholder
        case .recipientPrivateKey: .credentialPrivateKeyPlaceholder
        }
    }

    /// Why the prompt is (still) here, when there's something to say.
    private var note: LocalizedStringResource? {
        guard request.isRetry else {
            return request.kind == .signingPublicKey
                ? .credentialSignerUnknownNote
                : nil
        }
        return switch request.kind {
        case .password: .credentialWrongPassword
        case .key, .recipientPrivateKey: .credentialWrongKey
        case .signingPublicKey: .credentialWrongSigningKey
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.related) {
            Text(title)
                .textRole(.body)
                .lineLimit(1)
                .truncationMode(.middle)
            Group {
                if request.kind == .signingPublicKey {
                    TextField(placeholder, text: $text)
                } else {
                    SecureField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier(AccessibilityID.Credential.field)
            .focused($isFocused)
            .onSubmit(submit)
            HStack {
                // Holds its line when there's no note, so the buttons don't move when one appears.
                ReservedLine {
                    note.map { StatusNote(request.isRetry ? .critical : .info, $0) }
                }
                .textRole(.secondary)
                Spacer()
                Button(.credentialCancel, role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(submitTitle, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.isEmpty)
            }
        }
        .onAppear { isFocused = true }
    }
}

#Preview {
    ExpansionsView(
        store: Store(
            initialState: Archiver.State(
                expansions: [
                    Expansion.State(
                        id: UUID(),
                        archive: URL(filePath: "/tmp/Xcode_27.3_beta.xip"),
                        byteSamples: [0, 2_600_000_000],
                        progress: ExpansionProgress(entries: 12_345, bytes: 2_600_000_000, fraction: 0.4)
                    ),
                    Expansion.State(id: UUID(), archive: URL(filePath: "/tmp/Photos.zip")),
                    Expansion.State(
                        id: UUID(),
                        archive: URL(filePath: "/tmp/Secrets.zip"),
                        credentialRequest: CredentialRequest(kind: .password, isRetry: true)
                    ),
                ]
            )
        ) {
            Archiver()
        }
    )
}

#Preview("Many archives") {
    ExpansionsView(
        store: Store(
            initialState: Archiver.State(
                expansions: (1...10).map { index in
                    Expansion.State(
                        id: UUID(),
                        archive: URL(filePath: "/tmp/Archive \(index).zip"),
                        byteSamples: [0, 200_000_000],
                        progress: ExpansionProgress(entries: 1_000 * index, bytes: 100_000_000 * index, fraction: Double(index) / 11)
                    )
                }
            )
        ) {
            Archiver()
        }
    )
}
