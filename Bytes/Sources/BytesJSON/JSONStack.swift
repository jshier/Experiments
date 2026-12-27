/// A stack in memory of its own, whose elements are moved in and out: for this package's readers.
@safe @frozen public struct _JSONStack<Element>: ~Copyable {
    // `used` elements from `base` on are initialized, and there's room for `capacity`.
    @export(implementation) var base: UnsafeMutablePointer<Element>
    @export(implementation) var capacity: Int
    @export(implementation) var used = 0

    @export(implementation)
    public var count: Int { @inline(always) get { used } }

    /// Whether the memory is this stack's own, to be freed.
    @export(implementation) var isOwner: Bool

    @export(implementation) @inline(always)
    public init() {
        capacity = 32
        unsafe base = .allocate(capacity: 32)
        isOwner = true
    }

    /// A stack that starts in memory of the caller's.
    ///
    /// - Precondition: Unsafe: nothing's initialized there, and it stays as long as the stack.
    @unsafe @export(implementation) @inline(always)
    init(startingIn memory: UnsafeMutableRawPointer, byteCount: Int) {
        capacity = byteCount / MemoryLayout<Element>.stride
        unsafe base = memory.bindMemory(to: Element.self, capacity: capacity)
        isOwner = false
    }

    @export(implementation)
    deinit {
        // Unsafe: frees the memory. Safe: only if it's this stack's own, and what's initialized is what `used` says.
        unsafe base.deinitialize(count: used)
        if isOwner { unsafe base.deallocate() }
    }

    @export(implementation) @inline(always)
    public mutating func push(_ element: consuming Element) {
        if used == capacity { grow() }
        // Unsafe: a store without a check. Safe: there's room.
        unsafe (base + used).initialize(to: element)
        used &+= 1
    }

    @export(implementation) @inline(always)
    public mutating func pop() -> Element {
        precondition(count > 0, "An empty stack")
        used &-= 1
        // Unsafe: a load without a check. Safe: it was initialized, and isn't counted any more.
        return unsafe (base + used).move()
    }

    /// Forgets the last ones, which the caller moves away from where this says they are, before anything's added.
    @unsafe @export(implementation) @inline(always)
    public mutating func removeLast(_ removed: Int) -> UnsafeMutablePointer<Element> {
        precondition(removed >= 0 && removed <= count, "More than there are")
        used &-= removed
        return unsafe base + used
    }

    @export(implementation) @inline(never)
    mutating func grow() {
        // Unsafe: moves all elements. Safe: to memory with room for twice as many.
        let memory = UnsafeMutablePointer<Element>.allocate(capacity: capacity &* 2)
        unsafe memory.moveInitialize(from: base, count: used)
        if isOwner { unsafe base.deallocate() }
        unsafe base = memory
        capacity &*= 2
        isOwner = true
    }
}
