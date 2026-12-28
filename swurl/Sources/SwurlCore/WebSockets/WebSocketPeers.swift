/// A loop's peers by index, in pieces that never move: another one costs its own size, not a copy of all of them and room for as many again.
///
/// Safe: a piece has memory for ``chunkCount`` peers, of which those below ``count`` are there; indices are checked against that, and nothing else has the pointers.
/// (Not a `UniqueArray` of `UniqueArray`s: Swift 6.4.4 destroys the inner one when a `mutate` accessor goes through both.)
@safe
@usableFromInline
struct WebSocketPeers: ~Copyable {
    private static let chunkShift = 5
    private static let chunkCount = 1 << chunkShift

    private var chunks: [UnsafeMutablePointer<WebSocketPeer>] = unsafe []
    private(set) var count = 0

    deinit {
        for unsafe (index, chunk) in unsafe chunks.enumerated() {
            unsafe chunk.deinitialize(count: Swift.min(count - index << Self.chunkShift, Self.chunkCount))
            unsafe chunk.deallocate()
        }
    }

    @inline(__always)
    private func place(_ index: Int) -> UnsafeMutablePointer<WebSocketPeer> {
        precondition(index >= 0 && index < count, "a peer that isn't there")
        return unsafe chunks[index >> Self.chunkShift] + (index & (Self.chunkCount - 1))
    }

    /// A peer's place, looked up once for much that's done there: a message takes a dozen looks at its peer, and each by index costs as much as what it looks for.
    ///
    /// Safe while the loop is: a place never moves, whoever comes or goes, and is another peer's only once that has another generation.
    @safe
    struct Place {
        fileprivate let pointer: UnsafeMutablePointer<WebSocketPeer>

        var peer: WebSocketPeer {
            @inline(always) _read { yield unsafe pointer.pointee }
            @inline(always) nonmutating _modify { yield unsafe &pointer.pointee }
        }
    }

    @inline(__always)
    func at(_ index: Int) -> Place { unsafe Place(pointer: place(index)) }

    subscript(index: Int) -> WebSocketPeer {
        @inline(__always) _read { yield unsafe place(index).pointee }
        @inline(__always) _modify { yield unsafe &place(index).pointee }
    }

    mutating func append(_ peer: consuming WebSocketPeer) {
        if count & (Self.chunkCount - 1) == 0 { unsafe chunks.append(.allocate(capacity: Self.chunkCount)) }
        count += 1
        unsafe place(count - 1).initialize(to: peer)
    }
}
