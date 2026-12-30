import NativeArchives

// The inspector's outline: the archive as a tree beside the map, flattened into rows off the main actor (one array,
// rebuilt as a whole: macOS's `List` reads every row's id when its rows change, so their number is capped).

/// One row of the outline: an item, or the rest of a folder's items past what's listed.
public struct OutlineRow: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case item(isFolder: Bool, isExpanded: Bool, hasChildren: Bool)
        /// The rest of `folder`'s items (the row's `count` of them), listed on the map.
        case more(folder: Int32)
    }

    /// The node, or `-1 - folder` for a folder's "more" row (no node's).
    public let id: Int32
    public let depth: Int
    public let name: String
    public let bytes: Int
    /// Entries at or under the item; for a "more" row, the items it stands for.
    public let count: Int
    public let fill: UInt8
    /// A search's match (searching lists only matches and the folders holding them).
    public let isMatch: Bool
    public let kind: Kind

    public init(id: Int32, depth: Int, name: String, bytes: Int, count: Int, fill: UInt8, isMatch: Bool, kind: Kind) {
        self.id = id
        self.depth = depth
        self.name = name
        self.bytes = bytes
        self.count = count
        self.fill = fill
        self.isMatch = isMatch
        self.kind = kind
    }

    public var isFolder: Bool {
        if case let .item(isFolder, _, _) = kind { return isFolder }
        return false
    }
}

/// The outline's rows as the model holds them: replaced whole, compared by generation (never row by row on the main
/// actor).
struct OutlineRows: Equatable, Sendable {
    var rows: [OutlineRow] = []
    var generation = 0

    static func ==(lhs: Self, rhs: Self) -> Bool { lhs.generation == rhs.generation }
}

/// What's expanded in the outline: the zoom root and the folders above it (while it is the zoom root), what the person
/// expanded, minus what they collapsed while this root was shown.
struct OutlineExpansion: Sendable {
    var expanded: Set<Int32> = []
    var collapsed: Set<Int32> = []
    /// The zoom root `collapsed` was chosen under: another root shows its path expanded again.
    var collapsedRoot: Int32?

    mutating func set(_ node: Int32, isExpanded: Bool, root: Int32) {
        if collapsedRoot != root {
            collapsed = []
            collapsedRoot = root
        }
        if isExpanded {
            collapsed.remove(node)
            expanded.insert(node)
        } else {
            expanded.remove(node)
            collapsed.insert(node)
        }
    }
}

enum OutlineBuilder {
    static let maximumChildren = 1000
    static let maximumRows = 5000
    static let maximumSearchRows = 2000

    /// The rows of `tree`: from its top, `expansion`'s folders and the path to `root` open; or, with `search`, only
    /// matches and the folders holding them, all open.
    static func rows(_ source: TreeSource, root: Int32, expansion: OutlineExpansion, search: TreeSearch?) -> [OutlineRow] {
        let tree = source.tree
        var path: Set<Int32> = []
        var node: Int32? = root
        while let current = node {
            path.insert(current)
            node = tree.parent(of: current)
        }
        let collapsed = expansion.collapsedRoot == root ? expansion.collapsed : []
        func isExpanded(_ folder: Int32) -> Bool {
            if let search { return Int(folder) < search.marks.count && search.marks[Int(folder)] & SearchMarks.holds != 0 }
            return (path.contains(folder) || expansion.expanded.contains(folder)) && !collapsed.contains(folder)
        }
        func isListed(_ child: Int32) -> Bool {
            guard let search else { return true }
            return Int(child) < search.marks.count && search.marks[Int(child)] != 0
        }
        let limit = search == nil ? maximumRows : maximumSearchRows
        var rows: [OutlineRow] = []
        var isFull = false

        func list(_ folder: Int32, depth: Int) {
            var shown = 0
            var children = tree.children(of: folder)
            while let child = children.next() {
                guard isListed(child) else { continue }
                if shown == maximumChildren || rows.count >= limit {
                    // The rest of the folder's items in one row; past the whole cap, nothing more is listed.
                    var rest = 1
                    while let next = children.next() {
                        if isListed(next) { rest += 1 }
                    }
                    rows.append(OutlineRow(id: -1 - folder, depth: depth, name: "", bytes: 0, count: rest, fill: MapFill.aggregate, isMatch: false, kind: .more(folder: folder)))
                    if rows.count >= limit { isFull = true }
                    return
                }
                shown += 1
                let isFolder = tree.isFolder(child)
                let open = isFolder && isExpanded(child)
                // (`isListed` checked the index while searching.)
                let marks = search.map { $0.marks[Int(child)] } ?? 0
                rows.append(OutlineRow(
                    id: child, depth: depth, name: tree.name(of: child).description, bytes: tree.totalSize(of: child),
                    // A folder's kind is what most of its bytes are: a walk of everything under it, too much per row.
                    count: tree.totalCount(of: child), fill: isFolder && source.colorBy == .type ? MapFill.folder : source.fill(of: child),
                    isMatch: marks & SearchMarks.matches != 0,
                    kind: .item(isFolder: isFolder, isExpanded: open, hasChildren: tree.childCount(of: child) > 0)
                ))
                if open {
                    list(child, depth: depth + 1)
                    if isFull { return }
                }
            }
        }
        list(ArchiveTree.root, depth: 0)
        return rows
    }
}
