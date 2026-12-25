import BytesSockets
import Darwin
import SwerfCore

/// A worker on the benchmark's own thread, and at the other end of a loopback connection a plain thread, which allocates nothing: every malloc is the
/// worker's.
final class Transfer: @unchecked Sendable {
    enum Kind { case sending, receiving }

    private let kind: Kind, byteCount: Int
    private var plan = TransferPlan()
    /// Kept from run to run, except by a TCP sender, which ends its connection.
    private var own: Int32 = -1, other: Int32 = -1
    private let queue = EventQueue()!
    private let turn = Semaphore(), done = Semaphore()
    /// Set before `turn` says so, and read after it (hence `@unchecked`).
    private var worker: TransferWorker?, control: TransferControl?, counters: StreamCounters?

    init(_ kind: Kind, isDatagrams: Bool, byteCount: Int) {
        self.kind = kind
        self.byteCount = byteCount
        plan.isDatagrams = isDatagrams
        if isDatagrams {
            plan.blockByteCount = 1400
            plan.gathersBlocks = false
        }
        if isDatagrams { (own, other) = Self.datagramPair() }
        precondition(startDetachedThread(quality: QOS_CLASS_USER_INTERACTIVE) { [self] in runOther() })
    }

    /// One transfer, as a test has it: the worker's memory, then its loop.
    func run() {
        if !plan.isDatagrams, kind == .sending || own < 0 {
            if own >= 0 {
                close(own)
                close(other)
            }
            (own, other) = Self.connectedPair()
        }
        let control = TransferControl(waking: queue.waker), counters = StreamCounters()
        let worker = TransferWorker([TransferStream(descriptor: own, counters: counters)], sends: kind == .sending, plan, control)!
        if kind == .sending { control.begin(sending: byteCount / plan.blockByteCount, receiving: nil, afterOmission: false) }
        (self.worker, self.control, self.counters) = (worker, control, counters)
        turn.signal()
        worker.run()
        done.wait()
        precondition(plan.isDatagrams || counters.byteCount == byteCount)
    }

    private func runOther() {
        let room = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16384)
        memset(room, 1, 1 << 20)
        while true {
            turn.wait()
            switch kind {
            case .sending:
                // (Datagrams can get lost: they're read until the time the socket is given is over.)
                var left = byteCount
                while left > 0 {
                    let count = read(other, room, 1 << 20)
                    guard count > 0 else { break }
                    left -= count
                }
            case .receiving:
                var left = byteCount
                while left > 0 {
                    let count = write(other, room, min(left, plan.isDatagrams ? plan.blockByteCount : 1 << 20))
                    if count < 0, errno == ENOBUFS { continue }
                    precondition(count > 0)
                    left -= count
                }
                while !plan.isDatagrams, counters!.byteCount < byteCount { sched_yield() }
                control!.stop()
                worker!.wake()
            }
            done.signal()
        }
    }

    // MARK: Sockets

    private static func connectedPair() -> (Int32, Int32) {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = bound(listener), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        precondition(listen(listener, 1) == 0)
        let client = socket(AF_INET, SOCK_STREAM, 0)
        precondition(withUnsafeBytes(of: &address) { connect(client, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), size) } == 0)
        let server = accept(listener, nil, &size)
        close(listener)
        return (client, server)
    }

    private static func datagramPair() -> (Int32, Int32) {
        let pair = (socket(AF_INET, SOCK_DGRAM, 0), socket(AF_INET, SOCK_DGRAM, 0)), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        var first = bound(pair.0), second = bound(pair.1)
        precondition(withUnsafeBytes(of: &second) { connect(pair.0, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), size) } == 0)
        precondition(withUnsafeBytes(of: &first) { connect(pair.1, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), size) } == 0)
        var buffer: Int32 = 4 << 20, wait = timeval(tv_sec: 0, tv_usec: 2000)
        for descriptor in [pair.0, pair.1] { setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &buffer, 4) }
        setsockopt(pair.1, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        return pair
    }

    /// Gives a socket a port of the loopback's.
    private static func bound(_ descriptor: Int32) -> sockaddr_in {
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        withUnsafeMutableBytes(of: &address) {
            let pointer = $0.baseAddress!.assumingMemoryBound(to: sockaddr.self)
            precondition(bind(descriptor, pointer, size) == 0 && getsockname(descriptor, pointer, &size) == 0)
        }
        return address
    }
}

/// Mach's, without Dispatch.
final class Semaphore: Sendable {
    private let port: semaphore_t

    init() {
        var port = semaphore_t()
        precondition(semaphore_create(mach_task_self_, &port, SYNC_POLICY_FIFO, 0) == KERN_SUCCESS)
        self.port = port
    }

    func signal() { semaphore_signal(port) }
    func wait() { while semaphore_wait(port) == KERN_ABORTED {} }
}
