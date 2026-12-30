import Disk

// The inspector's tree of an archive's entries, as expanding would write them (Unwrap/DESIGN.md, "The inspector: data,
// extraction, outline, search"), built incrementally from a catalog's rows or a feed's batches.

/// An archive's entries as a tree of what expanding would write: one node per path, as ``PathClaims`` decides claims
/// (the first entry of a path claims it; a path's NFC and NFD forms are one), with totals per subtree.
///
/// What extraction does, the tree shows (``ArchiveCatalog/extractionChoice(_:)``):
/// - An entry beneath an earlier symbolic link or non-folder is shadowed: not written, not a node, counted in
///   ``shadowedCount``.
/// - A later entry at a claimed path is a duplicate: counted in ``duplicateCount``, never in totals.
/// - A named fork (`…/..namedfork/rsrc`) adds its bytes to its file. An AppleDouble file (`._NAME`,
///   `__MACOSX/…/._NAME`, Disk's `AppleDouble.target`) describing an entry merges into it and has no node, whichever
///   comes first in the archive (one that came first is a node until its entry arrives). Both are counted in
///   ``attachmentCount``; an AppleDouble file's bytes aren't counted (they become attributes). A fork whose file is
///   missing is counted there too, its bytes nowhere.
/// - Folders only implied by names have nodes without an entry; a `__MACOSX` folder's entry gets a node only once
///   something is written into it (as ZIP extraction makes it).
/// - Sizes are files' (and their forks'): a hard link's bytes are counted once, at its data entry (the link's node
///   has size 0), and symbolic links, folders, and special files have none.
/// - Case-insensitive volumes may merge `Foo` and `foo` on extraction; the tree keeps them apart, as claims do.
///
/// A path whose folders lie past ``LinkResolver/maximumPathLength`` bytes (claims stop implying folders there) hangs
/// from its deepest folder within the limit: its ``name(of:)`` is the rest of its path.
///
/// Appending in batches equals building from the whole catalog: each entry is decided from those before it. The tree
/// holds the catalog's name arena (and the arena of names folded to NFD), not its items: per node, its claim record
/// (16 bytes, and 16–32 of hash table), its links and child count (20 bytes), its kind and mode (5), and its totals (28).
@safe
public struct ArchiveTree: @unchecked Sendable {
    // Unchecked `Sendable`: every pointer points into the immutable bytes of arenas `claims` and `arena` keep alive.

    /// A node: ``root``, or a path's (a claim record's index plus one).
    public typealias Node = Int32
    /// The archive's top level.
    public static let root: Node = 0

    private var claims = PathClaims()
    /// The catalog's names' arena (every batch's).
    private var arena: NameArena?
    /// Each node's parent by its claim (set when its record is made; -1 for the root), and whether it's linked into
    /// its parent's children (shown).
    private var parents: [Int32] = [-1]
    private var linked: [Bool] = [true]
    private var firstChildren: [Int32] = [-1]
    private var lastChildren: [Int32] = [-1]
    private var nextSiblings: [Int32] = [-1]
    private var childCounts: [Int32] = [0]
    private var kinds: [ArchiveItem.Kind?] = [nil]
    /// -1 for unknown.
    private var modes: [Int32] = [-1]
    /// Totals at or under each node: an unlinked node's are its own, added to its ancestors when it's linked.
    private var totalSizes: [Int] = [0]
    private var totalStoredSizes: [Int] = [0]
    private var totalCounts: [Int32] = [0]
    private var unknownSizeCounts: [Int32] = [0]
    private var unknownStoredCounts: [Int32] = [0]
    /// Nodes whose record's bytes are in the folded names' arena (sparse: non-ASCII names not in NFD).
    private var foldedNodes: Set<Int32> = []
    /// Entries' names as stored where the record's bytes aren't them (folded, or a folder's entry claiming a folder
    /// an earlier name implied).
    private var storedNames: [Int32: UnsafeRawBufferPointer] = unsafe [:]
    /// AppleDouble files whose entry hasn't come (yet), by their target's folded bytes' hash: shown until it does.
    private var pendingAttachments: [Int: [(target: [UInt8], node: Int32)]] = [:]
    /// Reused for AppleDouble targets, and for the folders ``link(_:)`` links.
    private var targetScratch: [UInt8] = []
    private var linkScratch: [Int32] = []
    /// Entries appended.
    public private(set) var entryCount = 0
    /// Later entries at a claimed path (never in totals).
    public private(set) var duplicateCount = 0
    /// Entries beneath an earlier symbolic link or non-folder (not written).
    public private(set) var shadowedCount = 0
    /// Named forks and AppleDouble files merged into another node.
    public private(set) var attachmentCount = 0

