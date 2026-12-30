public import Bytes
public import Darwin

/// Room for a batch of datagrams, and the calls that move them all at once.
///
/// macOS has `recvmsg_x` and `sendmsg_x`, which take many datagrams in one system call. Network.framework and other QUIC implementations use them,
/// but no public header has them (their declarations are in XNU's `bsd/sys/socket_private.h`). So they're looked up by name: where one is missing, or the
/// kernel refuses it, datagrams go one at a time by `recv` and `send`. (There's no `UDP_SEGMENT` or `UDP_GRO`, as on Linux.)
///
/// It starts with room for a few, which a small exchange never fills, and grows while batches come full.
/// What a slot has stays there: a datagram written where one like it was needs only what differs.
///
/// One that's seldom used, of many, can do without its memory meanwhile: ``giveMemory(to:)``, ``releaseMemory()``. Whatever needs room again takes some itself, unless
/// ``takeMemory(from:)`` did.
@safe
public struct DatagramBatch: ~Copyable {
    /// XNU's `struct msghdr_x`: a `msghdr`, and the size of the datagram received.
    @unsafe @usableFromInline
    struct Header: BitwiseCopyable {
        @usableFromInline var name: UnsafeMutableRawPointer?
        @usableFromInline var nameByteCount: UInt32 = 0
        var vector: UnsafeMutablePointer<iovec>?
        var vectorCount: Int32 = 0
        @usableFromInline var control: UnsafeMutableRawPointer?
        @usableFromInline var controlByteCount: UInt32 = 0
        var flags: Int32 = 0
        @usableFromInline var byteCount = 0
    }

    /// `ssize_t f(int socket, const struct msghdr_x *headers, u_int count, int flags)`: how many datagrams were moved, or -1.
    private typealias Call = @convention(c) (Int32, UnsafeMutableRawPointer, UInt32, Int32) -> Int

    // Unsafe: symbols taken for functions of a type. Safe: they're the system's own, with the type XNU declares.
    private static let receiveCall = unsafe systemCall("recvmsg_x"), sendCall = unsafe systemCall("sendmsg_x")

    /// The most datagrams, however full the batches come.
    public let maximumCapacity: Int
    private let initialCapacity: Int
    /// The most datagrams now.
    @export(implementation) public internal(set) var capacity: Int
    /// The slots there are: ``capacity``, or 0 without memory.
    @export(implementation) var slotCount: Int
    /// The most bytes of one.
    public let slotByteCount: Int
    /// The datagrams there are: received and not taken, or written and not sent.
    @export(implementation) var pending = 0..<0
    /// Whether the last batch had no room for more.
    @export(implementation) var wasFull = false
    /// Whether the last ``receive(from:)`` left nothing behind, so that another would find only what came since.
    public private(set) var isDrained = false

    /// All of it in one: the headers, the vectors, the room for times, and the slots, by the pointers below. (A buffer of no bytes, as far as it knows. What every call
    /// uses comes first: with the slots before it, a few small datagrams would use the block's last page besides its first.)
    private var memory: ByteBuffer
    @export(implementation) var bytes: UnsafeMutableRawPointer
    @export(implementation) var headers: UnsafeMutablePointer<Header>
    @export(implementation) var vectors: UnsafeMutablePointer<iovec>
    /// Each slot's room for the time its datagram came, or for its sender's address, if that's asked for.
    private var extras: UnsafeMutableRawPointer
    private let extra: Extra
    /// The room for either: a `cmsghdr` and 8 bytes, or a `sockaddr_in6`, aligned.
    private static var extraByteCount: Int { 32 }

    /// What's told of a datagram received, besides its bytes.
    public enum Extra: Sendable {
        case none
        /// When it came (``takeAll(_:)``): for sockets that have been through ``enableArrivalTimes(_:)``.
        case time
        /// Who sent it (``takeAllNamed(_:)``): for sockets that aren't connected.
        case source
    }

    private var receiveAll: Call?
    private var sendAll: Call?

    /// - Parameters:
    ///   - capacity: The datagrams there's room for at first.
    ///   - maximumCapacity: And at most.
    ///   - slotByteCount: The largest datagram.
    ///   - extra: What's told of a datagram received, besides its bytes.
    ///   - usesBatches: `false` moves datagrams one at a time, as where the system has no such calls.
    public init(capacity: Int, maximumCapacity: Int, slotByteCount: Int, telling extra: Extra = .none, usesBatches: Bool = true) {
        precondition(capacity > 0 && maximumCapacity >= capacity && slotByteCount > 0, "Room for a datagram")
        self.capacity = capacity
        initialCapacity = capacity
        self.maximumCapacity = maximumCapacity
        self.slotByteCount = slotByteCount
        self.extra = extra
        memory = ByteBuffer(capacity: Self.memoryByteCount(capacity, slotByteCount, extra))
        slotCount = capacity
        unsafe (bytes, headers, vectors, extras) = Self.layOut(memory, capacity, slotByteCount, extra)
        unsafe receiveAll = usesBatches ? Self.receiveCall : nil
        unsafe sendAll = usesBatches ? Self.sendCall : nil
    }

