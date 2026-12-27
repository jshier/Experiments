internal import Bytes

/// What's kept with a text's nodes, for the few that need more than those: a reference in the place before the first node, 0 until something is noted. A view stays as small as it
/// is, and reading costs nothing for it.
///
/// Like the views that lead here, it's used by one thread at a time: neither they nor their reader are `Sendable`.
@safe final class JSONNodeNotes {
    /// For each node, the array or object it's in, and its place there: an array's index, or the node of a member's name, for both the name and its value.
    private var places: [(container: UInt32, place: UInt32)] = []

    /// How many nodes have been passed on the way to others.
    private var passedCount = 0

    /// The text and its nodes, for decoders that are kept: one copy for all of them.
    private var copy: JSONTextCopy?

    // MARK: The nodes' memory

    // Unsafe, all: a reference stored as bits, eight bytes before the nodes. Safe: nodes only come from `allocate`, which has room for it and sets it to 0; the count that the bits
    // stand for is taken in `of` and given back in `forget`, which clears them.

    static func allocate(capacity: Int) -> UnsafeMutablePointer<JSONNode> {
        let memory = UnsafeMutablePointer<JSONNode>.allocate(capacity: capacity + 1)
        unsafe UnsafeMutableRawPointer(memory).storeBytes(of: 0, as: UInt.self)
        return unsafe memory + 1
    }

    static func deallocate(_ nodes: UnsafePointer<JSONNode>) {
        unsafe forget(nodes)
        unsafe UnsafeMutablePointer(mutating: nodes - 1).deallocate()
    }

    /// For other nodes in the same memory.
    @inline(__always)
    static func forget(_ nodes: UnsafePointer<JSONNode>) {
        let slot = unsafe UnsafeMutableRawPointer(mutating: nodes - 1)
        guard let notes = unsafe UnsafeRawPointer(bitPattern: slot.loadUnaligned(as: UInt.self)) else { return }
        unsafe slot.storeBytes(of: 0, as: UInt.self)
        unsafe Unmanaged<JSONNodeNotes>.fromOpaque(notes).release()
    }

    static func of(_ nodes: UnsafePointer<JSONNode>) -> JSONNodeNotes {
        let slot = unsafe UnsafeMutableRawPointer(mutating: nodes - 1)
        if let notes = unsafe UnsafeRawPointer(bitPattern: slot.loadUnaligned(as: UInt.self)) { return unsafe Unmanaged.fromOpaque(notes).takeUnretainedValue() }
        let notes = JSONNodeNotes()
        unsafe slot.storeBytes(of: UInt(bitPattern: Unmanaged.passRetained(notes).toOpaque()), as: UInt.self)
        return notes
    }

    // MARK: Ways

    /// The way to `view` from the node `root`, which it's in.
    ///
    /// Found by going past what comes before it, and once that has been as much as the whole text, from a table of all places: a path for every element takes no longer than the text
    /// is long, in any order.
    func path(to view: borrowing JSONView, from root: Int) -> [JSONPathComponent] {
        var path: [JSONPathComponent] = []
        if places.isEmpty, passedCount > view.view(at: 0).nextIndex { findPlaces(view.view(at: 0)) }
        guard places.isEmpty else {
            var index = view.index
            while index != root {
                let (container, place) = places[index]
                path.append(view.view(at: Int(container)).kind == .object ? .name(view.view(at: Int(place)).string ?? "") : .index(Int(place)))
                index = Int(container)
            }
            path.reverse()
            return path
        }
        var place = root
        while place != view.index {
            let container = view.view(at: place), isObject = container.kind == .object, end = container.nextIndex
            var child = place &+ 1, position = 0
            while child < end {
                let value = isObject ? child &+ 1 : child, next = view.view(at: value).nextIndex
                // (A member's name has its value's path.)
                if view.index < next {
                    path.append(isObject ? .name(view.view(at: child).string ?? "") : .index(position))
                    place = view.index < value ? view.index : value
                    break
                }
                (child, position) = (next, position &+ 1)
            }
            passedCount &+= position &+ 1
        }
        return path
    }

    private func findPlaces(_ root: borrowing JSONView) {
        let count = root.nextIndex
        places.reserveCapacity(count)
        places.append((0, 0))
        var containers: [(index: UInt32, end: Int, isObject: Bool, count: UInt32)] = [], index = 0
        while true {
            let view = root.view(at: index)
            if view.node.isContainer { containers.append((UInt32(truncatingIfNeeded: index), view.nextIndex, view.kind == .object, 0)) }
            index &+= 1
            // (Every node after the root is in it, so there's one left.)
            guard index < count else { return }
            while containers[containers.count &- 1].end <= index { containers.removeLast() }
            let container = containers[containers.count &- 1]
            if container.isObject {
                let name = UInt32(truncatingIfNeeded: index)
                places.append((container.index, name))
                places.append((container.index, name))
                index &+= 1
            } else {
                places.append((container.index, container.count))
                containers[containers.count &- 1].count &+= 1
            }
        }
    }

    // MARK: Copies

    /// A copy of the text and all of its nodes, made once.
    func copy(of text: RawSpan, _ nodes: UnsafePointer<JSONNode>, count: Int) -> JSONTextCopy {
        if let copy { return copy }
        let copy = unsafe JSONTextCopy(text, nodes, count: count)
        self.copy = copy
        return copy
    }
}

/// A text and its nodes in memory of their own.
@safe final class JSONTextCopy {
    let bytes: UnsafeRawBufferPointer
    let nodes: UnsafePointer<JSONNode>

    init(_ text: RawSpan, _ nodes: UnsafePointer<JSONNode>, count: Int) {
        // Unsafe: copies, and pointers to them. Safe: as much as is there, which nothing changes until `deinit`.
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: text.byteCount, alignment: 16)
        text.withUnsafeBytes { unsafe bytes.copyMemory(from: $0) }
        let copies = unsafe JSONNodeNotes.allocate(capacity: count)
        unsafe copies.initialize(from: nodes, count: count)
        unsafe self.bytes = UnsafeRawBufferPointer(bytes)
        unsafe self.nodes = UnsafePointer(copies)
    }

    deinit {
        // Unsafe: frees what `init` allocated. Safe: who reads it has a reference to this object.
        unsafe bytes.deallocate()
        unsafe JSONNodeNotes.deallocate(nodes)
    }
}