    public init() {}

    /// The tree of every entry of `catalog`.
    public init(_ catalog: ArchiveCatalog) {
        reserve(catalog.count)
        append(rows: catalog, startIndex: 0)
    }

    /// Adds a feed's batch: the next entries in archive order (its ``CatalogBatch/startIndex`` is ``entryCount``).
    public mutating func append(_ batch: CatalogBatch) {
        precondition(batch.startIndex == entryCount, "batches out of order")
        append(rows: batch.rows, startIndex: batch.startIndex)
    }

    private mutating func reserve(_ count: Int) {
        // About one folder per four entries in real trees; arrays grow ×2 past that.
        let nodes = count + count / 4 + 1
        parents.reserveCapacity(nodes)
        linked.reserveCapacity(nodes)
        firstChildren.reserveCapacity(nodes)
        lastChildren.reserveCapacity(nodes)
        nextSiblings.reserveCapacity(nodes)
        childCounts.reserveCapacity(nodes)
        kinds.reserveCapacity(nodes)
        modes.reserveCapacity(nodes)
        totalSizes.reserveCapacity(nodes)
        totalStoredSizes.reserveCapacity(nodes)
        totalCounts.reserveCapacity(nodes)
        unknownSizeCounts.reserveCapacity(nodes)
        unknownStoredCounts.reserveCapacity(nodes)
    }

    private mutating func append(rows: ArchiveCatalog, startIndex: Int) {
        if let arena {
            precondition(arena === rows.arena, "every batch of one tree comes from one catalog")
        } else {
            arena = rows.arena
        }
        for row in rows.indices {
            let size = rows.sizes[row], stored = rows.storedSizes[row], mode = rows.modes[row]
            add(rows.path(at: row), kind: rows.kinds[row], size: size, storedSize: stored, mode: mode)
        }
        entryCount = startIndex + rows.count
    }

    /// Adds the next entry (`size` and `storedSize` -1 when unknown).
    private mutating func add(_ path: ArchivePath, kind: ArchiveItem.Kind, size: Int, storedSize: Int, mode: Int32) {
        let before = claims.recordCount
        let status = claims.record(path, kind: kind)
        let after = claims.recordCount
        if after > before {
            // Unsafe: the name's start, compared only (records made for it start there unless folded).
            let base = unsafe path.buffer.baseAddress
            for record in before..<after {
                let parent = record == before ? claims.lastParent + 1 : Int32(truncatingIfNeeded: record)
                appendNode(parent: parent)
                // Unsafe: the record's start, compared only.
                if unsafe claims.recordBytes(at: record).baseAddress != base { foldedNodes.insert(Int32(truncatingIfNeeded: record + 1)) }
            }
        }
        switch status {
        case .shadowed:
            shadowedCount += 1
        case .duplicate:
            if path.count > 0 { duplicateCount += 1 }
        case .claimant:
            let node = claims.lastRecord + 1
            if claims.lastIsFork {
                addFork(node, size: size, storedSize: storedSize)
            } else {
                claim(node, path: path, kind: kind, size: size, storedSize: storedSize, mode: mode)
            }
        }
    }

