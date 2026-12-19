public import Bytes
public import Disk
import Foundation
import Synchronization

// Reading entries' contents without extracting: a catalog of the entries, a selection of them, and reads into a sink,
// the same for every format (Writeups/Unwrap-Inspect-Plan-2026-12-18.md). Public: the `unwrap` tool's `cat` and `list`,
// and the app's browsing, are clients.

// MARK: Names

/// Names' bytes in chunks that never move, so a name handed out while a catalog is still being built stays valid, and
/// nothing is copied when more names are added (a `[UInt8]` arena would be copied whole by every append while any name
/// shared it: quadratic for a walk whose sink keeps names).
///
/// Unchecked `Sendable`: a chunk's bytes are written once, by the catalog's builder, before any name pointing into them
/// exists, and never moved or written again; they're freed when the last name or catalog holding the arena goes. The
/// chunk table itself is touched only by the builder (``store(_:)``), never through a name.
@safe
final class NameArena: @unchecked Sendable {
    /// Each chunk's memory, and the bytes used of the last.
    private var chunks: [UnsafeMutableRawBufferPointer] = unsafe []
    private var used = 0
    /// A chunk's size: names are about 60 bytes (Xcode's 170 K make about 160 chunks). A longer name gets a chunk of its
    /// own size; a lone name's arena (`chunkSize` 0) holds just it.
    let chunkSize: Int

    init(chunkSize: Int = 64 << 10) {
        self.chunkSize = chunkSize
    }

    /// Copies `bytes` into the arena: where they are now, for as long as the arena lives.
    func store(_ bytes: some Collection<UInt8>) -> UnsafeRawBufferPointer {
        let count = bytes.count
        guard count > 0 else { return unsafe UnsafeRawBufferPointer(start: nil, count: 0) }
        if unsafe chunks.isEmpty || chunks[chunks.count - 1].count - used < count {
            // Unsafe: raw memory owned by the arena, freed in `deinit`.
            unsafe chunks.append(UnsafeMutableRawBufferPointer.allocate(byteCount: Swift.max(chunkSize, count), alignment: 1))
            used = 0
        }
        // Unsafe: `count` bytes at `used` in the last chunk. Safe: the check above leaves at least `count` free.
        let destination = unsafe UnsafeMutableRawBufferPointer(rebasing: chunks[chunks.count - 1][used..<used + count])
        unsafe destination.copyBytes(from: bytes)
        used += count
        return UnsafeRawBufferPointer(destination)
    }

    deinit {
        for unsafe chunk in unsafe chunks {
            unsafe chunk.deallocate()
        }
    }
}

/// An entry's name as the archive stores it, normalized (no leading `./` or `/`, no trailing `/`): bytes, shown as text
/// only when printed. A name from a catalog points into the catalog's storage (no allocation per name) and keeps it
/// alive.
@safe
public struct ArchivePath: @unchecked Sendable, Hashable, Comparable, CustomStringConvertible {
    // Unchecked `Sendable`: `base` points into `arena`'s immutable bytes, which `arena` keeps alive.
    let arena: NameArena
    let base: UnsafeRawPointer?
    /// The name's length in bytes.
    public let count: Int

    /// A name at `buffer` in `arena`.
    init(arena: NameArena, buffer: UnsafeRawBufferPointer) {
        self.arena = arena
        unsafe base = buffer.baseAddress
        count = buffer.count
    }

    /// A name of `bytes`, as given (normalized: a leading `./` or `/`, and a trailing `/`, dropped).
    public init(bytes: some BidirectionalCollection<UInt8>) {
        self.init(bytes: bytes, in: NameArena(chunkSize: 0))
    }

    /// A name of `bytes` (normalized) stored in `arena`: names made together (a selection's) share chunks.
    init(bytes: some BidirectionalCollection<UInt8>, in arena: NameArena) {
        let normalized = Self.normalized(bytes)
        unsafe self.init(arena: arena, buffer: arena.store(normalized))
    }

    /// A name of `string`'s UTF-8 (normalized as ``init(bytes:)`` does).
    public init(_ string: String) {
        self.init(bytes: string.utf8)
    }

    /// The name's bytes, valid while the name is.
    public var bytes: RawSpan {
        @_lifetime(borrow self)
        get {
            // Unsafe: the name's bytes. Safe: they live as long as `arena`, which `self` holds.
            let span = unsafe RawSpan(_unsafeBytes: buffer)
            return unsafe _overrideLifetime(span, borrowing: self)
        }
    }

    var buffer: UnsafeRawBufferPointer { unsafe UnsafeRawBufferPointer(start: base, count: count) }

    /// The name as text: UTF-8, with any byte that isn't replaced (U+FFFD).
    public var description: String { unsafe String(decoding: buffer, as: UTF8.self) }

    /// The name as text if it's valid UTF-8.
    public var validatedString: String? { unsafe String(validating: buffer, as: UTF8.self) }

