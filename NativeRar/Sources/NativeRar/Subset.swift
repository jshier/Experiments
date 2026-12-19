public extension RarArchive {
    /// The unselected entries that `selected` entries' hard links and file copies need, for an ``EntrySubset``'s
    /// `sources` (``RarExtractionOptions/subset``). Targets are resolved as extraction resolves them (the last entry
    /// before the link at its target's path):
    ///
    /// - A copy's data is the file its target comes to through hard links and copies: that file, if it isn't selected.
    /// - A hard link whose target is selected links it by path; through unselected hard links, the entry they come to,
    ///   the same way. An unselected file there is a source; so is an unselected file copy (written hidden with its own
    ///   metadata, which the link shares), with the file its data comes from if that isn't selected.
    ///
    /// Extraction writes each source under a hidden name and makes the links and copies from it, as unrar extracts an
    /// unselected copy's source to a temporary name.
    ///
    /// - Parameter selected: Entry indices (``RarEntry/index``); out-of-range ones are passed over.
    /// - Returns: The sources' indices, ascending, each once.
    func linkSources(of selected: some Sequence<Int>) -> [Int] {
        let catalog = storage.catalog
        let chosen = Set(selected.lazy.filter { $0 >= 0 && $0 < catalog.count })
        var sources = Set<Int>()
        for index in chosen where catalog.kind(index) == .hardLink || catalog.kind(index) == .fileCopy {
            storage.subsetLink(of: index, isSelected: { chosen.contains($0) }).addSources(to: &sources, storage, isSelected: { chosen.contains($0) })
        }
        return sources.sorted()
    }
}

/// How a hard link or file copy is made in an extraction of a subset (``RarExtractionOptions/subset``).
enum SubsetLink: Equatable {
    /// By the archived target's path, as without a subset (nothing to resolve: it fails as it would).
    case byTarget
    /// A hard link to a selected entry, by that entry's path.
    case byPath(Int)
    /// From a file's token: a selected file (planned for links), or a hidden source.
    case file(Int)
    /// A hard link to an unselected file copy, made hidden from its own source.
    case copy(Int)
    /// A hard link to an unselected symbolic link: a symbolic link with its target (the same item but for its inode).
    case symbolicLink(Int)

    /// The unselected entries it needs written hidden.
    func addSources(to sources: inout Set<Int>, _ storage: ArchiveStorage, isSelected: (Int) -> Bool) {
        switch self {
        case let .file(file) where !isSelected(file):
            sources.insert(file)
        case let .copy(copy):
            sources.insert(copy)
            if let file = storage.copySource(of: copy), !isSelected(file) { sources.insert(file) }
        default:
            break
        }
    }
}

extension ArchiveStorage {
    /// How a hard link or copy at `index` is made in a subset whose selection `isSelected` gives.
    func subsetLink(of index: Int, isSelected: (Int) -> Bool) -> SubsetLink {
        if catalog.kind(index) == .fileCopy {
            // A copy takes only the data: the file it comes to.
            return copySource(of: index).map { .file($0) } ?? .byTarget
        }
        var at = index
        while let named = linkedEntry(of: at) {
            if isSelected(named) { return .byPath(named) }
            switch catalog.kind(named) {
            case .file: return .file(named)
            case .fileCopy: return .copy(named)
            // Each step goes to an earlier entry, so the walk ends.
            case .hardLink: at = named
            default: return .byTarget
            }
        }
        // Not a file, link, or copy there: an unselected symbolic link is made as one.
        if let link = namedSymbolicLink(of: at), !isSelected(link) { return .symbolicLink(link) }
        return .byTarget
    }

    /// The last symbolic link before the hard link at `index` at its target's path, or `nil` (a scan back: only for a
    /// subset's hard links that name no file).
    private func namedSymbolicLink(of index: Int) -> Int? {
        guard let text = catalog.linkTarget(index), let path = RarPaths.target(text) else { return nil }
        for candidate in stride(from: index - 1, through: 0, by: -1)
            where catalog.kind(candidate) == .symbolicLink && catalog.version(candidate) == nil {
            if catalog.withPath(candidate, { RarPaths.destination($0) }) == path { return candidate }
        }
        return nil
    }
}
