public import Bytes
public import BytesAsync
public import Disk
import Foundation
import NativeAEA
import Synchronization

// Reading entries' contents without extracting: a catalog of the entries, a selection of them, and reads into a sink,
// the same for every format (NativeArchives/ARCHITECTURE.md, "Reading contents"). Public: the `unwrap` tool's `cat`
// and `list`, and the app's browsing, are clients.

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

    /// A name of `bytes` as given, already normalized (a selector's forms and unescaped path), stored in `arena`.
    init(normalized bytes: some Collection<UInt8>, in arena: NameArena) {
        unsafe self.init(arena: arena, buffer: arena.store(bytes))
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
        /// An entry's index (ZIP, 7z, RAR, StuffIt, LHA, cabinets, XAR, Mac encodings) or its header's offset in the decoded stream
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
    let arena: NameArena
    /// The archive the catalog describes (``Archive``'s, set when it's made).
    package internal(set) var archiveID: UInt64 = 0
    /// Whether every entry is here: a walk stopped early (every exact selector found, or a sink's stop) records only the
    /// entries before its stop, a prefix of the whole catalog (the same indices).
    public internal(set) var isComplete = true
    private(set) var nameBases: [UnsafeRawPointer?] = unsafe []
    private(set) var nameCounts: [Int32] = []
    /// A link's target as an index into `targets`, or -1.
    private var targetIndices: [Int32] = []
    private var targets: [UnsafeRawBufferPointer] = unsafe []
    package private(set) var kinds: [ArchiveItem.Kind] = []
    /// -1 for unknown.
    private(set) var sizes: [Int] = []
    private(set) var storedSizes: [Int] = []
    private var modificationTimes: [Timestamp?] = []
    /// -1 for unknown.
    private(set) var modes: [Int32] = []
    private var encrypted: [Bool] = []
    package private(set) var locations: [ArchiveItem.Location] = []
    /// Hard-link clusters (Apple Archive's and cpio's), by entry: every name of one file carries its cluster, one of
    /// them its data. Sparse: few entries are in one.
    package private(set) var hardLinkClusters: [Int: UInt64] = [:]
    /// Where entries are published as they're appended (``Archive/catalog(options:)`` with ``ContentOptions/feed``);
    /// `nil` otherwise, and in the catalog returned.
    var feeder: CatalogFeeder?

    public init() {
        arena = NameArena()
    }

    /// An empty catalog whose names are in `arena` (a feed's batch, holding rows of the catalog that owns it).
    init(sharing arena: NameArena) {
        self.arena = arena
    }

    /// Publishes the entries appended from now on to `feed`, as ``Archive/catalog(options:)`` does with
    /// ``ContentOptions/feed`` (benchmarks measure the cost); ``finishFeeding()`` publishes the rest.
    package mutating func startFeeding(_ feed: CatalogFeed) {
        feeder = CatalogFeeder(feed: feed, archiveID: archiveID)
    }

    package mutating func finishFeeding() {
        feeder?.flush()
        feeder = nil
    }

    /// Takes the archive id and the feed (if any) of the read or walk `options` describe.
    mutating func adopt(_ options: ContentOptions) {
        archiveID = options.archiveID
        feeder = options.feeder
    }

    /// A catalog with room for `count` entries.
    package init(reservingCapacity count: Int) {
        arena = NameArena()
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
        // One nil check per entry without a feed.
        if let feeder { feeder.add(self, at: kinds.count - 1) }
        return kinds.count - 1
    }

    /// Appends `source`'s row `index` as it is (its name and target already in `source`'s arena, which this catalog
    /// shares): a feed's batch taking the entry its walk's catalog just appended.
    mutating func appendRow(of source: borrowing ArchiveCatalog, at index: Int) {
        unsafe nameBases.append(source.nameBases[index])
        nameCounts.append(source.nameCounts[index])
        let target = source.targetIndices[index]
        if target >= 0 {
            targetIndices.append(Int32(clamping: unsafe targets.count))
            unsafe targets.append(source.targets[Int(target)])
        } else {
            targetIndices.append(-1)
        }
        kinds.append(source.kinds[index])
        sizes.append(source.sizes[index])
        storedSizes.append(source.storedSizes[index])
        modificationTimes.append(source.modificationTimes[index])
        modes.append(source.modes[index])
        encrypted.append(source.encrypted[index])
        locations.append(source.locations[index])
        if let cluster = source.hardLinkClusters[index] { hardLinkClusters[kinds.count - 1] = cluster }
    }

    /// Changes every item's location, in order (``CompositeReading``'s, which say whose each is).
    mutating func changeLocations(_ body: (inout ArchiveItem.Location) -> Void) {
        for index in locations.indices {
            body(&locations[index])
        }
    }

    /// Room for `count` more entries.
    mutating func reserveCapacity(_ count: Int) {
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
/// either; case isn't folded, since that depends on the volume), unless ``caseInsensitive`` asks.
///
/// "Insensitively to normalization" means a name wholly in one form: a selector's NFC form matches an NFC name and its
/// NFD form an NFD name, but a name mixing them (an NFC folder holding an NFD file, as a tool that normalizes only
/// some components writes) matches neither form of a selector spelling it in one. A glob's wildcard steps over the
/// mixed part (`caf*/*` matches every mixture).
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
    /// Whether selectors match names regardless of case (``CaseFolding``: Unicode's full case folding on top of the
    /// normalization-insensitive match), as `-i` asks.
    ///
    /// Only matching folds case. Claims stay case-exact: `Foo` and `foo` are two paths with an entry each, and a
    /// selector matching both selects both (``Scope/entries`` with ``ContentRequest/Occurrence/first``, `cat`'s way,
    /// gives only an exact selector's first claimant matching). Paths resolve through links case-exactly, as on a
    /// case-sensitive volume. And it isn't a volume's rule: extracting `Foo` and `foo` onto a case-insensitive volume
    /// writes one path twice, which Disk's duplicates policy decides.
    ///
    /// It takes what the case-sensitive match takes, and names differing in case: names fold to the canonical form
    /// (NFD), exact selectors are compared there, and globs are compiled in both normalization forms of their caseless
    /// pattern, a name past ASCII tried in both (`caf?`, `CAF?`, and `caf[É]` match an NFC `café`, as `caf?` does
    /// case-sensitively). Where caseless semantics differ by design, it's not a superset: a negated class excludes
    /// every case (`[^a]` doesn't match `A`), a range whose ends fold out of order matches nothing (`[Z-a]`), and a
    /// letter whose folding has another length is that length (`ß` is `ss`: `stra?e` matches `straße` case-sensitively,
    /// `stra??e` under `-i`).
    public let caseInsensitive: Bool
    /// Whether matching leaves the case-sensitive path (``matchesAll`` or ``caseInsensitive``): one test per name,
    /// as ``matchesAll`` alone was, so the case-sensitive matcher's instructions don't change.
    private let leavesExactPath: Bool
    /// With ``caseInsensitive`` in ``Scope/entries``: each selector that's exact (no glob), which `cat` takes only the
    /// first claimant of; empty otherwise.
    private var exactSelectors: [Bool] = []
    /// The indices of selectors with escapes that name their unescaped path (not compiled `literal`): what resolving
    /// through links takes them as (usually empty). By index, not bytes: `a\*` given as a glob names `a*`, and as a
    /// literal path names `a\*`.
    private(set) var unescapedSelectors: Set<Int> = []
    /// Those selectors' bytes, for ``literalForms(of:)``.
    private(set) var unescapedPaths: Set<ArchivePath> = []
    /// What a folded name is lent as an ``ArchivePath`` from (no bytes of its own).
    private let foldedNames = NameArena(chunkSize: 0)
    /// Where ``selectors`` given as literal paths (`literalPaths`) start.
    private var literalStart = 0
    /// Whether every selector was compiled literal.
    private var isLiteral = false

    /// Every entry.
    public static let all = EntrySelection(matchesAll: true)

    private init(matchesAll: Bool) {
        self.matchesAll = matchesAll
        caseInsensitive = false
        leavesExactPath = matchesAll
        selectors = []
        scope = .subtrees
        exact = SelectorTable([], selectors: [])
    }

    /// Compiles `selectors` (paths and globs, as typed); with `caseInsensitive`, matching folds case
    /// (``caseInsensitive``).
    public init(_ selectors: [String], scope: Scope = .entries, literal: Bool = false, caseInsensitive: Bool = false) {
        let arena = NameArena()
        self.init(paths: selectors.map { ArchivePath(bytes: $0.utf8, in: arena) }, scope: scope, literal: literal, caseInsensitive: caseInsensitive)
    }

    /// Compiles `paths` (names as bytes: `--paths-from`'s `base64:` lines, a catalog's names), and `literalPaths`, which
    /// are names only, never globs (``selectors`` holds both, `paths` first); with `caseInsensitive`, matching folds
    /// case (``caseInsensitive``).
    public init(paths: [ArchivePath], literalPaths: [ArchivePath] = [], scope: Scope = .entries, literal: Bool = false, caseInsensitive: Bool = false) {
        matchesAll = false
        self.caseInsensitive = caseInsensitive
        leavesExactPath = caseInsensitive
        selectors = paths + literalPaths
        literalStart = paths.count
        isLiteral = literal
        self.scope = scope
        if caseInsensitive, scope == .entries { exactSelectors = [Bool](repeating: true, count: selectors.count) }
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
            if !isLiteral, named != path {
                unescapedSelectors.insert(index)
                unescapedPaths.insert(path)
            }
            let start = names.count
            if caseInsensitive {
                // The one caseless form (canonical: every normalization form of every case folds to it), as names are
                // folded before they're looked up.
                names.append(Self.caseFolded(named, in: arena))
            } else {
                Self.appendNormalizationForms(of: named, in: arena, to: &names)
            }
            for _ in start..<names.count {
                owners.append(index)
            }
            if isGlob {
                if caseInsensitive, scope == .entries { exactSelectors[index] = false }
                forms.removeAll(keepingCapacity: true)
                if caseInsensitive {
                    // A pattern's caseless form matches folded names (`[A-Z]` becomes `[a-z]`; a range whose ends fold
                    // out of order, `[Z-a]`, matches nothing), in both normalization forms, as the case-sensitive
                    // pattern's are compiled: names are tried folded (NFD) and, past ASCII, precomposed too, so `?`
                    // and `[é]` match a precomposed `é` (`caf?` and `CAF?` match an NFC `café`).
                    Self.appendNormalizationForms(of: Self.caseFolded(path, in: arena), in: arena, to: &forms)
                } else {
                    Self.appendNormalizationForms(of: path, in: arena, to: &forms)
                }
                for form in forms {
                    // Unsafe: the form's bytes, copied within the call.
                    patterns.append(unsafe Array(form.buffer))
                    globSelectors.append(index)
                }
            }
        }
        exact = SelectorTable(names, selectors: owners)
        // Normalized once already, as the selectors' paths (again would drop a second trailing `/`).
        if !patterns.isEmpty { globs = GlobSet(patterns, areNormalized: true) }
    }

    /// Whether `name` (normalized, as a catalog holds it) is selected.
    public func matches(_ name: ArchivePath) -> Bool {
        matchMatchingSelector(name) != nil
    }

    /// Marks in `matched` (one flag per selector) every selector still unmatched that matches one of `names`: the
    /// names a read or an extraction took, each credited only to the first selector it matched as it went (``match(_:)``),
    /// so a selector whose every match another selector took first (`c*` after `caf*`; `d` after `d/sub` in
    /// ``Scope/subtrees``, `d` having no entry of its own) isn't reported as matching nothing. Any name an unmatched
    /// selector matches was taken (some selector matched it), so the taken names are all there is to check.
    ///
    /// Nothing is done when every selector matched; otherwise the unmatched selectors are compiled alone and `names`
    /// matched against them, again while a pass credits one (each pass credits at least one): work proportional to the
    /// unmatched selectors and the names, only when a selector is unmatched.
    package func creditOverlaps(_ matched: inout [Bool], names: some Collection<ArchivePath>) {
        guard !matchesAll, selectors.count > 1, !names.isEmpty else { return }
        var unmatched = matched.indices.filter { !matched[$0] }
        while !unmatched.isEmpty {
            let split = unmatched.partition { $0 >= literalStart }
            let paths = unmatched[..<split].map { selectors[$0] }, literalPaths = unmatched[split...].map { selectors[$0] }
            let rest = EntrySelection(paths: paths, literalPaths: literalPaths, scope: scope, literal: isLiteral, caseInsensitive: caseInsensitive)
            var credited = false
            for name in names {
                guard let match = rest.matchMatchingSelector(name) else { continue }
                let selector = unmatched[match]
                guard !matched[selector] else { continue }
                matched[selector] = true
                credited = true
            }
            guard credited else { return }
            unmatched.removeAll { matched[$0] }
        }
    }

    /// `path`'s canonical caseless form (``CaseFolding``), stored in `arena`.
    static func caseFolded(_ path: ArchivePath, in arena: NameArena) -> ArchivePath {
        // Unsafe: the name's bytes, read within the call; the folded bytes are stored, already normalized.
        unsafe ArchivePath(arena: arena, buffer: arena.store(CaseFolding.folded(path.buffer)))
    }

    /// The index of a selector `name` matches (the first exact one, else the first glob), or `nil`.
    package func matchMatchingSelector(_ name: ArchivePath) -> Int? {
        // Not a call to ``match(_:)`` (~12 instructions more per name), and the subtree walk's copy that carries no match
        // kind (~4 fewer per name).
        if leavesExactPath { return matchesAll ? 0 : caseInsensitiveMatch(name)?.selector }
        // Unsafe: the name's bytes, read within the call (`name` keeps them alive).
        let buffer = unsafe name.buffer
        guard scope == .subtrees else { return unsafe matchingSelectorInEntries(name, buffer)?.selector }
        return unsafe selectorInSubtrees(name, buffer)
    }

    /// Which selector matched a name, and how.
    package struct SelectorMatch: Sendable, Hashable {
        /// The selector's index in ``EntrySelection/selectors``.
        package let selector: Int
        /// Whether it matched the whole name (exactly, or as a glob fitting all of it), rather than one of the name's
        /// ancestors (``Scope/subtrees``: `Foo` matching `Foo/bar`). Always true in ``Scope/entries`` and for
        /// ``EntrySelection/all``.
        package let isWholeName: Bool

        package init(selector: Int, isWholeName: Bool) {
            self.selector = selector
            self.isWholeName = isWholeName
        }
    }

    /// The selector `name` matches and how (the whole name before its ancestors, deepest first; at each, the first
    /// exact selector, else the first glob), or `nil`.
    package func match(_ name: ArchivePath) -> SelectorMatch? {
        if leavesExactPath { return matchesAll ? SelectorMatch(selector: 0, isWholeName: true) : caseInsensitiveMatch(name) }
        // Unsafe: the name's bytes, read within the call (`name` keeps them alive).
        let buffer = unsafe name.buffer
        guard scope == .subtrees else { return unsafe matchingSelectorInEntries(name, buffer) }
        return unsafe matchInSubtrees(name, buffer)
    }

    /// ``match(_:)`` with ``caseInsensitive``: the name folded (an ASCII name on the stack, sixteen bytes at a time),
    /// then matched as any name against the folded tables. Out of line: the case-sensitive path never reaches it.
    /// Folding keeps every `/` where its component ends, so the folded name's ancestors are its ancestors' folded forms.
    @inline(never)
    private func caseInsensitiveMatch(_ name: ArchivePath) -> SelectorMatch? {
        // Unsafe: the name's bytes, read within the call (`name` keeps them alive); the folded bytes live for the
        // closure, lent as a name of no arena's bytes (`foldedNames` holds none).
        unsafe CaseFolding.withFolded(name.buffer) { folded, isASCII in
            if let match = unsafe caseInsensitiveMatch(folded: folded) { return match }
            // The folded name's precomposed form, for the globs' precomposed forms (``CaseFolding/precomposed(_:)``):
            // only a name past ASCII has one, and only globs need it (exact names are compared in the canonical form).
            guard !isASCII, globs != nil, let precomposed = unsafe CaseFolding.precomposed(folded) else { return nil }
            // Unsafe: the precomposed bytes, valid within the closure.
            return precomposed.withUnsafeBytes { unsafe caseInsensitiveMatch(folded: $0) }
        }
    }

    /// ``caseInsensitiveMatch(_:)`` for one form of the folded name, lent as a name of no arena's bytes.
    @inline(__always)
    private func caseInsensitiveMatch(folded: UnsafeRawBufferPointer) -> SelectorMatch? {
        let foldedName = unsafe ArchivePath(arena: foldedNames, buffer: folded)
        return unsafe scope == .subtrees ? matchingSelectorInSubtrees(foldedName, folded) : matchingSelectorInEntries(foldedName, folded)
    }

    /// Whether `cat` (``Scope/entries``, ``ContentRequest/Occurrence/first``) gives only the first claimant matching
    /// `selector`: an exact selector with ``caseInsensitive`` (two names differing in case are two claimants).
    package func takesFirstMatchOnly(_ selector: Int) -> Bool {
        !exactSelectors.isEmpty && exactSelectors[selector]
    }

    /// ``match(_:)`` for ``Scope/entries``: the whole name, exact then glob.
    @inline(__always)
    private func matchingSelectorInEntries(_ name: ArchivePath, _ buffer: UnsafeRawBufferPointer) -> SelectorMatch? {
        if exact.mayHold(count: buffer.count), let index = unsafe exact.find(buffer, hash: SelectorTable.hash(buffer)) {
            return SelectorMatch(selector: index, isWholeName: true)
        }
        if let globs, let glob = globs.firstMatch(name.bytes) { return SelectorMatch(selector: globSelectors[glob], isWholeName: true) }
        return nil
    }

    /// The subtree walk for ``matchMatchingSelector(_:)``: its own copy, out of line (inlined, its frame costs every
    /// ``Scope/entries`` name), with the match kind dropped.
    @inline(never)
    private func selectorInSubtrees(_ name: ArchivePath, _ buffer: UnsafeRawBufferPointer) -> Int? {
        unsafe matchingSelectorInSubtrees(name, buffer)?.selector
    }

    /// The subtree walk for ``match(_:)``, out of line.
    @inline(never)
    private func matchInSubtrees(_ name: ArchivePath, _ buffer: UnsafeRawBufferPointer) -> SelectorMatch? {
        unsafe matchingSelectorInSubtrees(name, buffer)
    }

    /// The most ancestors (slashes) whose hashes one pass over a name keeps; a deeper name's further ancestors are
    /// hashed on their own.
    private static let keptAncestorHashes = 32

    /// ``match(_:)`` for ``Scope/subtrees``: the name, then its ancestors deepest first (each prefix before a `/` past
    /// the first byte), each exact then glob. One pass over the name, sixteen bytes at a time, gives every `/` (a nibble
    /// mask per load); the CRC-32 is continued, inline, only up to each prefix as long as some exact name, and only
    /// those prefixes are looked up; no `ArchivePath` is made per ancestor. Without globs the deepest exact ancestor
    /// found is the answer (looked up as the pass meets it: nothing is kept per ancestor); with globs, ancestors are
    /// kept for the deepest-first walk. Inlined into both of its out-of-line copies.
    @inline(__always)
    private func matchingSelectorInSubtrees(_ name: ArchivePath, _ buffer: UnsafeRawBufferPointer) -> SelectorMatch? {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return unsafe matchingSelectorInEntries(name, buffer) }
        return unsafe globs == nil ? exactMatchInSubtrees(base, buffer.count) : globMatchInSubtrees(name, base, buffer.count)
    }

    /// The slashes among the sixteen bytes at `start` (`count - 16` at most) of a name `count` bytes long, as bit `4i +
    /// 3` for the byte at `start + i`; bytes before `seen` left out. A name shorter than sixteen bytes is read byte by
    /// byte (a load past it could cross into an unmapped page).
    @inline(__always)
    private static func slashes(_ base: UnsafeRawPointer, count: Int, at start: Int, seen: Int) -> UInt64 {
        var mask: UInt64 = 0
        if count >= 16 {
            // Unsafe: sixteen bytes at `start` ≤ count - 16.
            let lanes = unsafe base.loadUnaligned(fromByteOffset: start, as: SIMD16<UInt8>.self)
            mask = ByteLanes(lanes).matching(0x2F).nibbleMask & 0x8888_8888_8888_8888
        } else {
            for offset in 0..<count {
                // Unsafe: a byte within the name.
                if unsafe base.load(fromByteOffset: offset, as: UInt8.self) == 0x2F { mask |= 8 &<< UInt64(offset &<< 2) }
            }
        }
        return mask & ~0 &<< UInt64(truncatingIfNeeded: (seen &- start) &<< 2)
    }

    /// The subtree walk without globs: the whole name, else its deepest exact ancestor. Each prefix as long as an exact
    /// name is looked up as the pass meets it (its CRC continued from the last one's), the deepest found kept.
    @inline(__always)
    private func exactMatchInSubtrees(_ base: UnsafeRawPointer, _ count: Int) -> SelectorMatch? {
        // The CRC register (a hash's complement) over the name's first `hashed` bytes.
        var state: UInt32 = ~0
        var hashed = 0
        var deepest = -1
        var start = 0
        // Slashes before this offset were seen (`start` steps back only for the last, overlapping load); none at 0.
        var seen = 1
        while true {
            var mask = unsafe Self.slashes(base, count: count, at: start, seen: seen)
            while mask != 0 {
                let slash = start &+ mask.trailingZeroBitCount &>> 2
                mask &= mask &- 1
                guard exact.mayHold(count: slash) else { continue }
                // Unsafe: bytes `hashed..<slash` of the name.
                state = unsafe SelectorTable.register(state, base, from: hashed, to: slash)
                hashed = slash
                // Unsafe: the name's first `slash` bytes.
                if let index = unsafe exact.find(UnsafeRawBufferPointer(start: base, count: slash), hash: ~state) { deepest = index }
            }
            seen = start &+ 16
            if seen >= count { break }
            start = Swift.min(seen, count &- 16)
        }
        if exact.mayHold(count: count) {
            // Unsafe: the name's bytes from the last hashed prefix.
            state = unsafe SelectorTable.register(state, base, from: hashed, to: count)
            if let index = unsafe exact.find(UnsafeRawBufferPointer(start: base, count: count), hash: ~state) {
                return SelectorMatch(selector: index, isWholeName: true)
            }
        }
        return deepest >= 0 ? SelectorMatch(selector: deepest, isWholeName: false) : nil
    }

    /// The subtree walk with globs: every ancestor's end kept (the first ``keptAncestorHashes``, with the hash of those
    /// as long as an exact name), then the whole name and the ancestors deepest first, each exact then glob.
    @inline(never)
    private func globMatchInSubtrees(_ name: ArchivePath, _ base: UnsafeRawPointer, _ count: Int) -> SelectorMatch? {
        // Unsafe: the name's bytes, which `name` keeps alive for the call.
        let buffer = unsafe UnsafeRawBufferPointer(start: base, count: count)
        // Each kept ancestor's end (high 32 bits) and, where its length is an exact name's, its hash (low 32).
        var ancestors = InlineArray<32, UInt64>(repeating: 0)
        var slashes = 0
        var state: UInt32 = ~0
        var hashed = 0
        var start = 0
        var seen = 1
        while true {
            var mask = unsafe Self.slashes(base, count: count, at: start, seen: seen)
            while mask != 0 {
                let slash = start &+ mask.trailingZeroBitCount &>> 2
                mask &= mask &- 1
                if exact.mayHold(count: slash) {
                    // Unsafe: bytes `hashed..<slash` of the name.
                    state = unsafe SelectorTable.register(state, base, from: hashed, to: slash)
                    hashed = slash
                }
                if slashes < Self.keptAncestorHashes { ancestors[slashes] = UInt64(slash) << 32 | UInt64(~state) }
                slashes &+= 1
            }
            seen = start &+ 16
            if seen >= count { break }
            start = Swift.min(seen, count &- 16)
        }
        if exact.mayHold(count: count) {
            // Unsafe: the name's bytes from the last hashed prefix.
            state = unsafe SelectorTable.register(state, base, from: hashed, to: count)
            if let index = unsafe exact.find(buffer, hash: ~state) { return SelectorMatch(selector: index, isWholeName: true) }
        }
        let bytes = name.bytes
        if let globs, let glob = globs.firstMatch(bytes) { return SelectorMatch(selector: globSelectors[glob], isWholeName: true) }
        var end = count
        while slashes > 0 {
            slashes &-= 1
            let kept = slashes < Self.keptAncestorHashes
            if kept {
                end = Int(truncatingIfNeeded: ancestors[slashes] >> 32)
            } else if end > 1, let slash = bytes.lastByteOffset(of: 0x2F, in: 1..<end) {
                end = slash
            } else {
                break
            }
            if exact.mayHold(count: end) {
                // Unsafe: the name's first `end` bytes.
                let prefix = unsafe UnsafeRawBufferPointer(rebasing: buffer[..<end])
                let prefixHash = unsafe kept ? UInt32(truncatingIfNeeded: ancestors[slashes]) : SelectorTable.hash(prefix)
                if let index = unsafe exact.find(prefix, hash: prefixHash) { return SelectorMatch(selector: index, isWholeName: false) }
            }
            if let globs, let glob = globs.firstMatch(bytes.extracting(0..<end)) {
                return SelectorMatch(selector: globSelectors[glob], isWholeName: false)
            }
        }
        return nil
    }

    /// Whether a walk can stop once every selector has matched: exact paths only, each naming one entry (never
    /// ``caseInsensitive``: a later name differing in case matches too).
    package var canStopWhenFound: Bool {
        !matchesAll && globs == nil && scope == .entries && !caseInsensitive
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
        // Not normalized again: the selector was, on its bytes before escapes are read (as globs are), so `\./a` names
        // `./a` (no entry) and `a\*//` names `a*/` (an entry stored `a*//`), as their globs would.
        return ArchivePath(normalized: bytes, in: NameArena(chunkSize: 0))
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
            // Normalized already (normalization leaves the ASCII `/` and `.` as they are); again would drop a second
            // trailing `/`.
            let other = ArchivePath(normalized: form.utf8, in: arena)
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
    /// The machine each format chooses its decoders and memory for.
    public var resources: SystemResources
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
    /// Where ``Archive/catalog(options:)`` publishes the entries as its walk records them, for another thread to take
    /// in batches (``CatalogFeed``); ignored by reads.
    public var feed: CatalogFeed?
    /// The archive read: the id catalogs made during the read carry, so items given are equal to the catalog's.
    var archiveID: UInt64 = 0
    /// Where a catalog walk that fails leaves what it recorded, for ``CompositeReading``, whose other parts go on.
    var interrupted: InterruptedCatalog?
    /// What the catalog a walk builds publishes to (set by ``Archive/catalog(options:)`` from ``feed``, only there).
    var feeder: CatalogFeeder?

    /// Options for a machine with `resources`, by default this one.
    public init(resources: SystemResources = .current) {
        self.resources = resources
    }
}

