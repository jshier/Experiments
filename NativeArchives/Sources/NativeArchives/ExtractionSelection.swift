import Disk

// `extract` with selectors (NativeArchives/ARCHITECTURE.md, "`extract` with selectors"): the catalog decides which
// entries are extracted, and each format is given them in its own terms.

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
    /// Selectors that matched no entry, each with where its path leads through the archive's links.
    package var unmatched: [UnmatchedSelector] = []
}

package extension ArchiveCatalog {
    /// The entries `selection` extracts (`extract` gives it `.subtrees` scope: a folder brings what's beneath it).
    ///
    /// Entries are matched by the names stored, as `list` shows them; links aren't followed (`extract -- link/file`
    /// names nothing unless the archive stores that name), as `tar -x NAME` doesn't. A path's later entries (duplicates)
    /// are never selected: a selector names the path's first entry, under every duplicates policy.
    func extractionChoice(_ selection: EntrySelection) -> ExtractionChoice {
        let resolver = LinkResolver(self)
        var choice = ExtractionChoice()
        var matched = [Bool](repeating: false, count: selection.selectors.count)
        var isSelected = [Bool](repeating: false, count: count)
        for position in indices where resolver.isVisible(position) {
            // Never the root (an empty name), as a stream walk's ``SelectionFilter`` doesn't give it either.
            let path = path(at: position)
            guard path.count > 0, let selector = selection.matchMatchingSelector(path) else { continue }
            // Only its path's claimant: a selector names a path's first entry, whatever the duplicates policy (the
            // stream walk's filter refuses later duplicates the same way).
            guard resolver.claims.claimant(of: path) == position else { continue }
            if selector < matched.count { matched[selector] = true }
            isSelected[position] = true
            choice.selected.append(position)
        }
        // A selector whose matches another selector took first matched all the same.
        selection.creditOverlaps(&matched, names: choice.selected.lazy.map { path(at: $0) })
        // An AppleDouble file (`._NAME`, `__MACOSX/…/._NAME`) goes with the entry it describes: formats merge it into
        // that entry's attributes only when both are extracted. Disk's rule says which entry that is.
        var attachments: [Int] = []
        var target: [UInt8] = []
        for position in indices where !isSelected[position] && resolver.isVisible(position) {
            let item = self[position]
            // A folder named `._NAME` holds no AppleDouble data: it's an entry of its own (`ArchiveTree`'s rule too).
            guard item.kind != .directory else { continue }
            let path = item.path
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
        // Not followed for matching, links still tell where an unmatched selector's entry is stored.
        choice.unmatched = selection.selectors.indices.compactMap { index in
            matched[index] ? nil : resolver.claims.unmatched(selection.selectors[index], forms: selection.literalForms(ofSelector: index), links: self)
        }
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
    var unmatched: [UnmatchedSelector]
}

extension ArchiveReading {
    /// ``ArchiveOptions/selection`` decided on this archive's catalog, or `nil` without a selection.
    func chosenEntries(_ options: ArchiveOptions) async throws(ArchiveError) -> ChosenEntries? {
        guard let selection = options.selection else { return nil }
        let catalog = try await catalog(options: options.contentOptions)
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
/// entries so far, through the same ``PathClaims`` the catalog's resolver keeps), and it's its path's first entry (a
/// later duplicate never is, under every duplicates policy). Records which selectors matched.
///
/// Complete (``isComplete``: the walk may stop) once nothing later can be selected: every selector exact (no glob, not
/// ``EntrySelection/all``), each matched by the whole name of an entry that isn't a folder, and none ever through an
/// ancestor (`Foo` matching `Foo/bar`: `Foo/baz` may come later) or by a folder (its subtree may continue anywhere).
/// After the selector's entry, its path's later entries are duplicates and the names beneath it shadowed: refused.
///
/// `@unchecked Sendable`: Disk calls ``selects(_:kind:linkTarget:ordinal:)`` once per entry, in archive order, from one task, and
/// ``unmatched`` is read after the extraction ends.
package final class SelectionFilter: EntryFilter, @unchecked Sendable {
    let selection: EntrySelection
    private var matched: [Bool]
    /// For one part of an archive made of several (``CompositeReading``): the folder its entries are in, which their names lack. Set
    /// before each part's walk.
    var folder: [UInt8] = []
    /// A part's entry's name in the whole, made here.
    private var wholeName: [UInt8] = []
    /// Every name so far, claimed in order (claims keep the names' arena alive).
    private var claims = PathClaims()
    /// Where names are copied, in chunks (no allocation per entry).
    private let arena = NameArena()
    /// The entries recorded in ``claims`` so far (the next one's number there).
    private var recorded = 0
    /// The symbolic links claiming their paths, and their targets.
    private var links = WalkLinkTargets()
    /// Whether the selection can still become complete: cleared for good by a match through an ancestor or by a folder.
    private var canComplete: Bool
    /// The selectors whose whole-name match the selection still awaits (each owning its path in the selection's table;
    /// a repeated selector's later copies never match, and aren't awaited), and how many.
    private var awaited: [Bool]
    private var unmet = 0
    /// The names selected, with more than one selector (``unmatched``).
    private let keepsNames: Bool
    private var selectedNames: [ArchivePath] = []

    package init(_ selection: EntrySelection) {
        self.selection = selection
        keepsNames = !selection.matchesAll && selection.selectors.count > 1
        matched = [Bool](repeating: false, count: selection.selectors.count)
        awaited = []
        canComplete = Self.canComplete(selection)
        guard canComplete else { return }
        awaited = [Bool](repeating: false, count: selection.selectors.count)
        for index in selection.selectors.indices {
            // The path the selector names (escapes removed where the selection took them so: by its index, since `a\*`
            // as a glob names `a*` and as a literal path `a\*`): its whole-name match gives the selector owning it.
            guard let owner = selection.match(selection.namedPath(ofSelector: index)), owner.isWholeName else {
                // (Every exact selector's path is in the table: never here. Safe: a full walk.)
                canComplete = false
                return
            }
            if !awaited[owner.selector] {
                awaited[owner.selector] = true
                unmet += 1
            }
        }
    }

    /// Whether a walk of `selection` can ever be complete: only exact selectors can be met by one entry each. A
    /// case-insensitive selection can't either: two names a case-sensitive archive holds apart can both match one
    /// selector.
    private static func canComplete(_ selection: EntrySelection) -> Bool {
        !selection.matchesAll && selection.globs == nil && !selection.selectors.isEmpty && !selection.caseInsensitive
    }

    /// Whether nothing later in the walk can be selected (``EntryFilter/isComplete``).
    package var isComplete: Bool {
        canComplete && unmet == 0
    }

    package func selects(_ path: RawSpan, kind: FilteredEntryKind, linkTarget: RawSpan?, ordinal _: Int) -> Bool {
        let name: ArchivePath
        if folder.isEmpty {
            // Unsafe: the path's bytes, read within the call and copied (normalized) into the arena.
            name = path.withUnsafeBytes { unsafe ArchivePath(bytes: $0, in: arena) }
        } else {
            wholeName.removeAll(keepingCapacity: true)
            // Unsafe: as above, copied after the folder's.
            let inPart = path.withUnsafeBytes { unsafe ArchivePath(bytes: $0, in: arena) }
            wholeName.append(contentsOf: folder)
            if inPart.count > 0 { wholeName.append(0x2F) }
            wholeName.append(copying: inPart.bytes)
            name = ArchivePath(bytes: wholeName, in: arena)
        }
        let kind: ArchiveItem.Kind = switch kind {
        case .file: .file
        case .hardLink: .hardLink
        case .directory: .directory
        case .symbolicLink: .symbolicLink
        case .other: .other
        }
        let entry = recorded
        recorded += 1
        let status = claims.record(name, kind: kind)
        // A symbolic link claiming its path: kept to resolve unmatched selectors through after the walk (its target as
        // stored, not normalized: a trailing `/` or a leading one matters). One without a target is kept too, with an
        // empty one, so resolving through it fails as a link, as the catalog's does.
        if status == .claimant, kind == .symbolicLink, !selection.matchesAll {
            // Unsafe: the target's bytes, read within the call and copied into the arena (none for a missing target).
            let target = unsafe linkTarget?.withUnsafeBytes { unsafe ArchivePath(arena: arena, buffer: arena.store($0)) }
                ?? ArchivePath(arena: arena, buffer: arena.store(UnsafeRawBufferPointer(start: nil, count: 0)))
            links.append(entry, target: target)
        }
        // Never the root (an empty name, never a claimant), an entry beneath an earlier link or file, or a later entry
        // at a claimed path (a duplicate), as the catalog's choice.
        guard status == .claimant, name.count > 0, let match = selection.match(name) else { return false }
        if match.selector < matched.count { matched[match.selector] = true }
        // For the selectors whose matches others took first (``EntrySelection/creditOverlaps(_:names:)``): a name in the
        // arena, no copy (one selector can't be overlapped).
        if keepsNames { selectedNames.append(name) }
        if canComplete {
            if !match.isWholeName || kind == .directory {
                canComplete = false
            } else if awaited[match.selector] {
                awaited[match.selector] = false
                unmet -= 1
            }
        }
        return true
    }

    /// The selectors that matched no entry, each with where its path leads through the links the walk claimed with
    /// (resolved over the walk's claims: no second walk). A complete walk (stopped early) matched every selector.
    package var unmatched: [UnmatchedSelector] {
        var matched = matched
        selection.creditOverlaps(&matched, names: selectedNames)
        return selection.selectors.indices.compactMap { index in
            matched[index] ? nil : claims.unmatched(selection.selectors[index], forms: selection.literalForms(ofSelector: index), links: links)
        }
    }
}