    private mutating func appendNode(parent: Int32) {
        parents.append(parent)
        linked.append(false)
        firstChildren.append(-1)
        lastChildren.append(-1)
        nextSiblings.append(-1)
        childCounts.append(0)
        kinds.append(nil)
        modes.append(-1)
        totalSizes.append(0)
        totalStoredSizes.append(0)
        totalCounts.append(0)
        unknownSizeCounts.append(0)
        unknownStoredCounts.append(0)
    }

    /// An entry claiming `node`'s path (new, or a folder's entry over a folder only implied).
    private mutating func claim(_ node: Int32, path: ArchivePath, kind: ArchiveItem.Kind, size: Int, storedSize: Int, mode: Int32) {
        let index = Int(node)
        kinds[index] = kind
        modes[index] = mode
        // Unsafe: the record's bytes, in an arena the claims keep alive; read below within this call.
        let bytes = unsafe claims.recordBytes(at: index - 1)
        // Unsafe: compared only.
        if unsafe bytes.baseAddress != path.buffer.baseAddress {
            // Unsafe: the name's bytes, in the catalog's arena, which `arena` keeps.
            unsafe storedNames[node] = path.buffer
        }
        if kind != .directory, let target = appleDoubleTarget(path) {
            if let described = target.record, claims.record(at: described).entry >= 0 {
                attachmentCount += 1
                return
            }
            pendingAttachments[target.key, default: []].append((target.bytes, node))
        }
        var sizeDelta = 0, storedDelta = 0, unknownSize: Int32 = 0, unknownStored: Int32 = 0
        if kind == .file {
            if size >= 0 { sizeDelta = size } else { unknownSize = 1 }
            if storedSize >= 0 { storedDelta = storedSize } else { unknownStored = 1 }
        }
        add(node, size: sizeDelta, storedSize: storedDelta, count: 1, unknownSize: unknownSize, unknownStored: unknownStored)
        // Unsafe: the record's bytes, read within the calls.
        if !linked[index], unsafe !(kind == .directory && Self.isSequestered(bytes)) { link(node) }
        if !pendingAttachments.isEmpty { unsafe mergeAttachments(describing: bytes) }
    }

    /// A named fork: its bytes added to its file's.
    private mutating func addFork(_ node: Int32, size: Int, storedSize: Int) {
        attachmentCount += 1
        // Unsafe: the fork record's bytes, in an arena the claims keep alive.
        let bytes = unsafe claims.recordBytes(at: Int(node) - 1)
        let suffix = resourceForkSuffix.count
        // Unsafe: the record's bytes less the fork's suffix (a fork's name is longer than it), in a kept arena.
        guard let file = unsafe claims.recordIndex(ofFolded: UnsafeRawBufferPointer(rebasing: bytes[..<(bytes.count - suffix)])) else { return }
        let fileNode = Int32(truncatingIfNeeded: file + 1)
        guard linked[Int(fileNode)], kinds[Int(fileNode)] == .file else { return }
        add(fileNode, size: Swift.max(size, 0), storedSize: Swift.max(storedSize, 0), count: 0, unknownSize: size < 0 ? 1 : 0, unknownStored: storedSize < 0 ? 1 : 0)
    }

    /// The path an AppleDouble file named `path` describes, folded: its bytes, their hash, and its record if claimed.
    private mutating func appleDoubleTarget(_ path: ArchivePath) -> (bytes: [UInt8], key: Int, record: Int?)? {
        guard let (parent, name) = AppleDouble.target(ofBytes: path.bytes) else { return nil }
        // Unsafe: the name's bytes, read within the call.
        let bytes = unsafe path.buffer
        targetScratch.removeAll(keepingCapacity: true)
        unsafe targetScratch.append(contentsOf: bytes[parent])
        if !parent.isEmpty { targetScratch.append(0x2F) }
        unsafe targetScratch.append(contentsOf: bytes[name])
        let folded = PathClaims.folded(targetScratch)
        // Unsafe: the folded bytes, valid within the call.
        let record = folded.withUnsafeBytes { unsafe claims.recordIndex(ofFolded: $0) }
        return (folded, Self.key(folded), record)
    }