    public static func ==(a: ArchivePath, b: ArchivePath) -> Bool {
        guard a.count == b.count else { return false }
        if unsafe a.count == 0 || a.base == b.base { return true }
        // Unsafe: both names' bytes, `count` each. Safe: each points into an arena it keeps alive.
        return unsafe memcmp(a.base!, b.base!, a.count) == 0
    }

    public func hash(into hasher: inout Hasher) {
        unsafe hasher.combine(bytes: buffer)
    }

    /// Byte order (what a sorted listing shows).
    public static func <(a: ArchivePath, b: ArchivePath) -> Bool {
        let common = Swift.min(a.count, b.count)
        if common > 0 {
            // Unsafe: `common` bytes of each name. Safe: within both.
            let order = unsafe memcmp(a.base!, b.base!, common)
            if order != 0 { return order < 0 }
        }
        return a.count < b.count
    }

    /// The name less its last component (`a/b/c` → `a/b`), or `nil` for a name of one component.
    public var parent: ArchivePath? {
        guard count > 0 else { return nil }
        var index = count - 1
        // Unsafe: bytes within the name.
        while index > 0, unsafe buffer[index] != 0x2F {
            index -= 1
        }
        guard index > 0 else { return nil }
        return unsafe ArchivePath(arena: arena, buffer: UnsafeRawBufferPointer(rebasing: buffer[..<index]))
    }

    /// `name` without leading `./` and `/` (repeated) or a trailing `/` (one, so a directory's `d/` is `d`).
    static func normalized<Name: BidirectionalCollection<UInt8>>(_ name: Name) -> Name.SubSequence {
        var name = name[...]
        while true {
            if name.first == 0x2F {
                name = name.dropFirst()
            } else if name.first == 0x2E, name.dropFirst().first == 0x2F {
                name = name.dropFirst(2)
            } else {
                break
            }
        }
        if name.last == 0x2F { name = name.dropLast() }
        return name
    }
}

// MARK: Items and the catalog

/// One of an archive's entries: what it is, how large, and where its data is.
public struct ArchiveItem: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case file, directory, symbolicLink, hardLink, other
    }

    /// Where an entry's data is, as its format finds it again: opaque outside the archive layer.
    public struct Location: Sendable, Hashable {
        /// An entry's index (ZIP, 7z, RAR, StuffIt, XAR, Mac encodings) or its header's offset in the decoded stream
        /// (the Apple formats, tar, cpio).
        package var primary: Int
        /// A second coordinate where the format needs one (a StuffIt fork, a pbz block), else 0.
        package var secondary: Int

        package init(primary: Int, secondary: Int = 0) {
            self.primary = primary
            self.secondary = secondary
        }
    }

    public internal(set) var path: ArchivePath
    public internal(set) var kind: Kind
    /// A file's size in bytes, or `nil` where the format doesn't say without decoding (a gzip file's).
    public internal(set) var size: Int?
    /// Bytes the entry takes in the archive, where the format says.
    public internal(set) var storedSize: Int?
    public internal(set) var modificationTime: Timestamp?
    /// Permission bits (and setuid, setgid, sticky), where the format records them.
    public internal(set) var mode: UInt16?
    /// A symbolic link's target, or a hard link's (its path), as stored.
    public internal(set) var linkTarget: ArchivePath?
    public internal(set) var isEncrypted: Bool
    public internal(set) var location: Location
    /// The item's position in its catalog: archive order (the catalog holds the archive's entries as they are, none
    /// made up or merged).
    public internal(set) var index: Int
    /// The catalog's archive (``ArchiveCatalog/archiveID``).
    let archiveID: UInt64

    public var id: Int { index }

    public static func ==(a: ArchiveItem, b: ArchiveItem) -> Bool { a.archiveID == b.archiveID && a.index == b.index }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(archiveID)
        hasher.combine(index)
    }
}

/// Every entry of an archive, in archive order, as the archive holds them (no entries made up or merged): names in an
/// arena of chunks and the rest in parallel arrays, so 170,000 entries (Xcode's) make about 160 allocations for names
/// and a few dozen for the arrays (they grow by doubling).
///
/// A catalog belongs to the archive that made it: a read given items of another archive's catalog is refused.
@safe
public struct ArchiveCatalog: @unchecked Sendable, RandomAccessCollection {
    // Unchecked `Sendable`: the name pointers point into `arena`'s immutable bytes, which `arena` keeps alive; the
    // arena's chunk table is written only by the catalog's builder (``append(name:…)``), never by a copy's reader.
    let arena = NameArena()
    /// The archive the catalog describes (``Archive``'s, set when it's made).
    package internal(set) var archiveID: UInt64 = 0
    /// Whether every entry is here: a walk stopped early (every exact selector found, or a sink's stop) records only the
    /// entries before its stop, a prefix of the whole catalog (the same indices).
    public internal(set) var isComplete = true
    private var nameBases: [UnsafeRawPointer?] = unsafe []
    private var nameCounts: [Int32] = []
    /// A link's target as an index into `targets`, or -1.
    private var targetIndices: [Int32] = []
    private var targets: [UnsafeRawBufferPointer] = unsafe []
    package private(set) var kinds: [ArchiveItem.Kind] = []
    /// -1 for unknown.
    private var sizes: [Int] = []
    private var storedSizes: [Int] = []
    private var modificationTimes: [Timestamp?] = []
    /// -1 for unknown.
    private var modes: [Int32] = []
    private var encrypted: [Bool] = []
    package private(set) var locations: [ArchiveItem.Location] = []
    /// Hard-link clusters (Apple Archive's and cpio's), by entry: every name of one file carries its cluster, one of
    /// them its data. Sparse: few entries are in one.
    package private(set) var hardLinkClusters: [Int: UInt64] = [:]

