/// How a tree extracted from a subset of an archive's entries differs from the whole archive's tree restricted to them
/// (an extraction given an `EntrySubset`): every selected path as the full extraction made it, the folders above them
/// (directories, whatever their metadata: made as the planner makes a missing folder), and nothing else. Hard links are
/// compared within the subset's paths (a link whose file wasn't selected links a hidden copy, gone afterwards).
///
/// - Parameters:
///   - subset: The subset's tree (``readTree(_:including:ignoringAttributes:)``).
///   - full: The whole archive's tree, read with the same parts.
///   - selected: The selected entries' paths in the destination (`a/b`).
/// - Returns: A line per difference; empty if the trees agree.
public func subsetDifferences(_ subset: [String: TreeItem], full: [String: TreeItem], selected: Set<String>) -> [String] {
    var expected = Set<String>()
    for path in selected {
        expected.insert(path)
        var parent = Substring(path)
        while let slash = parent.lastIndex(of: "/") {
            parent = parent[..<slash]
            expected.insert(String(parent))
        }
    }
    var differences: [String] = []
    for path in subset.keys.sorted() where !expected.contains(path) {
        differences.append("\(path): extracted, not selected")
    }
    for path in expected.sorted() {
        guard let item = subset[path] else {
            differences.append("\(path): missing")
            continue
        }
        guard selected.contains(path) else {
            if item.kind != .directory { differences.append("\(path): a folder above a selected entry is \(item)") }
            continue
        }
        guard var whole = full[path] else {
            differences.append("\(path): not in the full extraction")
            continue
        }
        // Names of the file outside the subset aren't there.
        if let links = whole.hardLinks { whole.hardLinks = links.filter { expected.contains($0) } }
        if whole != item { differences.append("\(path): \(item), full extraction: \(whole)") }
    }
    return differences
}