    /// Where the slots begin: after what goes with them, aligned to 64 bytes.
    private static func slotsOffset(_ count: Int, _ extra: Extra) -> Int {
        // (Unsafe by name only: the size of a type that is.)
        let each = unsafe MemoryLayout<Header>.stride &+ MemoryLayout<iovec>.stride &+ (extra == .none ? 0 : extraByteCount)
        return (count &* each &+ 63) & ~63
    }

    private static func memoryByteCount(_ count: Int, _ slotByteCount: Int, _ extra: Extra) -> Int {
        slotsOffset(count, extra) &+ count &* slotByteCount
    }

    /// Makes `memory`, whatever was in it, slots and what goes with them.
    private static func layOut(
        _ memory: borrowing ByteBuffer, _ count: Int, _ slotByteCount: Int, _ extra: Extra
    ) -> (UnsafeMutableRawPointer, UnsafeMutablePointer<Header>, UnsafeMutablePointer<iovec>, UnsafeMutableRawPointer) {
        // Unsafe: memory by its address. Safe: the buffer has `memoryByteCount` bytes or more, which don't move while it isn't grown, and the batch, which has it,
        // uses them only as laid out here: `count` headers and vectors, all set here, a vector to its slot's bytes, the extras' room (which the kernel sets before it's
        // read), and the slots. A header has 48 bytes and a vector 16, so the room begins at a multiple of 16, and has 32 bytes for each.
        let start = unsafe memory._storage.baseAddress!
        let bytes = unsafe start + slotsOffset(count, extra)
        let headers = unsafe start.bindMemory(to: Header.self, capacity: count)
        let vectors = unsafe UnsafeMutableRawPointer(headers + count).bindMemory(to: iovec.self, capacity: count)
        let extras = unsafe UnsafeMutableRawPointer(vectors + count)
        for index in 0..<count {
            unsafe (vectors + index).initialize(to: iovec(iov_base: bytes + index &* slotByteCount, iov_len: slotByteCount))
            unsafe (headers + index).initialize(to: Header(vector: vectors + index, vectorCount: 1))
        }
        return unsafe (bytes, headers, vectors, extras)
    }

    /// Has the slots in memory of its own, or lent, which is empty and large enough.
    private mutating func use(_ memory: consuming ByteBuffer) {
        self.memory = memory
        slotCount = capacity
        unsafe (bytes, headers, vectors, extras) = Self.layOut(self.memory, capacity, slotByteCount, extra)
    }

    /// Room of its own, where there's none.
    @usableFromInline @inline(never)
    mutating func makeRoom() {
        use(ByteBuffer(capacity: Self.memoryByteCount(capacity, slotByteCount, extra)))
    }

    // MARK: Lending

    /// Whether it has memory: it does, but after ``giveMemory(to:)``.
    public var hasMemory: Bool { slotCount > 0 }

    /// Gives its memory to `spares`, if no datagram is in it, received or waiting. What ``fillSlots(_:)`` wrote is gone then. `errno` stays as it is.
    ///
    /// - Returns: Whether it has none now.
    @discardableResult
    public mutating func giveMemory(to spares: inout SpareBuffers) -> Bool {
        guard isEmpty else { return false }
        // (From the first slot on: there may be fewer than those that were taken.)
        pending = 0..<0
        slotCount = 0
        // (What it takes next is that large already.)
        if wasFull { capacity = min(capacity &* 4, maximumCapacity) }
        wasFull = false
        return spares.give(&memory)
    }

    /// Frees its memory, if no datagram is in it: for one that hasn't been used for a while. What comes next finds as much room as in a new one.
    public mutating func releaseMemory() {
        guard isEmpty, slotCount > 0 else { return }
        pending = 0..<0
        slotCount = 0
        wasFull = false
        capacity = initialCapacity
        memory = ByteBuffer(capacity: 0)
    }

    /// Takes memory from `spares`, if it has none: before it receives, or a datagram is written.
    public mutating func takeMemory(from spares: inout SpareBuffers) {
        guard slotCount == 0 else { return }
        use(spares.take(Self.memoryByteCount(capacity, slotByteCount, extra)))
    }