    public init() {}

    /// A catalog with room for `count` entries.
    package init(reservingCapacity count: Int) {
        unsafe nameBases.reserveCapacity(count)
        nameCounts.reserveCapacity(count)
        targetIndices.reserveCapacity(count)
        kinds.reserveCapacity(count)
        sizes.reserveCapacity(count)
        storedSizes.reserveCapacity(count)
        modificationTimes.reserveCapacity(count)
        modes.reserveCapacity(count)
        encrypted.reserveCapacity(count)
        locations.reserveCapacity(count)
    }

    /// Adds an entry: its name normalized (``ArchivePath``) and copied into the arena, a link's target as stored.
    ///
    /// - Returns: The entry's index.
    @discardableResult
    package mutating func append(
        name: some BidirectionalCollection<UInt8>, kind: ArchiveItem.Kind, size: Int?, storedSize: Int?, modificationTime: Timestamp?,
        mode: UInt16?, linkTarget: some Collection<UInt8>?, isEncrypted: Bool, location: ArchiveItem.Location,
        hardLinkCluster: UInt64? = nil
    ) -> Int {
        // No copy on the way: the name is normalized as a slice of the caller's bytes, then stored.
        let stored = unsafe arena.store(ArchivePath.normalized(name))
        unsafe nameBases.append(stored.baseAddress)
        nameCounts.append(Int32(clamping: stored.count))
        if let linkTarget {
            targetIndices.append(Int32(clamping: unsafe targets.count))
            unsafe targets.append(arena.store(linkTarget))
        } else {
            targetIndices.append(-1)
        }
        kinds.append(kind)
        sizes.append(size ?? -1)
        storedSizes.append(storedSize ?? -1)
        modificationTimes.append(modificationTime)
        modes.append(mode.map { Int32($0) } ?? -1)
        encrypted.append(isEncrypted)
        locations.append(location)
        if let hardLinkCluster { hardLinkClusters[kinds.count - 1] = hardLinkCluster }
        return kinds.count - 1
    }

    public var startIndex: Int { 0 }
    public var endIndex: Int { kinds.count }

    /// Item `index`'s name.
    public func path(at index: Int) -> ArchivePath {
        unsafe ArchivePath(arena: arena, buffer: UnsafeRawBufferPointer(start: nameBases[index], count: Int(nameCounts[index])))
    }

    public subscript(index: Int) -> ArchiveItem {
        let target = targetIndices[index]
        return ArchiveItem(
            path: path(at: index),
            kind: kinds[index],
            size: sizes[index] < 0 ? nil : sizes[index],
            storedSize: storedSizes[index] < 0 ? nil : storedSizes[index],
            modificationTime: modificationTimes[index],
            mode: modes[index] < 0 ? nil : UInt16(modes[index]),
            linkTarget: target < 0 ? nil : unsafe ArchivePath(arena: arena, buffer: targets[Int(target)]),
            isEncrypted: encrypted[index],
            location: locations[index],
            index: index,
            archiveID: archiveID
        )
    }

    /// The first item named `path` (normalized), or `nil`. (Linear: the plan's phase 2 adds an index and link
    /// resolution.)
    public func firstIndex(of path: ArchivePath) -> Int? {
        indices.first { self.path(at: $0) == path }
    }
}

// MARK: Selection

/// Which entries a read or a listing takes: exact paths and shell globs, compiled once.
///
/// A selector with an unescaped `*`, `?`, or `[` is a glob and also a literal path (it selects entries equal to it and
/// entries it matches); `literal` makes every selector a literal path. Selectors are normalized as names are
/// (``ArchivePath``), and each matches its NFC and NFD forms: names match exactly in case but insensitively to
/// normalization, as a Mac volume treats them (a path's NFC and NFD forms are one path, claimed by the first entry of
/// either; case isn't folded, since that depends on the volume).
public struct EntrySelection: Sendable {
    /// What a selector naming a directory takes.
    public enum Scope: Sendable {
        /// The entry itself (`cat`).
        case entries
        /// The entry and everything under it (`extract`, `list`, `test`).
        case subtrees
    }

