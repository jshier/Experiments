import ComposableArchitecture
import Disk
import Foundation
import IssueReporting

// The credentials (`ArchiveCredentials`, `CredentialRequest`) are the archive layer's, shared with `unwrap`.
import NativeArchives

/// Expands archives: the boundary between the features and the file system, so tests control it.
///
/// ``expand(_:id:credentials:)`` does the whole job (staging, extraction, naming, publishing or discarding) and never
/// throws: cancellation of the calling task is reported as ``ExpansionOutcome/cancelled`` after the staging directory
/// is removed, and an archive that can't be opened without a password or key as
/// ``ExpansionOutcome/needsCredential(_:)`` (nothing staged), for the feature to ask and call again.
/// ``progress(of:)`` is polled by the app feature a few times a second while the progress window is up; it reads the
/// extraction's counters and nothing is ever pushed to the UI.
public protocol ArchiveExpander: Sendable {
    /// Expands `archive` next to itself, or only `selection` of it (the inspector's), re-rooted as the selection says.
    /// `id` names it for ``progress(of:)`` while it runs.
    func expand(_ archive: URL, id: UUID, credentials: ArchiveCredentials, selection: ExpansionSelection?) async -> ExpansionOutcome
    /// Where the expansion `id` has got, or `nil` if it isn't running (not started yet, or finished).
    func progress(of id: UUID) -> ExpansionProgress?
}

public extension ArchiveExpander {
    /// Expands all of `archive`.
    func expand(_ archive: URL, id: UUID, credentials: ArchiveCredentials) async -> ExpansionOutcome {
        await expand(archive, id: id, credentials: credentials, selection: nil)
    }
}

/// Part of an archive to expand, chosen in the inspector: the entries, and how many leading folders to drop from their
/// paths (their common parent's depth), so one item comes out as itself beside the archive and several in a folder
/// named for it, Finder-like (Disk's `ExtractionSettings.strippedComponents`).
public struct ExpansionSelection: Equatable, Sendable {
    public let entries: EntrySelection
    public let strippedComponents: Int
    /// Items the person selected (not entries: a folder is one), for the row's title.
    public let itemCount: Int

    public init(entries: EntrySelection, strippedComponents: Int, itemCount: Int) {
        self.entries = entries
        self.strippedComponents = strippedComponents
        self.itemCount = itemCount
    }

    public static func ==(lhs: ExpansionSelection, rhs: ExpansionSelection) -> Bool {
        lhs.entries.selectors == rhs.entries.selectors && lhs.strippedComponents == rhs.strippedComponents && lhs.itemCount == rhs.itemCount
    }
}

/// How an expansion ended.
public enum ExpansionOutcome: Equatable, Sendable {
    /// Published at this URL (the single top-level item, or the folder holding several), with a warning for the user
    /// if the volume couldn't hold everything they should know about: items it couldn't quarantine (Gatekeeper won't
    /// check them) or couldn't make, or the archive itself is damaged beside what it lists (``ArchiveExpansion``'s
    /// `warning(for:)`).
    case expanded(URL, warning: String? = nil)
    /// Failed with this message; nothing was left behind.
    case failed(String)
    /// Cancelled; nothing was left behind.
    case cancelled
    /// Not expanded: the archive needs this first. Nothing was left behind.
    case needsCredential(CredentialRequest)
}

public extension ExpansionProgress {
    /// The row's saving, `6.5 GB saved (61%, LZBITMAP)`, or `nil` (see ``SpaceSaving``). The reading itself is
    /// NativeArchives' `ExpansionProgress`, which `unwrap`'s terminal rows read too.
    var saving: LocalizedStringResource? {
        SpaceSaving.label(finishedBytes: finishedBytes, storedBytes: storedBytes, codecs: codecs)
    }
}

/// Archive Utility-like conveniences around a finished expansion.
public protocol Workspace: Sendable {
    /// Whether finished expansions are revealed (the Settings toggle).
    var revealsExpandedItems: Bool { get }
    /// What opening an archive from the Finder does (the Settings picker).
    var openAction: OpenAction { get }
    /// Selects `url` in the Finder.
    func reveal(_ url: URL) async
    /// Asks for archives to expand or inspect (the open panel): those chosen, none when it was cancelled.
    func chooseArchives(for action: OpenAction) async -> [URL]
}

public extension FeatureEnvironmentValues {
    @FeatureEnvironmentEntry(
        liveValue: LiveArchiveExpander.shared,
        previewValue: PreviewArchiveExpander()
    )
    var archiveExpander: any ArchiveExpander = UnimplementedArchiveExpander()

    @FeatureEnvironmentEntry(
        liveValue: LiveWorkspace(),
        previewValue: PreviewWorkspace()
    )
    var workspace: any Workspace = UnimplementedWorkspace()
}

// MARK: Test and preview values

struct UnimplementedArchiveExpander: ArchiveExpander {
    func expand(_ archive: URL, id: UUID, credentials: ArchiveCredentials, selection: ExpansionSelection?) async -> ExpansionOutcome {
        reportIssue("UnimplementedArchiveExpander.\(#function)")
        return .failed("unimplemented")
    }

    func progress(of id: UUID) -> ExpansionProgress? {
        reportIssue("UnimplementedArchiveExpander.\(#function)")
        return nil
    }
}

/// Never finishes, always half done: for SwiftUI previews.
struct PreviewArchiveExpander: ArchiveExpander {
    func expand(_ archive: URL, id: UUID, credentials: ArchiveCredentials, selection: ExpansionSelection?) async -> ExpansionOutcome {
        try? await Task.sleep(for: .seconds(1_000_000))
        return .cancelled
    }

    func progress(of id: UUID) -> ExpansionProgress? {
        ExpansionProgress(entries: 1_234, bytes: 1_234_000_000, fraction: 0.5)
    }
}

struct UnimplementedWorkspace: Workspace {
    var revealsExpandedItems: Bool {
        reportIssue("UnimplementedWorkspace.\(#function)")
        return false
    }

    var openAction: OpenAction {
        reportIssue("UnimplementedWorkspace.\(#function)")
        return .expand
    }

    func reveal(_ url: URL) async {
        reportIssue("UnimplementedWorkspace.\(#function)")
    }

    func chooseArchives(for action: OpenAction) async -> [URL] {
        reportIssue("UnimplementedWorkspace.\(#function)")
        return []
    }
}

struct PreviewWorkspace: Workspace {
    var revealsExpandedItems: Bool { false }
    var openAction: OpenAction { .expand }
    func reveal(_ url: URL) async {}
    func chooseArchives(for action: OpenAction) async -> [URL] { [] }
}
