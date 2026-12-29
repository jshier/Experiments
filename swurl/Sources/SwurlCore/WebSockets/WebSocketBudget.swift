internal import Bytes
internal import Darwin
import Synchronization
internal import WebSocket

/// How much memory the messages on their way may take in all the loops that share it: what waits for peers to take it, and what has come of messages that aren't whole.
///
/// Each peer has limits of its own (``WebSocketLoopOptions/maximumQueuedByteCount``, `maximumMessageByteCount`), which many peers together can turn into any amount. Over
/// the budget, the peer that holds the most goes, and then the next, until it's met: one that doesn't read what it's sent as ``WebSocketEnd/tooSlow``, one whose
/// message isn't whole as ``WebSocketEnd/overBudget``, with a Close that says to try again later. Peers that hold no more than 64 KB aren't counted, and never go. Of
/// loops that share a budget only those see to it that hold more than their share of it, each among its own peers: one with little loses nobody for another's.
///
/// Counted is the memory that's taken (`ByteBuffer.heldByteCount`): of a large message as far as it has come, not as long as its peer says it will be; and of memory
/// that a longer one had before, as far as that went. The state of connections, some kilobytes each, isn't.
public final class WebSocketBudget: Sendable {
    /// For all loops of the process that aren't given another: a sixteenth of the machine's memory.
    public static let shared = WebSocketBudget(byteCount: sysconf(_SC_PHYS_PAGES) / 16 * sysconf(_SC_PAGESIZE))

    public let byteCount: Int
    private let used = Atomic(0)
    private let loopCount = Atomic(0)

    /// - Precondition: `byteCount` isn't negative.
    public init(byteCount: Int) {
        precondition(byteCount >= 0, "a negative budget")
        self.byteCount = byteCount
    }

    /// How much is held now, by peers that hold more than 64 KB.
    public var usedByteCount: Int { used.load(ordering: .relaxed) }

    var isExceeded: Bool { usedByteCount > byteCount }

    func change(by byteCount: Int) { used.add(byteCount, ordering: .relaxed) }

    func join() { loopCount.add(1, ordering: .relaxed) }

    func leave(holding byteCount: Int) {
        change(by: -byteCount)
        loopCount.subtract(1, ordering: .relaxed)
    }

    /// Whether a loop that holds so much is one to see to it: the budget is exceeded, and not by others alone. (Of loops that exceed it together, one always is.)
    func isExceeded(byOneHolding byteCount: Int) -> Bool { isExceeded && byteCount > self.byteCount / Swift.max(loopCount.load(ordering: .relaxed), 1) }
}

extension WebSocketPeer {
    /// The memory for what comes in parts, and for what waits to be taken.
    private var receivingByteCount: Int { received.heldByteCount + message.heldByteCount }
    private var sendingByteCount: Int { held.heldByteCount + socket.outputHeldByteCount }

    /// Whether what it holds is, for the most part, what it doesn't take.
    var isSlow: Bool { sendingByteCount >= receivingByteCount }

    /// What a budget counts.
    var countableByteCount: Int {
        let byteCount = receivingByteCount + sendingByteCount
        return byteCount > WebSocketSet.uncountedByteCount ? byteCount : 0
    }
}

extension WebSocketSet {
    /// The most that a peer may hold without its being counted.
    static let uncountedByteCount = 64 << 10

    /// Tells the budget what has changed of a peer's memory.
    @inline(__always)
    mutating func account(for index: Int) {
        let byteCount = peers[index].countableByteCount
        guard byteCount != peers[index].countedByteCount else { return }
        options.budget.change(by: byteCount - peers[index].countedByteCount)
        heldByteCount += byteCount - peers[index].countedByteCount
        peers[index].countedByteCount = byteCount
    }

    /// Whether this loop is one to see to it that the budget is met.
    var exceedsBudget: Bool { options.budget.isExceeded(byOneHolding: heldByteCount) }
}
