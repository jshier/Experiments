import NativeArchives

/// The archive's tree as the map's layout reads it, with each file's fill from its cached family or its compression.
/// Used only under the document's lock.
struct TreeSource: MapSource {
    let tree: ArchiveTree
    let families: [UInt8]
    let colorBy: Inspector.ColorBy
    /// A search's marks per node (``SearchMarks``), `nil` when there's none.
    var marks: [UInt8]?

    var isSearching: Bool { marks != nil }

    func searchMarks(of node: Int32) -> UInt8 {
        guard let marks, Int(node) < marks.count else { return 0 }
        return marks[Int(node)]
    }

    func isFolder(_ node: Int32) -> Bool { tree.isFolder(node) }
    func totalSize(_ node: Int32) -> Int { tree.totalSize(of: node) }
    func totalCount(_ node: Int32) -> Int { tree.totalCount(of: node) }
    func name(of node: Int32) -> String { tree.name(of: node).description }

    func forEachChild(of node: Int32, _ body: (Int32) -> Void) {
        for child in tree.children(of: node) {
            body(child)
        }
    }

    func forEachSibling(from first: Int32, through last: Int32, _ body: (Int32) -> Void) {
        for node in tree.siblings(from: first) {
            body(node)
            if node == last { return }
        }
    }

    /// Every file at or under `node` (a file is its own).
    func forEachFile(under node: Int32, _ body: (Int32) -> Void) {
        guard tree.isFolder(node) else { return body(node) }
        var stack = [node]
        while let next = stack.popLast() {
            for child in tree.children(of: next) {
                if tree.isFolder(child) { stack.append(child) } else { body(child) }
            }
        }
    }

    /// A file's family or compression bucket; a folder drawn as one fill takes what most of its bytes are.
    func fill(of node: Int32) -> UInt8 {
        switch colorBy {
        case .type:
            guard tree.isFolder(node) else { return families[Int(node)] }
            var bytes = [Int](repeating: 0, count: TypeFamily.allCases.count)
            forEachFile(under: node) { file in
                bytes[Int(families[Int(file)])] += tree.totalSize(of: file)
            }
            guard let largest = bytes.indices.max(by: { bytes[$0] < bytes[$1] }), bytes[largest] > 0 else { return MapFill.folder }
            return UInt8(largest)
        case .compression:
            let size = tree.totalSize(of: node)
            guard size > 0, let stored = tree.totalStoredSize(of: node) else { return MapFill.aggregate }
            return MapFill.compression(ratio: Double(stored) / Double(size))
        }
    }
}
