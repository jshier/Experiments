internal import Darwin

/// Room for a batch of datagrams, and the calls that move them all at once.
///
/// macOS has `recvmsg_x` and `sendmsg_x`, which take many datagrams in one system call. Network.framework and other QUIC implementations use them,
/// but no public header has them (their declarations are in XNU's `bsd/sys/socket_private.h`). So they're looked up by name: where one is missing, or the
/// kernel refuses it, datagrams go one at a time by `recv` and `send`. (There's no `UDP_SEGMENT` or `UDP_GRO`, as on Linux.)
///
/// It starts with room for a few, which a small exchange never fills, and grows while batches come full.
@safe
package struct DatagramBatch: ~Copyable {
    /// XNU's `struct msghdr_x`: a `msghdr`, and the size of the datagram received.
    @unsafe struct Header: BitwiseCopyable {
        var name: UnsafeMutableRawPointer?
        var nameByteCount: UInt32 = 0
        var vector: UnsafeMutablePointer<iovec>?
        var vectorCount: Int32 = 0
        var control: UnsafeMutableRawPointer?
        var controlByteCount: UInt32 = 0
        var flags: Int32 = 0
        var byteCount = 0
    }

    /// `ssize_t f(int socket, const struct msghdr_x *headers, u_int count, int flags)`: how many datagrams were moved, or -1.
    private typealias Call = @convention(c) (Int32, UnsafeMutableRawPointer, UInt32, Int32) -> Int

    // Unsafe: symbols taken for functions of a type. Safe: they're the system's own, with the type XNU declares.
    private static let receiveCall = unsafe systemCall("recvmsg_x"), sendCall = unsafe systemCall("sendmsg_x")

    /// The most datagrams, however full the batches come.
    package let maximumCapacity: Int
    /// The most datagrams now.
    package private(set) var capacity: Int
    /// The most bytes of one.
    package let slotByteCount: Int
    /// The datagrams there are: received and not taken, or written and not sent.
    private var pending = 0..<0
    /// Whether the last batch had no room for more.
    private var wasFull = false
    /// Whether the last ``receive(from:)`` left nothing behind, so that another would find only what came since.
    package private(set) var isDrained = false

    private var bytes: UnsafeMutableRawPointer
    private var headers: UnsafeMutablePointer<Header>
    private var vectors: UnsafeMutablePointer<iovec>
    private var receiveAll: Call?
    private var sendAll: Call?

    /// - Parameters:
    ///   - capacity: The datagrams there's room for at first.
    ///   - maximumCapacity: And at most.
    ///   - slotByteCount: The largest datagram.
    ///   - usesBatches: `false` moves datagrams one at a time, as where the system has no such calls.
    package init(capacity: Int, maximumCapacity: Int, slotByteCount: Int, usesBatches: Bool = true) {
        precondition(capacity > 0 && maximumCapacity >= capacity && slotByteCount > 0, "Room for a datagram")
        self.capacity = capacity
        self.maximumCapacity = maximumCapacity
        self.slotByteCount = slotByteCount
        unsafe (bytes, headers, vectors) = Self.allocate(capacity, slotByteCount)
        unsafe receiveAll = usesBatches ? Self.receiveCall : nil
        unsafe sendAll = usesBatches ? Self.sendCall : nil
    }

    deinit { unsafe Self.deallocate(bytes, headers, vectors) }

    private static func allocate(
        _ count: Int, _ slotByteCount: Int
    ) -> (UnsafeMutableRawPointer, UnsafeMutablePointer<Header>, UnsafeMutablePointer<iovec>) {
        // Unsafe: memory by its address, which the caller frees. Safe: every header and vector is set here, a vector to its slot's `slotByteCount` bytes.
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: count &* slotByteCount, alignment: 64)
        let headers = UnsafeMutablePointer<Header>.allocate(capacity: count), vectors = UnsafeMutablePointer<iovec>.allocate(capacity: count)
        for index in 0..<count {
            unsafe (vectors + index).initialize(to: iovec(iov_base: bytes + index &* slotByteCount, iov_len: slotByteCount))
            unsafe (headers + index).initialize(to: Header(vector: vectors + index, vectorCount: 1))
        }
        return unsafe (bytes, headers, vectors)
    }

    private static func deallocate(_ bytes: UnsafeMutableRawPointer, _ headers: UnsafeMutablePointer<Header>, _ vectors: UnsafeMutablePointer<iovec>) {
        // Unsafe: frees what `allocate` made. Safe: only its owner has it, which ends or takes new memory.
        unsafe bytes.deallocate()
        unsafe headers.deallocate()
        unsafe vectors.deallocate()
    }

    private static func systemCall(_ name: StaticString) -> Call? {
        // Unsafe: a symbol taken for a function of a type. Safe: see the calls' declaration above. (-2 is `RTLD_DEFAULT`.)
        let symbol = unsafe name.utf8Start.withMemoryRebound(to: CChar.self, capacity: name.utf8CodeUnitCount &+ 1) { unsafe dlsym(UnsafeMutableRawPointer(bitPattern: -2), $0) }
        return unsafe symbol.map { unsafe unsafeBitCast($0, to: Call.self) }
    }

    package var isEmpty: Bool { pending.isEmpty }
    package var isFull: Bool { pending.upperBound == capacity }

    /// Forgets the datagrams, and makes room for four times as many if the last batch was full.
    package mutating func removeAll() {
        pending = 0..<0
        guard wasFull, capacity < maximumCapacity else { return }
        wasFull = false
        unsafe Self.deallocate(bytes, headers, vectors)
        capacity = min(capacity &* 4, maximumCapacity)
        unsafe (bytes, headers, vectors) = Self.allocate(capacity, slotByteCount)
    }

    // MARK: Receiving

    /// Takes the datagrams that have come, as many as there's room for, without waiting.
    ///
    /// - Returns: How many, or -1 with `errno`: `EAGAIN` if there are none. ``isDrained`` says whether more may be there.
    package mutating func receive(from descriptor: Int32) -> Int {
        removeAll()
        isDrained = false
        while true {
            let count: Int
            if let call = unsafe receiveAll {
                // Unsafe: the kernel writes the slots, and their datagrams' sizes to the headers. Safe: it's told how many there are, and by its
                // vector the size of each.
                count = unsafe call(descriptor, headers, UInt32(capacity), MSG_DONTWAIT)
            } else {
                // Unsafe: `recv` writes to the first slot. Safe: it's told its size.
                let byteCount = unsafe recv(descriptor, bytes, slotByteCount, MSG_DONTWAIT)
                unsafe headers[0].byteCount = max(byteCount, 0)
                count = byteCount < 0 ? -1 : 1
            }
            if count >= 0 {
                pending = 0..<count
                wasFull = count == capacity
                isDrained = unsafe receiveAll != nil && !wasFull
                return count
            }
            switch errno {
            case EINTR: continue
            case ENOSYS, EPERM:
                guard unsafe receiveAll != nil else { return -1 }
                unsafe receiveAll = nil
            case let error:
                isDrained = error == EAGAIN
                return -1
            }
        }
    }

    /// Gives `body` the next datagram, which is gone afterwards.
    ///
    /// - Precondition: There's one.
    package mutating func takeFirst(_ body: (inout MutableRawSpan) -> Void) {
        precondition(!pending.isEmpty, "No datagram left")
        let index = pending.lowerBound
        pending = index &+ 1..<pending.upperBound
        // Unsafe: a span of a slot. Safe: it has `slotByteCount` bytes, the kernel wrote as many as the header says, and this value is held exclusively.
        var datagram = unsafe MutableRawSpan(_unsafeStart: bytes + index &* slotByteCount, byteCount: min(headers[index].byteCount, slotByteCount))
        body(&datagram)
    }

    // MARK: Sending

    /// Lets `body` write a datagram after those that wait, and returns whether it did.
    ///
    /// - Parameter body: Writes to the room it's given, and returns the datagram's size, or 0 for none.
    /// - Precondition: ``isFull`` is false.
    package mutating func append(_ body: (inout MutableRawSpan) -> Int) -> Bool {
        let index = pending.upperBound
        precondition(index < capacity, "No room for a datagram")
        // Unsafe: a span of a slot. Safe: it has `slotByteCount` bytes, and this value is held exclusively.
        var room = unsafe MutableRawSpan(_unsafeStart: bytes + index &* slotByteCount, byteCount: slotByteCount)
        let count = body(&room)
        guard count > 0 else { return false }
        precondition(count <= slotByteCount, "A datagram larger than its room")
        unsafe vectors[index].iov_len = count
        pending = pending.lowerBound..<index &+ 1
        wasFull = isFull
        return true
    }

    /// Sends the datagrams that wait, in order, until the socket is full.
    ///
    /// - Returns: 0, or the error: `EAGAIN` for a full socket, which leaves the rest waiting. Any other is about the first one left.
    package mutating func send(to descriptor: Int32) -> Int32 {
        while !pending.isEmpty {
            let index = pending.lowerBound, sent: Int
            if pending.count > 1, let call = unsafe sendAll {
                // Unsafe: the kernel reads the slots. Safe: it's told how many there are, and by its vector the size of each.
                sent = unsafe call(descriptor, headers + index, UInt32(pending.count), MSG_DONTWAIT)
            } else {
                // Unsafe: `send` reads a slot. Safe: it's told the datagram's size, which `append` checked.
                sent = unsafe Darwin.send(descriptor, vectors[index].iov_base, vectors[index].iov_len, MSG_NOSIGNAL) < 0 ? -1 : 1
            }
            if sent == 0 { return EAGAIN }
            if sent > 0 {
                pending = index &+ sent..<pending.upperBound
                continue
            }
            switch errno {
            case EINTR: continue
            case ENOSYS, EPERM:
                guard pending.count > 1, unsafe sendAll != nil else { return errno }
                unsafe sendAll = nil
            case let error: return error
            }
        }
        removeAll()
        return 0
    }

    /// Drops the first datagram that waits.
    package mutating func removeFirst() { pending = pending.lowerBound &+ 1..<pending.upperBound }
}