    /// Exact paths (each normalization form) to their selector's index.
    let exact: SelectorTable
    /// Globs (each normalization form), compiled; ``globSelectors`` maps a glob's index to its selector's.
    var globs: GlobSet?
    var globSelectors: [Int] = []
    /// The selectors as given (normalized), in order: ``ContentReadResult/unmatched`` names those that matched
    /// nothing.
    public let selectors: [ArchivePath]
    public let scope: Scope
    /// Whether every entry is selected (no selectors).
    public let matchesAll: Bool
    /// The selectors with escapes that name their unescaped path (not compiled `literal`): what resolving through links
    /// takes them as (usually empty).
    private(set) var unescapedSelectors: Set<ArchivePath> = []

    /// Every entry.
    public static let all = EntrySelection(matchesAll: true)

    private init(matchesAll: Bool) {
        self.matchesAll = matchesAll
        selectors = []
        scope = .subtrees
        exact = SelectorTable([], selectors: [])
    }

    /// Compiles `selectors` (paths and globs, as typed).
    public init(_ selectors: [String], scope: Scope = .entries, literal: Bool = false) {
        let arena = NameArena()
        self.init(paths: selectors.map { ArchivePath(bytes: $0.utf8, in: arena) }, scope: scope, literal: literal)
    }

    /// Compiles `paths` (names as bytes: `--paths-from`'s `base64:` lines, a catalog's names), and `literalPaths`, which
    /// are names only, never globs (``selectors`` holds both, `paths` first).
    public init(paths: [ArchivePath], literalPaths: [ArchivePath] = [], scope: Scope = .entries, literal: Bool = false) {
        matchesAll = false
        selectors = paths + literalPaths
        self.scope = scope
        var patterns: [[UInt8]] = []
        let arena = NameArena()
        // Each exact form and its selector, in order (the table keeps a form's first selector).
        var names: [ArchivePath] = []
        var owners: [Int] = []
        names.reserveCapacity(selectors.count)
        owners.reserveCapacity(selectors.count)
        var forms: [ArchivePath] = []
        for (index, path) in selectors.enumerated() {
            // A glob is also its literal path, escapes removed (`Foo \[1].txt` names `Foo [1].txt`).
            let isLiteral = literal || index >= paths.count
            let isGlob = !isLiteral && Self.isGlob(path)
            let named = isLiteral ? path : Self.unescaped(path)
            if !isLiteral, named != path { unescapedSelectors.insert(path) }
            let start = names.count
            Self.appendNormalizationForms(of: named, in: arena, to: &names)
            for _ in start..<names.count {
                owners.append(index)
            }
            if isGlob {
                forms.removeAll(keepingCapacity: true)
                Self.appendNormalizationForms(of: path, in: arena, to: &forms)
                for form in forms {
                    // Unsafe: the form's bytes, copied within the call.
                    patterns.append(unsafe Array(form.buffer))
                    globSelectors.append(index)
                }
            }
        }
        exact = SelectorTable(names, selectors: owners)
        if !patterns.isEmpty { globs = GlobSet(patterns) }
    }

    /// Whether `name` (normalized, as a catalog holds it) is selected.
    public func matches(_ name: ArchivePath) -> Bool {
        matchMatchingSelector(name) != nil
    }

    /// The index of a selector `name` matches (the first exact one, else the first glob), or `nil`.
    package func matchMatchingSelector(_ name: ArchivePath) -> Int? {
        if matchesAll { return 0 }
        // Unsafe: the name's bytes, read within the call (`name` keeps them alive).
        let buffer = unsafe name.buffer
        guard scope == .subtrees else {
            if exact.mayHold(count: buffer.count), let index = unsafe exact.find(buffer, hash: SelectorTable.hash(buffer)) {
                return index
            }
            if let globs, let glob = globs.firstMatch(name.bytes) { return globSelectors[glob] }
            return nil
        }
        return unsafe matchingSelectorInSubtrees(name, buffer)
    }

    /// The most ancestors (slashes) whose hashes one pass over a name keeps; a deeper name's further ancestors are
    /// hashed on their own.
    private static let keptAncestorHashes = 32

