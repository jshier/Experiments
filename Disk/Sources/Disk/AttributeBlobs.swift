import Bytes

/// Extended attributes for a file's writer to set on the descriptor it made the file with (an `XAT` blob,
/// ``ExtendedAttributeBlob``), or none: bytes in the extraction's ``AttributeBlobs``.
@safe
struct AttributeBlob: @unchecked Sendable {
    // Unchecked: the planner writes the bytes before it queues the job that names them (the queue's lock orders the two),
    // and nothing changes them after.
    private let base: UnsafeRawPointer?
    let byteCount: Int

    static var none: AttributeBlob { AttributeBlob() }

    private init() {
        // Unsafe: a pointer property. Safe: `nil`, with no bytes.
        unsafe base = nil
        byteCount = 0
    }

    /// `byteCount` bytes at `base`, which stay there, unchanged, as long as the extraction.
    init(_ base: UnsafeRawPointer, byteCount: Int) {
        // Unsafe: keeps the pointer. Safe: the caller's contract (``AttributeBlobs/add(_:)``).
        unsafe self.base = base
        self.byteCount = byteCount
    }

    var isEmpty: Bool { byteCount == 0 }

    var bytes: RawSpan {
        @_lifetime(borrow self)
        get {
            // Unsafe (both): a span over the bytes, its lifetime set by hand to a borrow of `self`. Safe: `byteCount`
            // bytes there (or `nil` and 0), which stay until the extraction's context goes (`init`'s contract); its
            // writers, the only readers, hold the context.
            let span = unsafe RawSpan(_unsafeStart: base ?? UnsafeRawPointer(bitPattern: 1)!, byteCount: byteCount)
            return unsafe _overrideLifetime(span, borrowing: self)
        }
    }
}

/// The blobs writers set (``AttributeBlob``), copied by the planner into chunks that never move or shrink: one
/// allocation a chunk, none a file. Freed with the extraction's context, after its writers.
struct AttributeBlobs {
    private var chunks: [RawStorage] = []
    /// Bytes of the last chunk in use.
    private var used = 0

    /// The largest blob: a chunk.
    static var maximumByteCount: Int { ExtendedAttributeBlob.maximumWriterByteCount }

    /// Copies `blob` (at most ``maximumByteCount`` bytes).
    mutating func add(_ blob: RawSpan) -> AttributeBlob {
        let count = blob.byteCount
        precondition(count <= Self.maximumByteCount, "extended attributes larger than a chunk")
        guard count > 0 else { return .none }
        if chunks.isEmpty || count > Self.maximumByteCount - used {
            chunks.append(RawStorage(byteCount: Self.maximumByteCount))
            used = 0
        }
        // Unsafe: a pointer into the last chunk. Safe: `count` bytes from there are within it (checked above), and no
        // blob has them yet (`used`).
        let base = unsafe chunks[chunks.count - 1].base + used
        // Unsafe: copies the blob there. Safe: as above; the span's buffer is valid inside the closure, not empty, and
        // separate from the chunk.
        blob.withUnsafeBytes { unsafe base.copyMemory(from: $0.baseAddress!, byteCount: count) }
        used += count
        // Unsafe: the copy's address. Safe: the chunk stays, and these bytes of it unchanged, as long as this value.
        return unsafe AttributeBlob(base, byteCount: count)
    }
}