    private static func key(_ bytes: some Sequence<UInt8>) -> Int {
        var hasher = Hasher()
        for byte in bytes {
            hasher.combine(byte)
        }
        return hasher.finalize()
    }

    /// AppleDouble files shown while waiting for the entry at `bytes` (a record's, folded), merged now that it came.
    private mutating func mergeAttachments(describing bytes: UnsafeRawBufferPointer) {
        // Unsafe: the record's bytes, read within the call.
        let key = unsafe Self.key(bytes)
        guard var waiting = pendingAttachments[key] else { return }
        var merged: [Int32] = []
        // Unsafe: as above.
        waiting.removeAll { pending in
            guard unsafe pending.target.elementsEqual(bytes) else { return false }
            merged.append(pending.node)
            return true
        }
        pendingAttachments[key] = waiting.isEmpty ? nil : waiting
        for node in merged {
            attachmentCount += 1
            if linked[Int(node)] { unlink(node) }
        }
    }

    /// Whether a folder's bytes are `__MACOSX` or beneath it (its entry is made only if something is written into it).
    private static func isSequestered(_ bytes: UnsafeRawBufferPointer) -> Bool {
        // Unsafe: bytes within the buffer (lengths checked first).
        guard bytes.count >= 8, unsafe UInt64(littleEndian: bytes.loadUnaligned(as: UInt64.self)) == 0x5853_4F43_414D_5F5F else { return false }
        return unsafe bytes.count == 8 || bytes[8] == 0x2F
    }

    /// Adds to the totals of `node` and, if it's linked, of every ancestor.
    private mutating func add(_ node: Int32, size: Int, storedSize: Int, count: Int32, unknownSize: Int32, unknownStored: Int32) {
        var current = Int(node)
        while current >= 0 {
            totalSizes[current] &+= size
            totalStoredSizes[current] &+= storedSize
            totalCounts[current] &+= count
            unknownSizeCounts[current] &+= unknownSize
            unknownStoredCounts[current] &+= unknownStored
            guard linked[current] else { return }
            current = Int(parents[current])
        }
    }

    /// Links `node` (and its unlinked ancestors, top first) as its parent's last child, its totals added above it.
    private mutating func link(_ node: Int32) {
        // The unlinked chain, bottom first, in a buffer kept between calls (no allocation per node).
        var chain: [Int32] = []
        swap(&chain, &linkScratch)
        chain.removeAll(keepingCapacity: true)
        var current = node
        while !linked[Int(current)] {
            chain.append(current)
            current = parents[Int(current)]
        }
        defer { linkScratch = chain }
        for node in chain.reversed() {
            let index = Int(node), parent = Int(parents[index])
            if lastChildren[parent] >= 0 {
                nextSiblings[Int(lastChildren[parent])] = node
            } else {
                firstChildren[parent] = node
            }
            lastChildren[parent] = node
            childCounts[parent] += 1
            linked[index] = true
            add(
                Int32(truncatingIfNeeded: parent), size: totalSizes[index], storedSize: totalStoredSizes[index], count: totalCounts[index],
                unknownSize: unknownSizeCounts[index], unknownStored: unknownStoredCounts[index]
            )
        }
    }