    /// ``matchMatchingSelector(_:)`` for ``Scope/subtrees``: the name, then its ancestors deepest first (each prefix
    /// before a `/` past the first byte), each exact then glob. One pass of CRC-32 over the name gives the hash of every
    /// prefix as long as some exact name (each hashed only up to the next such prefix, a call each); no `ArchivePath`
    /// is made per ancestor.
    private func matchingSelectorInSubtrees(_ name: ArchivePath, _ buffer: UnsafeRawBufferPointer) -> Int? {
        let bytes = name.bytes
        // Each kept ancestor's end (high 32 bits) and, where its length is an exact name's, its hash (low 32).
        var ancestors = InlineArray<32, UInt64>(repeating: 0)
        var slashes = 0
        var hash: UInt32 = 0
        var hashed = 0
        var next = bytes.byteCount > 1 ? SIMDSearch.firstSlash(bytes, from: 1) : nil
        while let slash = next {
            if exact.mayHold(count: slash) {
                // Unsafe: bytes `hashed..<slash` of the name.
                hash = unsafe SelectorTable.hash(UnsafeRawBufferPointer(rebasing: buffer[hashed..<slash]), continuing: hash)
                hashed = slash
            }
            if slashes < Self.keptAncestorHashes { ancestors[slashes] = UInt64(slash) << 32 | UInt64(hash) }
            slashes &+= 1
            next = SIMDSearch.firstSlash(bytes, from: slash &+ 1)
        }
        if exact.mayHold(count: buffer.count) {
            // Unsafe: the name's bytes from the last hashed prefix.
            hash = unsafe SelectorTable.hash(UnsafeRawBufferPointer(rebasing: buffer[hashed...]), continuing: hash)
            if let index = unsafe exact.find(buffer, hash: hash) { return index }
        }
        if let globs, let glob = globs.firstMatch(bytes) { return globSelectors[glob] }
        var end = bytes.byteCount
        while slashes > 0 {
            slashes &-= 1
            let kept = slashes < Self.keptAncestorHashes
            if kept {
                end = Int(truncatingIfNeeded: ancestors[slashes] >> 32)
            } else if let slash = SIMDSearch.lastSlash(bytes, before: end, notBefore: 1) {
                end = slash
            } else {
                break
            }
            if exact.mayHold(count: end) {
                // Unsafe: the name's first `end` bytes.
                let prefix = unsafe UnsafeRawBufferPointer(rebasing: buffer[..<end])
                let prefixHash = unsafe kept ? UInt32(truncatingIfNeeded: ancestors[slashes]) : SelectorTable.hash(prefix)
                if let index = unsafe exact.find(prefix, hash: prefixHash) { return index }
            }
            if let globs, let glob = globs.firstMatch(bytes.extracting(0..<end)) { return globSelectors[glob] }
        }
        return nil
    }

    /// Whether a walk can stop once every selector has matched: exact paths only, each naming one entry.
    package var canStopWhenFound: Bool {
        !matchesAll && globs == nil && scope == .entries
    }

    /// `path` with its backslash escapes removed (a trailing backslash kept).
    static func unescaped(_ path: ArchivePath) -> ArchivePath {
        // Unsafe: the name's bytes, read within the call.
        guard unsafe path.buffer.contains(0x5C) else { return path }
        var bytes: [UInt8] = []
        var escaped = false
        for unsafe byte in unsafe path.buffer {
            if !escaped, byte == 0x5C {
                escaped = true
                continue
            }
            escaped = false
            bytes.append(byte)
        }
        if escaped { bytes.append(0x5C) }
        return ArchivePath(bytes: bytes)
    }

    /// The longest selector compiled as a glob (4 KiB: four times `PATH_MAX`).
    package static let maximumGlobLength = 4096

    /// Whether `selector` has an unescaped `*`, `?`, or `[`.
    static func isGlob(_ selector: ArchivePath) -> Bool {
        // Longer: a literal path only (compiling is quadratic in unclosed `[`s; no real glob is this long).
        guard selector.count <= maximumGlobLength else { return false }
        var escaped = false
        for unsafe byte in unsafe selector.buffer {
            if escaped {
                escaped = false
            } else if byte == 0x5C {
                escaped = true
            } else if byte == 0x2A || byte == 0x3F || byte == 0x5B {
                return true
            }
        }
        return false
    }

    /// Appends `path`, and its NFC and NFD forms where it's UTF-8 and they differ, to `forms` (no array per path: an
    /// ASCII path, most of them, appends only itself).
    static func appendNormalizationForms(of path: ArchivePath, in arena: NameArena, to forms: inout [ArchivePath]) {
        let start = forms.count
        forms.append(path)
        // ASCII is its own NFC and NFD form.
        guard unsafe path.buffer.contains(where: { $0 >= 0x80 }), let text = path.validatedString else { return }
        for form in [text.precomposedStringWithCanonicalMapping, text.decomposedStringWithCanonicalMapping] {
            let other = ArchivePath(bytes: form.utf8, in: arena)
            if !forms[start...].contains(other) { forms.append(other) }
        }
    }
}

// MARK: Requests, options, results

/// What a read takes from an archive.
public struct ContentRequest: Sendable {
    /// Which entries.
    public enum Entries: Sendable {
        /// The entries a selection picks, found as the read goes (a stream format's walk stops once each exact path
        /// has matched, with ``Occurrence/first``).
        case selection(EntrySelection)
        /// Entries of this archive's catalog, by index.
        case items([Int], of: ArchiveCatalog)
    }

