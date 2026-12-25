public import Darwin

/// Room for one datagram, and what the system says about it: who sent it, when it came, and its traffic class.
///
/// ``DatagramBatch`` moves many at once, but doesn't say so much.
@safe
public struct DatagramReceiver: ~Copyable {
    /// Options of XNU's that no public header has.
    public enum SystemOption {
        /// `SO_TRAFFIC_CLASS`, also the kind of a message that has it.
        public static let trafficClass: Int32 = 0x1086
        /// `SO_RECV_TRAFFIC_CLASS`: have ``DatagramReceiver/trafficClass`` told.
        public static let receivesTrafficClass: Int32 = 0x1087
        /// `SO_RECV_ANYIF`: receive from interfaces that are kept from most programs, too.
        public static let receivesFromAnyInterface: Int32 = 0x1104
        /// `IP_NO_IFT_CELLULAR`.
        public static let excludesCellular: Int32 = 6969
    }

    /// Room for the messages, of a `cmsghdr` (12 bytes) and a value each, aligned to 4.
    private static let controlByteCount = 128

    private let memory: UnsafeMutableRawPointer
    private let capacity: Int
    private var byteCount = 0
    private var address = sockaddr_in()

    /// Who sent the last datagram, if that's an IPv4 address.
    public var sender: in_addr { address.sin_addr }
    /// When it came, in `mach_absolute_time`'s ticks (``MachTicks``): for sockets that have been through ``DatagramBatch/enableArrivalTimes(_:)``, or 0.
    public private(set) var arrival: UInt64 = 0
    /// Its traffic class, for sockets with ``SystemOption/receivesTrafficClass``.
    public private(set) var trafficClass: Int32?

    /// - Parameter byteCount: The largest datagram; what's longer is cut.
    public init(byteCount: Int) {
        capacity = byteCount
        // Unsafe: memory by its address, freed by `deinit`. Safe: it's read only where the kernel wrote.
        unsafe memory = .allocate(byteCount: Self.controlByteCount + byteCount, alignment: 16)
    }

    deinit { unsafe memory.deallocate() }

    /// The last datagram.
    public var bytes: RawSpan {
        @_lifetime(borrow self) borrowing get {
            // Unsafe: a span of the room. Safe: the kernel wrote that many bytes there, and nothing does while this value is borrowed.
            unsafe _overrideLifetime(RawSpan(_unsafeStart: memory + Self.controlByteCount, byteCount: byteCount), borrowing: self)
        }
    }

    /// Takes the next datagram, without waiting for one.
    ///
    /// - Returns: 0, or the error: `EAGAIN` if there's none.
    public mutating func receive(from descriptor: Int32) -> Int32 {
        (byteCount, arrival, trafficClass) = (0, 0, nil)
        var vector = unsafe iovec(iov_base: memory + Self.controlByteCount, iov_len: capacity), message = unsafe msghdr()
        let count = withUnsafeMutablePointer(to: &address) { address in
            withUnsafeMutablePointer(to: &vector) { vector in
                unsafe message.msg_name = UnsafeMutableRawPointer(address)
                unsafe message.msg_namelen = socklen_t(MemoryLayout<sockaddr_in>.size)
                unsafe message.msg_iov = vector
                unsafe message.msg_iovlen = 1
                unsafe message.msg_control = memory
                unsafe message.msg_controllen = socklen_t(Self.controlByteCount)
                while true {
                    // Unsafe: the kernel writes the address, the datagram, and its messages. Safe: each has the size it's told.
                    let count = unsafe recvmsg(descriptor, &message, MSG_DONTWAIT)
                    if count >= 0 || errno != EINTR { return count }
                }
            }
        }
        guard count >= 0 else { return errno }
        byteCount = count
        // Unsafe: loads from the messages' room. Safe: each is within what the kernel says it wrote, which is no more than there is.
        let end = min(Int(unsafe message.msg_controllen), Self.controlByteCount)
        var offset = 0
        while offset + 12 <= end {
            let length = Int(unsafe memory.load(fromByteOffset: offset, as: UInt32.self))
            let level = unsafe memory.load(fromByteOffset: offset + 4, as: Int32.self), kind = unsafe memory.load(fromByteOffset: offset + 8, as: Int32.self)
            guard length >= 12, offset + length <= end else { break }
            switch (level, kind, length) {
            case (SOL_SOCKET, SCM_TIMESTAMP_MONOTONIC, 20): arrival = unsafe memory.loadUnaligned(fromByteOffset: offset + 12, as: UInt64.self)
            case (SOL_SOCKET, SystemOption.trafficClass, 16): trafficClass = unsafe memory.load(fromByteOffset: offset + 12, as: Int32.self)
            default: break
            }
            offset += (length + 3) & ~3
        }
        return 0
    }
}