    /// Takes `node` out of its parent's children, its totals with it, then its parent too while that's left empty and
    /// isn't written by itself (a folder only implied, or a `__MACOSX` folder's entry).
    private mutating func unlink(_ node: Int32) {
        var node = node
        while true {
            let index = Int(node), parent = Int(parents[index])
            var previous: Int32 = -1
            var child = firstChildren[parent]
            while child != node {
                previous = child
                child = nextSiblings[Int(child)]
            }
            if previous >= 0 {
                nextSiblings[Int(previous)] = nextSiblings[index]
            } else {
                firstChildren[parent] = nextSiblings[index]
            }
            if lastChildren[parent] == node { lastChildren[parent] = previous }
            nextSiblings[index] = -1
            childCounts[parent] -= 1
            add(
                Int32(truncatingIfNeeded: parent), size: -totalSizes[index], storedSize: -totalStoredSizes[index], count: -totalCounts[index],
                unknownSize: -unknownSizeCounts[index], unknownStored: -unknownStoredCounts[index]
            )
            linked[index] = false
            guard parent != 0, childCounts[parent] == 0 else { return }
            // Unsafe: the parent record's bytes, read within the call.
            let sequestered = unsafe kinds[parent] == .directory && Self.isSequestered(claims.recordBytes(at: parent - 1))
            guard claims.record(at: parent - 1).entry < 0 || sequestered else { return }
            node = Int32(truncatingIfNeeded: parent)
        }
    }

    // MARK: Reading

    /// Nodes made so far, the root included (some aren't shown: ``children(of:)`` gives those that are).
    public var nodeCount: Int { parents.count }

    /// Whether `node` is shown (or is the root). One merged into another isn't, nor a fork's; that may change as entries come: an AppleDouble file is
    /// shown until the entry it describes is there.
    public func isShown(_ node: Node) -> Bool { linked[Int(node)] }

    /// `node`'s parent; `nil` for the root.
    public func parent(of node: Node) -> Node? {
        node == Self.root ? nil : parents[Int(node)]
    }

    /// `node`'s children, in the order they first appeared in the archive.
    public func children(of node: Node) -> Children {
        Children(nextSiblings: nextSiblings, first: firstChildren[Int(node)])
    }

    /// `node` and the siblings after it, in archive order: a run of children without walking from the first. (A node
    /// since taken out of its parent's children is a run of itself.)
    public func siblings(from node: Node) -> Children {
        Children(nextSiblings: nextSiblings, first: node)
    }

    /// The children of a node, following the sibling links.
    public struct Children: Sequence, IteratorProtocol, Sendable {
        let nextSiblings: [Int32]
        var current: Int32

        init(nextSiblings: [Int32], first: Int32) {
            self.nextSiblings = nextSiblings
            current = first
        }

        public mutating func next() -> Node? {
            guard current >= 0 else { return nil }
            defer { current = nextSiblings[Int(current)] }
            return current
        }
    }

    public func childCount(of node: Node) -> Int { Int(childCounts[Int(node)]) }

    /// The entry claiming `node`'s path (a catalog index); `nil` for the root and folders only implied.
    public func entry(of node: Node) -> Int? {
        guard node != Self.root else { return nil }
        let entry = claims.record(at: Int(node) - 1).entry
        return entry >= 0 ? entry : nil
    }

    /// The claiming entry's kind; `nil` for the root and folders only implied.
    public func kind(of node: Node) -> ArchiveItem.Kind? {
        entry(of: node) == nil ? nil : kinds[Int(node)]
    }

    /// Whether `node` is a folder (the root, a folder's entry, or one only implied).
    public func isFolder(_ node: Node) -> Bool {
        node == Self.root || claims.record(at: Int(node) - 1).isFolder
    }

    public func mode(of node: Node) -> UInt16? {
        entry(of: node) == nil || modes[Int(node)] < 0 ? nil : UInt16(truncatingIfNeeded: modes[Int(node)])
    }

    /// `node`'s path: its entry's name as stored, or a folder's as the names under it spell it (empty for the root).
    public func path(of node: Node) -> ArchivePath {
        guard node != Self.root, let arena else { return ArchivePath(bytes: [UInt8]()) }
        if let stored = unsafe storedNames[node] { return unsafe ArchivePath(arena: arena, buffer: stored) }
        // Unsafe: the record's bytes, kept alive by the arena the path holds (the fold arena for folded bytes).
        let bytes = unsafe claims.recordBytes(at: Int(node) - 1)
        return unsafe ArchivePath(arena: foldedNodes.contains(node) ? claims.foldedNames ?? arena : arena, buffer: bytes)
    }

