/// What an entry an ``EntryFilter`` is asked about is.
public enum FilteredEntryKind: Sendable, Hashable {
    /// A regular file with its data.
    case file
    /// Another name for a file: a link by path to an earlier entry (tar), or a hard-link cluster's name without the data
    /// (cpio, Apple Archive).
    case hardLink
    case directory
    case symbolicLink
    /// A FIFO, a device, a socket, or anything else.
    case other
}

/// Decides which entries of an archive with no catalog (a stream: tar, cpio, Apple Archive) an extraction makes, entry by
/// entry as its walk finds them: the stream formats' counterpart of an ``EntrySubset``.
///
/// Called once per entry, in archive order, from one task (the walk's): a conformance may keep state from the entries
/// so far (the first claim of a path, the selectors matched) without locking, and read it once the extraction returns.
/// An entry it refuses isn't planned or announced, and what belongs to it goes with it (its `._NAME` AppleDouble
/// attributes); folders above a selected entry are made as the planner makes any missing folder. A selected hard link
/// whose file was refused is made from that file's data as a file of its own, at the link's path.
public protocol EntryFilter: AnyObject, Sendable {
    /// Whether the extraction makes the entry at `path` (the archive's bytes for it, valid for the call), of `kind`,
    /// the `ordinal`th entry (from 0) the walk gives: archive order, except that a cpio hard link's names that come
    /// before its data are given after the name carrying it, and `._NAME` AppleDouble entries merged into their entry
    /// aren't given (nor counted).
    ///
    /// `linkTarget` is a symbolic link's target, its bytes as the archive stores them (valid for the call), and `nil`
    /// for every other kind. A hard link's is `nil` too: it names another entry of the archive (a tar link's earlier
    /// path, or nothing at all for a cpio or Apple Archive cluster's name), not a path a selector can be resolved
    /// through, and the walk itself makes a selected link from its file.
    func selects(_ path: RawSpan, kind: FilteredEntryKind, linkTarget: RawSpan?, ordinal: Int) -> Bool

    /// Whether nothing later in the walk can be selected: once true, the walk may stop after the current entry ends.
    ///
    /// Read after ``selects(_:kind:linkTarget:ordinal:)`` returns. A hint: walks may ignore it and ask about every
    /// entry, so a conformance still answers ``selects(_:kind:linkTarget:ordinal:)`` correctly after it's true.
    /// `false` unless a conformance says otherwise.
    var isComplete: Bool { get }
}

public extension EntryFilter {
    var isComplete: Bool { false }
}
