import Foundation
import NativeArchives

// The inspector's search: which nodes' names contain the query, kept as a byte of marks per node (``SearchMarks``) so
// the map and the outline can show matches, and what holds them, without a set of nodes. Run on the document's queue
// in slices, and kept current as entries arrive (`InspectorDocument`).

/// What a search found, when its scan caught up with the tree.
public struct SearchSummary: Equatable, Sendable {
    /// The query searched for, as typed.
    public var query: String
    public var matches: Int
    /// The folder to show the matches in: the deepest holding every one (its parent, when that is itself a match or a
    /// file, so the match is drawn). `nil` with no matches.
    public var folder: Int32?

    public init(query: String, matches: Int, folder: Int32?) {
        self.query = query
        self.matches = matches
        self.folder = folder
    }
}

/// A query, prepared once: names contain it case-insensitively and by canonical equivalence (Foundation's
/// `.caseInsensitive`), with a byte comparison when both are ASCII (the same answer, without making a `String`).
public struct SearchQuery: Sendable {
    let text: String
    /// The query's bytes, lowercased, when it's all ASCII.
    private let asciiLowercased: [UInt8]?

    public init(_ text: String) {
        self.text = text
        let bytes = Array(text.utf8)
        asciiLowercased = bytes.allSatisfy { $0 < 0x80 } ? bytes.map(Self.lowercased) : nil
    }

    func matches(_ name: ArchivePath) -> Bool {
        if let needle = asciiLowercased, let found = Self.asciiContains(name.bytes, needle) { return found }
        return name.description.range(of: text, options: .caseInsensitive) != nil
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte | 0x20 : byte
    }

    /// Whether `name` contains `needle` (lowercased ASCII), ignoring ASCII case; `nil` when `name` isn't all ASCII
    /// (Foundation decides). Names are short: a plain scan. (Bytes has no case-folding search to reuse, and this one
    /// answers only for ASCII, so it stays here.)
    private static func asciiContains(_ name: RawSpan, _ needle: [UInt8]) -> Bool? {
        let count = name.byteCount
        // Unsafe: a typed load; safe: one byte at an offset inside the span (the load checks its bounds).
        func byte(_ offset: Int) -> UInt8 { unsafe name.unsafeLoad(fromByteOffset: offset, as: UInt8.self) }
        for offset in 0..<count where byte(offset) >= 0x80 { return nil }
        guard !needle.isEmpty else { return true }
        guard needle.count <= count else { return false }
        for start in 0...(count - needle.count) {
            var offset = 0
            while offset < needle.count, lowercased(byte(start + offset)) == needle[offset] { offset += 1 }
            if offset == needle.count { return true }
        }
        return false
    }
}

/// A search over one tree: its marks, how far it has scanned, and what it found.
public struct TreeSearch: Sendable {
    let query: SearchQuery
    /// Which search this is: a newer one's slices stop an older one's.
    let generation: Int
    /// ``SearchMarks`` per node.
    private(set) var marks: [UInt8]
    /// Nodes below this have been matched.
    private(set) var scanned: Int
    public private(set) var count = 0
    /// The deepest node every match is at or under.
    private(set) var common: Int32?

    public init(query: SearchQuery, generation: Int, nodeCount: Int) {
        self.query = query
        self.generation = generation
        marks = [UInt8](repeating: 0, count: nodeCount)
        // The root has no name.
        scanned = min(1, nodeCount)
    }

    /// Whether every node of `tree` has been matched.
    func isCaughtUp(with tree: ArchiveTree) -> Bool { scanned >= tree.nodeCount }

    /// Whether a match isn't shown any more, or is only now: nodes come and go while the archive is read.
    private func isOutdated(by tree: ArchiveTree) -> Bool {
        (0..<min(scanned, tree.nodeCount)).contains { node in
            let marks = marks[node] & (SearchMarks.matches | SearchMarks.hidden)
            return marks != 0 && tree.isShown(Int32(node)) == (marks == SearchMarks.hidden)
        }
    }

    /// Goes on with `tree`, which had `count` nodes before entries came: one that had caught up matches the new nodes now, one still scanning reaches
    /// them in its slices.
    public mutating func follow(_ tree: ArchiveTree, grownFrom count: Int) {
        let hadCaughtUp = scanned == count
        // What it matched may have been merged into its file since.
        if isOutdated(by: tree) { self = restarted(nodeCount: tree.nodeCount) }
        if hadCaughtUp { scan(tree) }
    }

    /// The same query over a new tree (a read started over), or a changed one: nothing matched yet.
    func restarted(nodeCount: Int) -> TreeSearch {
        TreeSearch(query: query, generation: generation, nodeCount: nodeCount)
    }

    /// Matches up to `limit` more nodes of `tree` (a slice of a scan, or the nodes a batch added once caught up).
    public mutating func scan(_ tree: ArchiveTree, limit: Int = .max) {
        let end = tree.nodeCount
        if marks.count < end { marks.append(contentsOf: repeatElement(0, count: end - marks.count)) }
        let stop = scanned + min(limit, end - scanned)
        for node in Int32(scanned)..<Int32(stop) where query.matches(tree.name(of: node)) {
            // (Merged into the file it describes: nothing to show, unless that changes.)
            if tree.isShown(node) { mark(node, in: tree) } else { marks[Int(node)] = SearchMarks.hidden }
        }
        scanned = stop
    }

    /// Records a match: the node, the folders holding it (up to the first already holding one), and the deepest node
    /// holding every match.
    private mutating func mark(_ node: Int32, in tree: ArchiveTree) {
        // Where this match's path meets earlier matches': itself if it already holds one, else its first marked folder.
        var joined: Int32? = marks[Int(node)] & SearchMarks.holds != 0 ? node : nil
        marks[Int(node)] |= SearchMarks.matches
        count += 1
        var folder = tree.parent(of: node)
        while joined == nil, let current = folder {
            let had = marks[Int(current)]
            marks[Int(current)] |= SearchMarks.holds
            // A marked folder's own folders hold a match already.
            if had != 0 { joined = current }
            folder = tree.parent(of: current)
        }
        guard let current = common else {
            common = node
            return
        }
        // Every earlier match is at or under `current`; this one meets their paths at `joined`. Above `current`, the
        // paths now part there; at or under it, `current` still holds everything.
        if let joined, joined != current, Self.isAncestor(joined, of: current, in: tree) { common = joined }
    }

    private static func isAncestor(_ ancestor: Int32, of node: Int32, in tree: ArchiveTree) -> Bool {
        var current = tree.parent(of: node)
        while let next = current {
            if next == ancestor { return true }
            current = tree.parent(of: next)
        }
        return false
    }

    public func summary(in tree: ArchiveTree) -> SearchSummary {
        var folder = common
        if let node = common, marks[Int(node)] & SearchMarks.matches != 0 || !tree.isFolder(node) {
            folder = tree.parent(of: node) ?? ArchiveTree.root
        }
        return SearchSummary(query: query.text, matches: count, folder: folder)
    }

    /// The top-most matches (none under another): selecting them selects every match.
    func coveringMatches(in tree: ArchiveTree) -> [Int32] {
        var found: [Int32] = []
        var stack: [Int32] = [ArchiveTree.root]
        while let next = stack.popLast() {
            for child in tree.children(of: next) where Int(child) < marks.count {
                let marks = marks[Int(child)]
                if marks & SearchMarks.matches != 0 {
                    found.append(child)
                } else if marks & SearchMarks.holds != 0 {
                    stack.append(child)
                }
            }
        }
        return found
    }
}