    /// `node`'s name in its parent: its last component (the rest of its path past its parent's, for a path deeper than
    /// claims imply folders).
    public func name(of node: Node) -> ArchivePath {
        let path = path(of: node)
        guard let parent = parent(of: node), parent != Self.root else { return path }
        // Components above: one more than the parent's slashes. Normalization doesn't move slashes.
        var skip = 1
        // Unsafe: the parent record's bytes, read within the loop.
        for unsafe byte in unsafe claims.recordBytes(at: Int(parent) - 1) where byte == 0x2F {
            skip += 1
        }
        // Unsafe: the path's bytes, kept alive by `path`.
        let bytes = unsafe path.buffer
        var start = 0
        while skip > 0, start < bytes.count {
            if unsafe bytes[start] == 0x2F { skip -= 1 }
            start += 1
        }
        return unsafe ArchivePath(arena: path.arena, buffer: UnsafeRawBufferPointer(rebasing: bytes[start...]))
    }

    /// `node`'s own bytes: a file's (with its forks'); 0 for folders, links, and special files.
    public func size(of node: Node) -> Int {
        kind(of: node) == .file ? totalSizes[Int(node)] : 0
    }

    /// Bytes of every file at or under `node` (unknown sizes count 0).
    public func totalSize(of node: Node) -> Int { totalSizes[Int(node)] }

    /// Bytes the files at or under `node` take in the archive; `nil` where any one's isn't known.
    public func totalStoredSize(of node: Node) -> Int? {
        unknownStoredCounts[Int(node)] > 0 ? nil : totalStoredSizes[Int(node)]
    }

    /// Entries at or under `node` that are written (claimants; no duplicates, shadowed entries, or attachments).
    public func totalCount(of node: Node) -> Int { Int(totalCounts[Int(node)]) }

    /// Files at or under `node` whose size isn't known.
    public func unknownSizeCount(of node: Node) -> Int { Int(unknownSizeCounts[Int(node)]) }

    /// The node at `path` (either normalization form), if it's shown; the root for an empty path.
    public func node(at path: ArchivePath) -> Node? {
        guard path.count > 0 else { return Self.root }
        // Unsafe: the name's bytes, read within the call.
        guard let record = unsafe claims.recordIndex(of: path.buffer) else { return nil }
        let node = Int32(truncatingIfNeeded: record + 1)
        return linked[Int(node)] ? node : nil
    }

    /// What extracting `nodes` (each with everything under it) takes: an exact, literal selector for the stored name of
    /// every claimant entry at or under them (never respelled: `..` components and mixed normalization stay as stored),
    /// in archive order of the nodes; `nil` when they cover every entry (the root, or every top-level node).
    ///
    /// Extraction brings what the entries need: their AppleDouble files and forks, and hard links' data.
    ///
    /// - Parameter namesAll: Say every entry's name instead of `nil` when they're all covered: for an extraction that strips
    ///   folders no entry describes (`a/one.txt` alone in an archive).
    public func selection(for nodes: some Sequence<Node>, namesAll: Bool = false) -> EntrySelection? {
        let chosen = Set(nodes)
        if chosen.contains(Self.root) { return nil }
        var names: [ArchivePath] = []
        var stack: [Node] = []
        for node in chosen.sorted() where linked[Int(node)] {
            // A node beneath another chosen one is covered by it.
            var ancestor = parents[Int(node)]
            var covered = false
            while ancestor > 0 {
                if chosen.contains(ancestor) {
                    covered = true
                    break
                }
                ancestor = parents[Int(ancestor)]
            }
            if covered { continue }
            stack.append(node)
            while let next = stack.popLast() {
                if entry(of: next) != nil { names.append(path(of: next)) }
                // Pushed last first, so they're taken in order.
                let start = stack.count
                stack.append(contentsOf: children(of: next))
                stack[start...].reverse()
            }
        }
        if !namesAll, names.count == totalCount(of: Self.root) { return nil }
        return EntrySelection(paths: [], literalPaths: names, scope: .entries)
    }
}