    /// Which of the entries sharing a name.
    public enum Occurrence: Sendable {
        /// The first (what expanding would write).
        case first
        /// Every one, in archive order. A path through a link names only what the link leads to (the claimant of each
        /// path it passes), not the later duplicates there.
        case all
    }

    public var entries: Entries
    /// Bytes within each entry (clamped to it); `nil` for all of it.
    public var range: Range<Int>?
    public var occurrence: Occurrence
    /// Whether a path through an in-archive symbolic link resolves through it (contained in the archive).
    public var followsLinks: Bool

    public init(_ entries: Entries, range: Range<Int>? = nil, occurrence: Occurrence = .first, followsLinks: Bool = true) {
        self.entries = entries
        self.range = range
        self.occurrence = occurrence
        self.followsLinks = followsLinks
    }
}

/// How contents are read.
public struct ContentOptions: Sendable {
    /// Entries, segments, or blocks decoded at once (`nil`: each format's own default).
    public var decoders: Int?
    /// The most bytes of decoded data held at once (`nil`: the format's default for reading, about twice the
    /// decoders' worth of segments).
    public var memoryBudget: Int?
    /// Whether checksums, CRCs, and MACs are checked (off: `--no-verify`).
    public var verifies = true
    /// Where progress is counted, for a client to poll (Disk's `ExtractionProgress`): `entries` the entries given,
    /// `bytes` the archive's data decoded so far (a walk's stream; the selected entries' contents otherwise), against
    /// expected totals set when known (the stream's size; the selected entries' sizes).
    public var progress: ExtractionProgress?
    /// The archive read: the id catalogs made during the read carry, so items given are equal to the catalog's.
    var archiveID: UInt64 = 0

    public init() {}
}

/// What a read found.
public struct ContentReadResult: Sendable {
    /// The selectors that matched no entry, in the order given; empty when a sink stopped the read
    /// (``stoppedEarly``): what the read didn't reach is unknown, not missing.
    public var unmatched: [ArchivePath] = []
    /// The catalog the read made or used: a stream format's walk records every entry it passed (all of them, unless
    /// it stopped early), so a client can keep it rather than walk again.
    public var catalog: ArchiveCatalog?
    /// Whether a sink stopped the read (``ContentFlow/stop``). A walk that ends early because every exact selector was
    /// found isn't stopped; its catalog says it's incomplete (``ArchiveCatalog/isComplete``).
    public var stoppedEarly = false

    public init() {}
}

// MARK: Sinks

/// Whether an entry's bytes were checked.
public enum Verification: Sendable {
    /// Its CRC, checksum, or MAC matched (or every segment's, for an `.aea`).
    case checked
    /// Nothing checked them (the reason given).
    case unchecked(UncheckedReason)
    /// The entry's own check failed (its CRC, checksum, size): the bytes given are wrong. Damage to the container (an
    /// `.aea` segment's MAC, a broken header) is thrown instead.
    case failed(ArchiveError)

    public enum UncheckedReason: Sendable {
        /// The format has no checksum (tar, cpio, a plain `.aar`).
        case noChecksum
        /// A range that stopped short of the entry's end.
        case partialRange
        /// Checking was turned off (``ContentOptions/verifies``).
        case disabled
        /// The entry has no contents (a directory, a link not followed, a special file).
        case noContents
        /// The sink skipped the rest of the entry.
        case skipped
    }
}

/// Where a read's bytes go: each entry begins, its pieces follow in order, and it ends with whether it was checked.
///
/// Pieces are spans valid only for the call (copy what's kept); a format gives pieces of at least 64 KiB where its data
/// allows. The methods are synchronous, on the read's thread. An app keeps the sink in a local variable (a value) and
/// publishes what it gathered after the read returns: a main-actor-isolated object can't be the sink (the read runs off
/// the main actor).
///
/// Items are given in archive order of their data: an entry whose data the format stores under a later name (a cpio
/// hard link's) comes when its data does; ``ArchiveItem/index`` is always its archive position.
public protocol ContentSink: ~Copyable {
    /// An entry's contents begin: ``ContentFlow/continue`` to read it, ``ContentFlow/skipEntry`` to skip it.
    mutating func begin(_ item: ArchiveItem) -> ContentFlow
    /// The next piece of the current entry's contents.
    mutating func piece(_ bytes: RawSpan) -> ContentFlow
    /// The current entry is done: whether its bytes were checked.
    mutating func end(_ item: ArchiveItem, verification: Verification) -> ContentFlow
}

// MARK: What the formats' reads share

/// Why a format's decoding loop stopped early: past the request's range, the sink skipped the entry, or it stopped.
enum ContentRangeStop: Error {
    case rangeEnd, skipped, stopped
}

