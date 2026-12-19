import Disk

// `extract` with selectors (Writeups/Unwrap-Inspect-Plan-2026-12-18.md, "`extract` with selectors: decided on the
// catalog, each format given a subset"): the catalog decides which entries are extracted, and each format is given them
// in its own terms.

/// The entries a selection extracts, as catalog positions: those it names, what they need, and the selectors that named
/// nothing.
package struct ExtractionChoice: Sendable, Equatable {
    /// Entries the selection names (a folder with everything beneath it), in archive order; never a shadowed entry (one
    /// beneath an earlier link or file, which extraction wouldn't make either). An AppleDouble file describing a selected entry
    /// is selected with it.
    package var selected: [Int] = []
    /// Unselected entries a selected one needs, in archive order: the data entry of a hard link (a tar link's target, a
    /// cluster's carrier). A format writes them under a hidden name and links from there.
    package var sources: [Int] = []
    /// Selectors that matched no entry.
    package var unmatched: [ArchivePath] = []
}

package extension ArchiveCatalog {
    /// The entries `selection` extracts (`extract` gives it `.subtrees` scope: a folder brings what's beneath it).
    ///
    /// Entries are matched by the names stored, as `list` shows them; links aren't followed (`extract -- link/file`
    /// names nothing unless the archive stores that name), as `tar -x NAME` doesn't.
    func extractionChoice(_ selection: EntrySelection) -> ExtractionChoice {
        let resolver = LinkResolver(self)
        var choice = ExtractionChoice()
        var matched = [Bool](repeating: false, count: selection.selectors.count)
        var isSelected = [Bool](repeating: false, count: count)
        for position in indices where resolver.isVisible(position) {
            // Never the root (an empty name), as a stream walk's ``SelectionFilter`` doesn't give it either.
            let path = path(at: position)
            guard path.count > 0, let selector = selection.matchMatchingSelector(path) else { continue }
            if selector < matched.count { matched[selector] = true }
            isSelected[position] = true
            choice.selected.append(position)
        }
        // An AppleDouble file (`._NAME`, `__MACOSX/…/._NAME`) goes with the entry it describes: formats merge it into
        // that entry's attributes only when both are extracted. Disk's rule says which entry that is.
        var attachments: [Int] = []
        var target: [UInt8] = []
        for position in indices where !isSelected[position] && resolver.isVisible(position) {
            let path = self[position].path
            guard let (parent, name) = AppleDouble.target(ofBytes: path.bytes) else { continue }
            target.removeAll(keepingCapacity: true)
            // Unsafe: the path's bytes, read within the loop body (`path` keeps them alive).
            let bytes = unsafe path.buffer
            unsafe target.append(contentsOf: bytes[parent])
            if !parent.isEmpty { target.append(0x2F) }
            unsafe target.append(contentsOf: bytes[name])
            if let described = resolver.lookup(target[...]), isSelected[described] { attachments.append(position) }
        }
        for position in attachments {
            isSelected[position] = true
        }
        if !attachments.isEmpty { choice.selected = indices.filter { isSelected[$0] } }
        var isSource = [Bool](repeating: false, count: count)
        for position in choice.selected where kinds[position] == .hardLink {
            guard let data = resolver.dataEntry(for: position), !isSelected[data], !isSource[data] else { continue }
            isSource[data] = true
        }
        choice.sources = indices.filter { isSource[$0] }
        choice.unmatched = zip(selection.selectors, matched).compactMap { $1 ? nil : $0 }
        return choice
    }
}

/// A selection decided on an archive's catalog, in the format's numbering (each item's
/// ``ArchiveItem/Location/primary``).
struct ChosenEntries {
    /// The selected entries' numbers, in archive order.
    var selected: [Int]
    /// Selected entries and the sources they need.
    var subset: EntrySubset
    var unmatched: [ArchivePath]
}

extension ArchiveReading {
    /// ``ArchiveOptions/selection`` decided on this archive's catalog, or `nil` without a selection.
    func chosenEntries(_ options: ArchiveOptions) async throws(ArchiveError) -> ChosenEntries? {
        guard let selection = options.selection else { return nil }
        let catalog = try await catalog(options: ContentOptions())
        let choice = catalog.extractionChoice(selection)
        let selected = choice.selected.map { catalog.locations[$0].primary }
        return ChosenEntries(
            selected: selected, subset: EntrySubset(selected: selected, sources: choice.sources.map { catalog.locations[$0].primary }),
            unmatched: choice.unmatched
        )
    }
}

/// A selection as a stream walk's filter (`.aar`, `.aea`, `.xip`, tar, cpio: no catalog without a walk): an entry is
/// extracted if the selection matches its name (a folder with what's beneath it) and no earlier entry claimed one of
/// its folders as a link or a file (the first-claim rule ``ArchiveCatalog/extractionChoice(_:)`` applies, from the
/// entries so far, through the same ``PathClaims`` the catalog's resolver keeps). Records which selectors matched.
///
/// `@unchecked Sendable`: Disk calls ``selects(_:kind:ordinal:)`` once per entry, in archive order, from one task, and
/// ``unmatched`` is read after the extraction ends.
final class SelectionFilter: EntryFilter, @unchecked Sendable {
    let selection: EntrySelection
    private var matched: [Bool]
    /// Every name so far, claimed in order (claims keep the names' arena alive).
    private var claims = PathClaims()
    /// Where names are copied, in chunks (no allocation per entry).
    private let arena = NameArena()

    init(_ selection: EntrySelection) {
        self.selection = selection
        matched = [Bool](repeating: false, count: selection.selectors.count)
    }

    func selects(_ path: RawSpan, kind: FilteredEntryKind, ordinal _: Int) -> Bool {
        // Unsafe: the path's bytes, read within the call and copied (normalized) into the arena.
        let name = path.withUnsafeBytes { unsafe ArchivePath(bytes: $0, in: arena) }
        let kind: ArchiveItem.Kind = switch kind {
        case .file: .file
        case .hardLink: .hardLink
        case .directory: .directory
        case .symbolicLink: .symbolicLink
        case .other: .other
        }
        // Never the root (an empty name), nor an entry beneath an earlier link or file; a duplicate is Disk's to
        // resolve, as the catalog's choice leaves it.
        guard claims.record(name, kind: kind) != .shadowed, name.count > 0,
              let selector = selection.matchMatchingSelector(name) else { return false }
        if selector < matched.count { matched[selector] = true }
        return true
    }

    /// The selectors that matched no entry.
    var unmatched: [ArchivePath] {
        zip(selection.selectors, matched).compactMap { $1 ? nil : $0 }
    }
}