/// The entries a catalog walk recorded before it failed. `@unchecked Sendable`: written by the walk, read once it has thrown.
final class InterruptedCatalog: @unchecked Sendable {
    var catalog = ArchiveCatalog()
}

/// What a read found.
public struct ContentReadResult: Sendable {
    /// The selectors that matched no entry, in the order given; empty when a sink stopped the read
    /// (``stoppedEarly``): what the read didn't reach is unknown, not missing. Following links, a selector that passes
    /// a link and still names nothing says where the path led (``UnmatchedSelector/missingPath``).
    public var unmatched: [UnmatchedSelector] = []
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
                // `cat -i`: an exact selector's first claimant matching, not every name differing in case.
                if request.occurrence == .first, selection.takesFirstMatchOnly(selector), matched[selector] { continue }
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
            // A selector whose matches another selector took first matched all the same.
            selection.creditOverlaps(&matched, names: indices.lazy.map { catalog.path(at: $0) })
            let unmatched = zip(selection.selectors, matched).compactMap { $1 ? nil : $0 }
            return (indices, unmatched)
        }
    }
}

/// The read every format with an index takes (7z, RAR, StuffIt, LHA, cabinets, XAR, the Mac encodings): the request's items found in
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
        result.unmatched = selected.unmatched.map { UnmatchedSelector(selector: $0) }
        if madeCatalog { result.catalog = catalog }
        var byLocation: [ArchiveItem.Location: Int] = [:]
        byLocation.reserveCapacity(selected.indices.count)
        var expectedBytes = 0
        for index in selected.indices {
            byLocation[catalog.locations[index]] = index
            expectedBytes = expectedBytes.addingSaturating(catalog[index].size ?? 0)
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
    /// RAR, StuffIt, LHA, cabinets, XAR, the Mac encodings); a walk of the headers for the stream formats (`.aea`, `.aar`, `.xip`, tar,
    /// cpio).
    ///
    /// With ``ContentOptions/feed``, the entries are published to the feed as they're recorded (every 1,024, and the
    /// rest when the walk ends, however it ends), and the feed says how it ended.
    ///
    /// - Throws: The format's error for a damaged directory or stream; a cancellation.
    @concurrent
    func catalog(options: ContentOptions = .init()) async throws(ArchiveError) -> ArchiveCatalog {
        var options = options
        // Before the walk: fed items carry it, and equal the finished catalog's.
        options.archiveID = id
        guard let feed = options.feed else {
            var catalog = try await reading.catalog(options: options)
            catalog.archiveID = id
            return catalog
        }
        let feeder = CatalogFeeder(feed: feed, archiveID: id)
        options.feeder = feeder
        feed.setExpectedSize(expectedCatalogSize)
        var end = CatalogFeed.End.cancelled
        // Whatever ends the walk (a return, a throw, a cancellation), the entries recorded so far are published first.
        defer {
            feeder.flush()
            feed.finish(end)
        }
        do throws(ArchiveError) {
            var catalog = try await reading.catalog(options: options)
            catalog.archiveID = id
            catalog.feeder = nil
            end = .completed
            return catalog
        } catch {
            if case .cancelled = error {} else { end = .failed(error) }
            throw error
        }
    }

    /// The decoded total a catalog walk reads, where the format states it without decoding: an `.aea`'s (its root
    /// header's raw size), a plain `.aar`'s (the file's size); else `nil`.
    private var expectedCatalogSize: Int? {
        switch reader {
        case let .appleEncryptedArchive(archive): archive.rootHeader.rawSize
        case let .appleArchive(file):
            file.compression == nil ? file.size : nil
        default: nil
        }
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
