/// What a worker has to do, the same for all its streams.
public struct TransferPlan: Sendable {
    public var isDatagrams = false
    /// A write's size, or a datagram's (`-l`).
    public var blockByteCount = 128 << 10
    /// Whether blocks may be gathered into larger calls: nobody asked for their size.
    public var gathersBlocks = true
    /// Bits a second for each stream; 0 for as fast as it goes.
    public var rate: UInt64 = 0
    public var burst = 0
    public var uses64BitCounters = false
    public var repeatsPayload = false
    /// `-Z`: sent by `sendfile`, from a file that's only in memory.
    public var isZeroCopy = false
    /// When the test began: what pacing counts from.
    public var start: UInt64 = 0
    /// The most datagrams in one call.
    public var maximumBatch = 64
    /// The most that unpaced datagrams take in one call.
    public var unpacedBatchByteCount = 256 << 10
    /// Whether a stream stays open when its share of what's to be sent has gone. (A server's: iperf3's
    /// client reads a stream that has ended over and over, and doesn't end itself.)
    public var keepsStreamsOpen = false
    /// The sockets' buffers, where somebody asked for a size; 0 for the system's.
    public var windowByteCount = 0

    public init() {}
}

/// One of a worker's streams.
public struct TransferStream: Sendable {
    public let descriptor: Int32
    /// `-F`: what's sent is read from it, and what's received written to it; -1 for none.
    public let file: Int32
    public let counters: StreamCounters

    public init(descriptor: Int32, file: Int32 = -1, counters: StreamCounters) {
        self.descriptor = descriptor
        self.file = file
        self.counters = counters
    }
}
