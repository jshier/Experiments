import Foundation

// The inspector prototypes' data: a listing (what `ArchiveCatalog` holds, as a struct of arrays) and the tree derived
// from a prefix of it (what NativeArchives' phase-2 `ArchiveTree` would provide: parents, children in archive order,
// folder totals). Everything here is nonisolated and Sendable so it can be built off the main actor and published as
// an immutable snapshot.

/// The archive's entries in archive order, as `unwrap list -j` prints them (converted to TSV by `render.sh`).
struct Listing: Sendable {
    var title: String
    var paths: [String] = []
    /// 0 file, 1 directory, 2 symbolic link, 3 hard link, 4 other.
    var kinds: [UInt8] = []
    /// Bytes; -1 when the format doesn't say.
    var sizes: [Int64] = []
    var storedSizes: [Int64] = []
    /// `TypeFamily.rawValue`, classified once from the name's bytes.
    var families: [UInt8] = []

    var count: Int { paths.count }

    static func load(tsv file: String, title: String) throws -> Listing {
        let text = try String(contentsOfFile: file, encoding: .utf8)
        var listing = Listing(title: title)
        listing.paths.reserveCapacity(200_000)
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 4 else { continue }
            let path = String(fields[0])
            let kind: UInt8 = switch fields[1] {
            case "file": 0
            case "directory": 1
            case "symbolicLink": 2
            case "hardLink": 3
            default: 4
            }
            listing.paths.append(path)
            listing.kinds.append(kind)
            listing.sizes.append(Int64(fields[2]) ?? -1)
            listing.storedSizes.append(Int64(fields[3]) ?? -1)
            var family = kind == 1 ? TypeFamily.other : TypeFamily(name: path.utf8.span.bytes)
            // An extensionless file with an execute bit is a program (`swift-frontend`, a framework's binary): the
            // name alone says Other. The app's classifier should take the mode too (a proposal for DataPalette).
            if family == .other, kind == 0, fields.count >= 5, let mode = Int(fields[4], radix: 8), mode & 0o111 != 0 {
                family = .executable
            }
            listing.families.append(UInt8(family.rawValue))
        }
        return listing
    }
}

/// Folders and their totals over the first `prefix` entries. Children keep archive order (linked first/next), and a
/// parent always precedes its children, so totals accumulate in one reverse pass.
struct ArchiveTree: Sendable {
    /// Entry index per node; -1 for a folder the archive didn't store (a ZIP without directory entries).
    var entry: [Int32] = []
    var parent: [Int32] = []
    var firstChild: [Int32] = []
    var lastChild: [Int32] = []
    var nextSibling: [Int32] = []
    var depth: [UInt8] = []
    var isFolder: [Bool] = []
    /// The node's own size (files) or its subtree's (folders), unknown sizes counted as 0.
    var total: [Int64] = []
    /// Entries in the subtree, the node included.
    var count: [Int32] = []
    /// Leaf: its family; folder: the family with the most bytes below it.
    var family: [UInt8] = []
    var names: [Substring] = []
    /// Per family bytes, over the whole tree (the legend's shares).
    var familyTotals = [Int64](repeating: 0, count: 8)
    let prefix: Int
    let listing: Listing

    var nodeCount: Int { entry.count }
    var root: Int32 { 0 }

