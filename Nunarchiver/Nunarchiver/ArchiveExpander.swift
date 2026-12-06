import ComposableArchitecture
import Disk
import Foundation
import IssueReporting

// The credentials (`ArchiveCredentials`, `CredentialRequest`) are the archive layer's, shared with `nunarchive`.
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
    /// Expands `archive` next to itself. `id` names it for ``progress(of:)`` while it runs.
    func expand(_ archive: URL, id: UUID, credentials: ArchiveCredentials) async -> ExpansionOutcome
    /// Where the expansion `id` has got, or `nil` if it isn't running (not started yet, or finished).
    func progress(of id: UUID) -> ExpansionProgress?
}

/// How an expansion ended.
public enum ExpansionOutcome: Equatable, Sendable {
    /// Published at this URL (the single top-level item, or the folder holding several), with a warning for the user
    /// if the volume couldn't hold everything they should know about: items it couldn't quarantine (Gatekeeper won't
    /// check them) or couldn't make (``ExpansionFailure/warning(for:)``).
    case expanded(URL, warning: String? = nil)
    /// Failed with this message; nothing was left behind.
    case failed(String)
    /// Cancelled; nothing was left behind.
    case cancelled
    /// Not expanded: the archive needs this first. Nothing was left behind.
    case needsCredential(CredentialRequest)
}

/// A progress reading: the extraction's relaxed counters, summed.
public struct ExpansionProgress: Equatable, Sendable {
    /// Entries written so far.
    public var entries = 0
    /// Bytes of file contents written to disk so far (the files' own sizes, before any APFS compression).
    public var bytes = 0
    /// Done, from 0 to 1, when the totals are known: Disk's `ExtractionProgress.read()`, by bytes and entries together
    /// (each entry as 64 KiB, so a `.xip`'s hard links, which write no bytes, move the bar), never going back.
    public var fraction: Double?
    /// The extraction said it's past writing entries (Disk's `finishing` and `publishing` stages).
    public var isPastEntries = false
    /// Bytes of the files finished so far at their own sizes, and the same files as stored on disk (APFS compression
    /// makes the second smaller): Disk's `finishedBytes` and `storedBytes`, read with the counters above.
    public var finishedBytes = 0
    public var storedBytes = 0
    /// The codecs of the files stored compressed so far (none for ZIP, 7z, or uncompressed expansions).
    public var codecs: Set<DiskCodec> = []

    public init(
        entries: Int = 0, bytes: Int = 0, fraction: Double? = nil, isPastEntries: Bool = false, finishedBytes: Int = 0,
        storedBytes: Int = 0, codecs: Set<DiskCodec> = []
    ) {
        self.entries = entries
        self.bytes = bytes
        self.fraction = fraction
        self.isPastEntries = isPastEntries
        self.finishedBytes = finishedBytes
        self.storedBytes = storedBytes
        self.codecs = codecs
    }

    /// The row's saving, `6.5 GB saved (61%, LZBITMAP)`, or `nil` (see ``SpaceSaving``).
    public var saving: LocalizedStringResource? {
        SpaceSaving.label(finishedBytes: finishedBytes, storedBytes: storedBytes, codecs: codecs)
    }

    /// Everything counted is written and the expansion hasn't ended: what's left is counted by nothing (directories'
    /// permissions and times, moving the result into place). The row says so instead of showing a full bar. Known from
    /// the extraction's stage, or from a full fraction when a stage comes late (a bar can fill before the stage moves).
    public var isFinishing: Bool {
        isPastEntries || (fraction ?? 0) >= 1
    }

    /// The percent a row reports (VoiceOver's value, the first-fraction log line): `nil` until the extraction has
    /// counted anything, and again for the moment it's finishing. The bar itself is always determinate, drawn from
    /// ``fraction`` (empty without one).
    public var barFraction: Double? {
        guard !isFinishing else { return nil }
        return entries > 0 || (fraction ?? 0) > 0 ? fraction : nil
    }
}

/// Archive Utility-like conveniences around a finished expansion.
public protocol Workspace: Sendable {
    /// Whether finished expansions are revealed (the Settings toggle).
    var revealsExpandedItems: Bool { get }
    /// Selects `url` in the Finder.
    func reveal(_ url: URL) async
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
    func expand(_ archive: URL, id: UUID, credentials: ArchiveCredentials) async -> ExpansionOutcome {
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
    func expand(_ archive: URL, id: UUID, credentials: ArchiveCredentials) async -> ExpansionOutcome {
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

    func reveal(_ url: URL) async {
        reportIssue("UnimplementedWorkspace.\(#function)")
    }
}

struct PreviewWorkspace: Workspace {
    var revealsExpandedItems: Bool { false }
    func reveal(_ url: URL) async {}
}