    private static func systemCall(_ name: StaticString) -> Call? {
        // Unsafe: a symbol taken for a function of a type. Safe: see the calls' declaration above. (-2 is `RTLD_DEFAULT`.)
        let symbol = unsafe name.utf8Start.withMemoryRebound(to: CChar.self, capacity: name.utf8CodeUnitCount &+ 1) { unsafe dlsym(UnsafeMutableRawPointer(bitPattern: -2), $0) }
        return unsafe symbol.map { unsafe unsafeBitCast($0, to: Call.self) }
    }

    /// How many datagrams there are: received and not taken, or written and not sent.
    public var count: Int { pending.count }
    public var isEmpty: Bool { pending.isEmpty }
    public var isFull: Bool { pending.upperBound == capacity }

    /// Forgets the datagrams, and makes room for four times as many if the last batch was full.
    public mutating func removeAll() {
        pending = 0..<0
        guard wasFull, capacity < maximumCapacity else { return }
        wasFull = false
        capacity = min(capacity &* 4, maximumCapacity)
        // (The old goes first.)
        memory = ByteBuffer(capacity: 0)
        makeRoom()
    }

    // MARK: Receiving

    /// Takes the datagrams that have come, as many as there's room for, without waiting.
    ///
    /// - Returns: How many, or -1 with `errno`: `EAGAIN` if there are none. ``isDrained`` says whether more may be there.
    public mutating func receive(from descriptor: Int32) -> Int {
        removeAll()
        isDrained = false
        if slotCount == 0 { makeRoom() }
        switch extra {
        case .none: break
        // Unsafe: each header is given its slot's room again, whose size the kernel overwrote. Safe: there's one for each.
        case .time:
            for index in 0..<capacity {
                unsafe headers[index].control = extras + index &* Self.extraByteCount
                unsafe headers[index].controlByteCount = UInt32(Self.extraByteCount)
            }
        case .source:
            for index in 0..<capacity {
                unsafe headers[index].name = extras + index &* Self.extraByteCount
                unsafe headers[index].nameByteCount = UInt32(Self.extraByteCount)
            }
        }
        while true {
            let count: Int
            if let call = unsafe receiveAll {
                // Unsafe: the kernel writes the slots, and their datagrams' sizes to the headers. Safe: it's told how many there are, and by its
                // vector the size of each.
                count = unsafe call(descriptor, headers, UInt32(capacity), MSG_DONTWAIT)
            } else {
                // Unsafe: `recvfrom` writes to the first slot, and to its room for an address, if it has any. Safe: it's told the size of each.
                let byteCount = unsafe recvfrom(descriptor, bytes, slotByteCount, MSG_DONTWAIT, headers[0].name?.assumingMemoryBound(to: sockaddr.self), &headers[0].nameByteCount)
                unsafe headers[0].byteCount = max(byteCount, 0)
                unsafe headers[0].controlByteCount = 0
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
    @inlinable
    public mutating func takeFirst(_ body: (inout MutableRawSpan) -> Void) {
        precondition(!pending.isEmpty, "No datagram left")
        let index = pending.lowerBound
        pending = index &+ 1..<pending.upperBound
        // Unsafe: a span of a slot. Safe: it has `slotByteCount` bytes, the kernel wrote as many as the header says, and this value is held exclusively.
        var datagram = unsafe MutableRawSpan(_unsafeStart: bytes + index &* slotByteCount, byteCount: min(headers[index].byteCount, slotByteCount))
        body(&datagram)
    }

    /// Gives `body` each datagram there is, and when it came: in `mach_absolute_time`'s ticks (``MachTicks``), or 0 where that isn't known.
    @inlinable
    public mutating func takeAll(_ body: (RawSpan, _ arrival: UInt64) -> Void) {
        for index in pending {
            let header = unsafe headers[index]
            var arrival: UInt64 = 0
            // Unsafe: reads the time from the slot's room. Safe: it's after a `cmsghdr` (12 bytes) when the kernel says so many bytes are there, and
            // nothing else was asked for.
            if let control = unsafe header.control, unsafe header.controlByteCount >= 20 { arrival = unsafe control.loadUnaligned(fromByteOffset: 12, as: UInt64.self) }
            // Unsafe: a span of a slot. Safe: as in ``takeFirst(_:)``.
            let datagram = unsafe RawSpan(_unsafeStart: bytes + index &* slotByteCount, byteCount: min(header.byteCount, slotByteCount))
            body(datagram, arrival)
        }
        pending = 0..<0
    }

    /// Gives `body` each datagram there is, and who sent it: the bytes of the address as the system has it, which ``SocketAddress/isNamed(_:)`` knows. None where that isn't told.
    @inlinable
    public mutating func takeAllNamed(_ body: (RawSpan, _ source: RawSpan) -> Void) {
        for index in pending {
            let header = unsafe headers[index]
            // Unsafe: a span of a slot. Safe: as in ``takeFirst(_:)``.
            let datagram = unsafe RawSpan(_unsafeStart: bytes + index &* slotByteCount, byteCount: min(header.byteCount, slotByteCount))
            // Unsafe: a span of the slot's room for an address. Safe: the kernel wrote as much as it says, and no more than the 32 bytes it was given.
            if let name = unsafe header.name { unsafe body(datagram, RawSpan(_unsafeStart: name, byteCount: min(Int(header.nameByteCount), 32))) } else { body(datagram, RawSpan()) }
        }
        pending = 0..<0
    }

    /// Has the kernel say when each of a socket's datagrams comes.
    ///
    /// - Returns: Whether it will.
    @discardableResult
    public static func enableArrivalTimes(_ descriptor: Int32) -> Bool { SocketOptions.set(descriptor, SOL_SOCKET, SO_TIMESTAMP_MONOTONIC, true) }

    // MARK: Sending

    /// Lets `body` write what every slot has to start with: a payload that stays the same.
    ///
    /// - Precondition: ``isEmpty`` is true, and there won't be more room than now (``maximumCapacity``).
    public mutating func fillSlots(_ body: (inout MutableRawSpan) -> Void) {
        precondition(isEmpty && capacity == maximumCapacity, "Slots that stay")
        if slotCount == 0 { makeRoom() }
        for index in 0..<capacity {
            // Unsafe: a span of a slot. Safe: it has `slotByteCount` bytes, and this value is held exclusively.
            var room = unsafe MutableRawSpan(_unsafeStart: bytes + index &* slotByteCount, byteCount: slotByteCount)
            body(&room)
        }
    }

    /// Lets `body` write a datagram after those that wait, and returns whether it did.
    ///
    /// - Parameter body: Writes to the room it's given, and returns the datagram's size, or 0 for none.
    /// - Precondition: ``isFull`` is false.
    @inlinable
    public mutating func append(_ body: (inout MutableRawSpan) -> Int) -> Bool {
        let index = pending.upperBound
        // (Without memory there's no slot at all: the test costs nothing that wasn't there.)
        if index >= slotCount {
            precondition(slotCount == 0, "No room for a datagram")
            makeRoom()
        }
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
    /// One thread at a time may do so with a socket, whichever batch is whose: macOS drops datagrams of several without a word.
    ///
    /// - Returns: 0, or the error: `EAGAIN` for a full socket, which leaves the rest waiting. Any other is about the first one left.
    public mutating func send(to descriptor: Int32) -> Int32 { unsafe send(to: descriptor, at: nil, 0) }

    /// The same from a socket that isn't connected, to one address.
    public mutating func send(to descriptor: Int32, at address: borrowing SocketAddress) -> Int32 {
        // Unsafe: the address by its pointer. Safe: it stays for the call, after which no header has it any more.
        unsafe address.withAddress { name, byteCount in
            for index in pending { unsafe (headers[index].name, headers[index].nameByteCount) = (UnsafeMutableRawPointer(mutating: name), byteCount) }
            let named = pending
            defer { if slotCount > 0 { for index in named { unsafe (headers[index].name, headers[index].nameByteCount) = (nil, 0) } } }
            return unsafe send(to: descriptor, at: name, byteCount)
        }
    }

    private mutating func send(to descriptor: Int32, at name: UnsafePointer<sockaddr>?, _ nameByteCount: socklen_t) -> Int32 {
        while !pending.isEmpty {
            let index = pending.lowerBound, sent: Int
            if pending.count > 1, let call = unsafe sendAll {
                // Unsafe: the kernel reads the slots. Safe: it's told how many there are, and by its vector the size of each.
                sent = unsafe call(descriptor, headers + index, UInt32(pending.count), MSG_DONTWAIT)
            } else {
                // Unsafe: `sendto` reads a slot, and an address if there is one. Safe: it's told the datagram's size, which `append` checked, and the address's.
                sent = unsafe sendto(descriptor, vectors[index].iov_base, vectors[index].iov_len, MSG_NOSIGNAL, name, nameByteCount) < 0 ? -1 : 1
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
    public mutating func removeFirst() { pending = pending.lowerBound &+ 1..<pending.upperBound }
}