extension Verification {
    /// A format's check result, its failure as the archive layer's error.
    init<Failure>(_ check: ContentCheck<Failure>, _ wrap: (Failure) -> ArchiveError) {
        self = switch check {
        case .checked: .checked
        case .noChecksum: .unchecked(.noChecksum)
        case .partialRange: .unchecked(.partialRange)
        case .skipped: .unchecked(.skipped)
        case .disabled: .unchecked(.disabled)
        case .noContents: .unchecked(.noContents)
        case let .failed(error): .failed(wrap(error))
        }
    }
}

enum ContentSelection {
    /// The catalog indices `request` takes, in archive order (its items, or those its selection matches; with
    /// ``ContentRequest/Occurrence/first``, each name's first), and the selectors that matched nothing. Following links,
    /// a selection skips entries beneath an earlier link or file (``PathClaims``): a selector naming one resolves
    /// through the link afterwards.
    static func indices(for request: ContentRequest, in catalog: ArchiveCatalog) -> (indices: [Int], unmatched: [ArchivePath]) {
        switch request.entries {
        case let .items(indices, _):
            return (indices.sorted(), [])
        case let .selection(selection):
            var indices: [Int] = []
            var seen: Set<ArchivePath> = []
            var matched = [Bool](repeating: false, count: selection.selectors.count)
            let claims = request.followsLinks ? PathClaims(catalog) : nil
            for index in catalog.indices {
                let path = catalog.path(at: index)
                guard let selector = selection.matchMatchingSelector(path) else { continue }
                if let claims {
                    // As a walk decides: never the root (an empty name), nor an entry beneath an earlier link or file;
                    // with `.first`, only the entry claiming its path.
                    guard path.count > 0, !claims.isShadowed(index) else { continue }
                    if request.occurrence == .first, claims.claimant(of: path) != index { continue }
                } else if request.occurrence == .first, !seen.insert(path).inserted {
                    if !selection.matchesAll { matched[selector] = true }
                    continue
                }
                if !selection.matchesAll { matched[selector] = true }
                indices.append(index)
            }
            let unmatched = zip(selection.selectors, matched).compactMap { $1 ? nil : $0 }
            return (indices, unmatched)
        }
    }
}

/// The read every format with an index takes (7z, RAR, StuffIt, XAR, the Mac encodings): the request's items found in
/// the catalog, the format's primitive given their locations, and each answer passed between it and the sink.
enum IndexedContentRead {
    /// Runs `read` (the format's primitive over locations, in any order; it reads in its own data order) for the
    /// items `request` takes from `catalog`, into `sink`.
    ///
    /// - Parameters:
    ///   - madeCatalog: Whether the read made `catalog` (it's returned in the result then).
    ///   - wrap: The format's error as the archive layer's (credentials asked for, as the adapter's extraction does).
    static func run<Sink: ContentSink & ~Copyable, Failure: Error & Sendable>(
        _ request: ContentRequest, catalog: ArchiveCatalog, madeCatalog: Bool, options: ContentOptions, into sink: inout Sink,
        wrap: @escaping (Failure) -> ArchiveError,
        read: (
            _ locations: [ArchiveItem.Location], _ begin: (ArchiveItem.Location) -> ContentFlow, _ piece: (RawSpan) -> ContentFlow,
            _ end: (ArchiveItem.Location, ContentCheck<Failure>) -> ContentFlow
        ) throws(Failure) -> Bool
    ) throws(ArchiveError) -> ContentReadResult {
        let selected = ContentSelection.indices(for: request, in: catalog)
        var result = ContentReadResult()
        result.unmatched = selected.unmatched
        if madeCatalog { result.catalog = catalog }
        var byLocation: [ArchiveItem.Location: Int] = [:]
        byLocation.reserveCapacity(selected.indices.count)
        var expectedBytes = 0
        for index in selected.indices {
            byLocation[catalog.locations[index]] = index
            expectedBytes &+= catalog[index].size ?? 0
        }
        options.progress?.setExpected(entries: selected.indices.count, bytes: expectedBytes)
        let progress = options.progress?.slot(0)
        do throws(Failure) {
            result.stoppedEarly = try read(selected.indices.map { catalog.locations[$0] }, { location in
                // A location the catalog doesn't have can't come from the format (it reads only what it's given).
                guard let index = byLocation[location] else { return .stop }
                return sink.begin(catalog[index])
            }, { bytes in
                progress?.add(entries: 0, bytes: bytes.byteCount)
                return sink.piece(bytes)
            }, { location, check in
                progress?.add(entries: 1, bytes: 0)
                guard let index = byLocation[location] else { return .stop }
                return sink.end(catalog[index], verification: Verification(check, wrap))
            })
        } catch {
            throw wrap(error)
        }
        return result
    }
}

extension ArchiveItem.Location {
    /// A resource fork's location: its entry's, with ``secondary`` 1.
    static func resourceFork(of entry: Int) -> ArchiveItem.Location { ArchiveItem.Location(primary: entry, secondary: 1) }
}