    init(listing: Listing, prefix: Int) {
        self.listing = listing
        self.prefix = min(prefix, listing.count)
        var index: [Substring: Int32] = [:]
        index.reserveCapacity(self.prefix + 1024)
        // Node 0: the archive itself.
        append(entry: -1, parent: -1, folder: true, name: Substring(listing.title), depth: 0)
        for i in 0..<self.prefix {
            let path = Substring(listing.paths[i])
            let parentNode = ensureFolder(path: parentPath(of: path), index: &index)
            let node = append(
                entry: Int32(i),
                parent: parentNode,
                folder: listing.kinds[i] == 1,
                name: lastComponent(of: path),
                depth: depth[Int(parentNode)] &+ 1
            )
            if listing.kinds[i] == 1 { index[path] = node }
            total[Int(node)] = max(listing.sizes[i], 0)
            family[Int(node)] = listing.families[i]
            if listing.kinds[i] != 1 { familyTotals[Int(listing.families[i])] += max(listing.sizes[i], 0) }
        }
        // Totals and dominant families, children before parents.
        var familyBytes = [[Int64]](repeating: [], count: nodeCount)
        for node in stride(from: nodeCount - 1, through: 1, by: -1) {
            let p = Int(parent[node])
            total[p] += total[node]
            count[p] += count[node]
            if familyBytes[p].isEmpty { familyBytes[p] = [Int64](repeating: 0, count: 8) }
            if isFolder[node] {
                if !familyBytes[node].isEmpty {
                    for f in 0..<8 { familyBytes[p][f] += familyBytes[node][f] }
                }
            } else {
                familyBytes[p][Int(family[node])] += total[node]
            }
        }
        for node in 0..<nodeCount where isFolder[node] && !familyBytes[node].isEmpty {
            let bytes = familyBytes[node]
            family[node] = UInt8(bytes.indices.max { bytes[$0] < bytes[$1] } ?? 7)
        }
    }

    @discardableResult
    private mutating func append(entry e: Int32, parent p: Int32, folder: Bool, name: Substring, depth d: UInt8) -> Int32 {
        let node = Int32(entry.count)
        entry.append(e)
        parent.append(p)
        firstChild.append(-1)
        lastChild.append(-1)
        nextSibling.append(-1)
        depth.append(d)
        isFolder.append(folder)
        total.append(0)
        count.append(1)
        family.append(UInt8(TypeFamily.other.rawValue))
        names.append(name)
        if p >= 0 {
            if lastChild[Int(p)] >= 0 { nextSibling[Int(lastChild[Int(p)])] = node } else { firstChild[Int(p)] = node }
            lastChild[Int(p)] = node
        }
        return node
    }

    private mutating func ensureFolder(path: Substring?, index: inout [Substring: Int32]) -> Int32 {
        guard let path else { return 0 }
        if let node = index[path] { return node }
        let parentNode = ensureFolder(path: parentPath(of: path), index: &index)
        let node = append(entry: -1, parent: parentNode, folder: true, name: lastComponent(of: path), depth: depth[Int(parentNode)] &+ 1)
        index[path] = node
        return node
    }

    func children(of node: Int32) -> [Int32] {
        var result: [Int32] = []
        var child = firstChild[Int(node)]
        while child >= 0 {
            result.append(child)
            child = nextSibling[Int(child)]
        }
        return result
    }

    /// Descends through folders with one child (`Xcode.app/Contents`), where a view would otherwise open on one bar.
    func firstBranching(from node: Int32) -> Int32 {
        var node = node
        while firstChild[Int(node)] >= 0, nextSibling[Int(firstChild[Int(node)])] < 0, isFolder[Int(firstChild[Int(node)])] {
            node = firstChild[Int(node)]
        }
        return node
    }

    func path(of node: Int32) -> [Int32] {
        var result: [Int32] = []
        var node = node
        while node >= 0 {
            result.append(node)
            node = parent[Int(node)]
        }
        return result.reversed()
    }

    /// The node whose path (relative to the archive) is `path`, by walking names.
    func node(at path: String) -> Int32? {
        var node: Int32 = 0
        for component in path.split(separator: "/") {
            var child = firstChild[Int(node)]
            while child >= 0, names[Int(child)] != component { child = nextSibling[Int(child)] }
            guard child >= 0 else { return nil }
            node = child
        }
        return node
    }

    func isAncestor(_ a: Int32, of b: Int32) -> Bool {
        var node = b
        while node >= 0 {
            if node == a { return true }
            node = parent[Int(node)]
        }
        return false
    }
}

private func parentPath(of path: Substring) -> Substring? {
    guard let slash = path.lastIndex(of: "/") else { return nil }
    return path[..<slash]
}

private func lastComponent(of path: Substring) -> Substring {
    guard let slash = path.lastIndex(of: "/") else { return path }
    return path[path.index(after: slash)...]
}