/// A resource fork's name in a catalog: its file's, then `/..namedfork/rsrc`, as macOS names it.
let resourceForkSuffix = Array("/..namedfork/rsrc".utf8)

// MARK: Reading

/// A process-wide counter naming each opened archive, so a catalog can be told apart from another archive's.
let archiveIDs = Atomic<UInt64>(0)

public extension Archive {
    /// Every entry, its metadata, and where its data is, in archive order: free for formats with a directory (ZIP, 7z,
    /// RAR, StuffIt, XAR, the Mac encodings); a walk of the headers for the stream formats (`.aea`, `.aar`, `.xip`, tar,
    /// cpio).
    ///
    /// - Throws: The format's error for a damaged directory or stream; a cancellation.
    @concurrent
    func catalog(options: ContentOptions = .init()) async throws(ArchiveError) -> ArchiveCatalog {
        var catalog = try await reading.catalog(options: options)
        catalog.archiveID = id
        return catalog
    }

    /// Reads the contents `request` asks for into `sink`, decoding only what the entries need where the format allows
    /// (an entry alone, a solid folder once, a walk stopped early).
    ///
    /// - Returns: The selectors that matched nothing, and the catalog the read made.
    /// - Throws: ``ArchiveError/invalidRequest(_:)`` for items of another archive's catalog; the format's error for
    ///   damage (a failed check of an entry's own bytes is given to the sink as ``Verification/failed(_:)`` instead,
    ///   and the read goes on); ``ArchiveError/credential(_:)`` for a password found wrong before anything of that
    ///   entry was given (a retry reads the remaining entries again: the sink has had those before it); a
    ///   cancellation.
    @concurrent @discardableResult
    func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions = .init(), into sink: inout sending Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        if case let .items(indices, catalog) = request.entries {
            guard catalog.archiveID == id else { throw .invalidRequest("items of another archive’s catalog") }
            guard indices.allSatisfy(catalog.indices.contains) else { throw .invalidRequest("an item index past the catalog’s end") }
        }
        var options = options
        options.archiveID = id
        var result: ContentReadResult
        if request.followsLinks {
            result = try await readFollowingLinks(request, options: options, into: &sink)
        } else {
            result = try await reading.read(request, options: options, into: &sink)
            result.catalog?.archiveID = id
        }
        // What a stopped read didn't reach is unknown, not missing.
        if result.stoppedEarly { result.unmatched = [] }
        return result
    }

    /// The contents of the entry at `path` (through in-archive links), or of `range` of it.
    ///
    /// - Parameter limit: The most bytes returned: a larger entry (or range) throws ``ArchiveError/invalidRequest(_:)``
    ///   rather than filling memory.
    /// - Throws: ``ArchiveError/entryNotFound(_:)`` if no entry has that path; what ``read(_:options:into:)`` throws;
    ///   ``ArchiveError/invalidRequest(_:)`` past `limit`; a failed check.
    @concurrent
    func contents(of path: ArchivePath, range: Range<Int>? = nil, limit: Int = 64 << 20, options: ContentOptions = .init()) async throws(ArchiveError) -> [UInt8] {
        var sink = CollectingSink(limit: limit)
        let result = try await read(ContentRequest(.selection(EntrySelection(paths: [path])), range: range), options: options, into: &sink)
        if !result.unmatched.isEmpty { throw .entryNotFound(path.description) }
        if sink.overLimit { throw .invalidRequest("“\(path)” is larger than \(limit) bytes") }
        if case let .failed(error)? = sink.verification { throw error }
        return sink.bytes
    }
}

/// The bytes of the first entry given, up to a limit.
struct CollectingSink: ContentSink {
    let limit: Int
    var bytes: [UInt8] = []
    var overLimit = false
    var verification: Verification?

    mutating func begin(_: ArchiveItem) -> ContentFlow { verification == nil ? .continue : .stop }

    mutating func piece(_ piece: RawSpan) -> ContentFlow {
        guard bytes.count + piece.byteCount <= limit else {
            overLimit = true
            return .stop
        }
        // Unsafe: the piece's bytes, copied for the call. Safe: valid within `withUnsafeBytes`.
        piece.withUnsafeBytes { unsafe bytes.append(contentsOf: $0) }
        return .continue
    }

    mutating func end(_: ArchiveItem, verification: Verification) -> ContentFlow {
        self.verification = verification
        return .stop
    }
}

extension ContentRequest {
    /// The catalog a read uses: the request's own (its items'), or one `make` makes; and whether it was made.
    func catalog(_ make: () async throws(ArchiveError) -> ArchiveCatalog) async throws(ArchiveError) -> (ArchiveCatalog, made: Bool) {
        if case let .items(_, catalog) = entries { return (catalog, false) }
        return try await (make(), true)
    }
}
