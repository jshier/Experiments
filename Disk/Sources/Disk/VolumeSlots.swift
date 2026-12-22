import Dispatch
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Something waiting in a ``VolumeSlots`` queue for a slot: offered one when a holder releases it.
package protocol SlotWaiter: AnyObject, Sendable {
    /// When it started among the pool's users (``VolumeSlots/nextSeniority()``): the lower, the sooner it's offered a
    /// slot, and only an older one is handed a slot early.
    var seniority: UInt64 { get }

    /// Takes the slot offered (and releases it later) or declines it. Called with no lock of the pool's held.
    func slotOffered() -> Bool
}

/// The file system calls in flight on one container, shared by every extraction writing there: a slot for each lane
/// running (``FileSystemLanes``), at most ``width`` at once.
///
/// One extraction's lanes are capped by its own ``ExtractionSettings/fileSystemWidth``, below this pool's width, so an
/// extraction alone runs as it would without the pool. Several on one container share the slots: past APFS's peak of
/// creators, throughput falls (four Xcode archives at once, each with its own lanes, took 1.5–2.5× as long as one after
/// another: Unwrap/RESULTS.md, "many archives at once").
///
/// A pool is per container (APFS transactions and space are a container's; `/` and the Data volume share one) and made
/// on first use (``shared(for:)``). Tests make their own (``ExtractionSettings/volumeSlots``).
///
/// Protocol: an extraction's lock may be held while calling ``acquireOrEnqueue(_:)`` (the pool's lock nests inside
/// it), but the pool never calls a waiter while holding its own lock (``release()`` pops under the lock and offers
/// after). A waiter joins the queue in the same critical section as its failed acquire, and a release frees a slot only
/// when the queue is empty, so no waiter is left queued while a slot is free.
///
/// Older extractions first: waiters are offered slots by seniority (when their lanes were made), and a lane hands its
/// slot over early only to an older extraction, so one started later runs in the slots the earlier ones leave and never
/// slows them.
public final class VolumeSlots: Sendable {
    private struct State: ~Copyable {
        var free: Int
        /// Waiters, the oldest extraction (lowest seniority) first; a few at most (one per extraction on the container).
        var waiters: [(seniority: UInt64, waiter: any SlotWaiter)] = []
        /// Tests waiting for every slot to be free (``idle()``).
        var idleWaiters: [CheckedContinuation<Void, Never>] = []

        mutating func insert(_ waiter: any SlotWaiter) {
            let seniority = waiter.seniority
            let index = waiters.firstIndex { $0.seniority > seniority } ?? waiters.endIndex
            waiters.insert((seniority, waiter), at: index)
        }

        mutating func popFirst() -> any SlotWaiter? {
            waiters.isEmpty ? nil : waiters.removeFirst().waiter
        }

        var oldest: UInt64 { waiters.first?.seniority ?? .max }
    }

    /// The most slots held at once.
    public let width: Int
    private let state: Mutex<State>
    /// The oldest waiter's seniority, `UInt64.max` with none (read without the lock: whether a lane hands its slot over).
    private let oldestWaiting = Atomic<UInt64>(.max)
    /// Time extractions had jobs waiting for a lane (their lanes at their width, or no slot free).
    private let backlog = Mutex(Backlog())
    /// How fast the container takes large writes (``storage``).
    let writeRate: Mutex<WriteRateMeter>
    /// The most slots held at once so far, for tests.
    private let peak = Atomic<Int>(0)

    /// A pool of `width` slots (at least 1).
    public convenience init(width: Int) {
        self.init(width: width, rateWindow: WriteRateMeter.defaultWindow)
    }

    /// A pool taking its container's rate from every `rateWindow` bytes: tests take few.
    package init(width: Int, rateWindow: Int) {
        writeRate = Mutex(WriteRateMeter(window: rateWindow))
        self.width = max(1, width)
        state = Mutex(State(free: self.width))
    }

    /// The width a container's pool gets: the wider of a lone extraction's passes and its lanes plus one, so neither is
    /// narrowed and a younger extraction always has a slot beside one whose lanes are all busy (``DiskDefaults/fileSystemWidth``,
    /// ``DiskDefaults/passWidth``, both from the machine's cores: the M3 Ultra's 5 and 6 make 6; an M1 or M2 Ultra's 4
    /// and 4 make 5, where 4 left a small archive opened beside an Xcode archive without a slot until its writing ended).
    public static var defaultWidth: Int { max(DiskDefaults.fileSystemWidth + 1, DiskDefaults.passWidth) }

    // MARK: Slots

    /// Takes a slot if one is free; otherwise queues `waiter`, which is offered one when it's released.
    package func acquireOrEnqueue(_ waiter: any SlotWaiter) -> Bool {
        let held = state.withLock { state -> Int? in
            if state.free > 0 {
                state.free -= 1
                return width - state.free
            }
            state.insert(waiter)
            oldestWaiting.store(state.oldest, ordering: .relaxed)
            return nil
        }
        guard let held else { return false }
        notePeak(held)
        return true
    }

    /// Queues `waiter` without trying for a slot: only by a holder about to ``release()`` one (which then offers it to
    /// the oldest waiter), so the queue never holds a waiter while a slot is free.
    package func enqueue(_ waiter: any SlotWaiter) {
        state.withLock { state in
            state.insert(waiter)
            oldestWaiting.store(state.oldest, ordering: .relaxed)
        }
    }

    /// Gives a slot back: to the oldest waiting extraction that takes it, or to the free count when none is queued.
    package func release() {
        while true {
            let (next, idle) = state.withLock { state -> (any SlotWaiter?, [CheckedContinuation<Void, Never>]) in
                guard let waiter = state.popFirst() else {
                    precondition(state.free < width, "a file system slot released twice")
                    state.free += 1
                    // Empty only when a test waits (the check is the rare path's).
                    guard state.free == width, !state.idleWaiters.isEmpty else { return (nil, []) }
                    defer { state.idleWaiters = [] }
                    return (nil, state.idleWaiters)
                }
                oldestWaiting.store(state.oldest, ordering: .relaxed)
                return (waiter, [])
            }
            for continuation in idle {
                continuation.resume()
            }
            // Offered outside the pool's lock (the waiter takes its own).
            guard let next else { return }
            if next.slotOffered() { return }
        }
    }

    /// Returns once every slot is free: a lane resumes its last job's writer before it gives its slot back, so an
    /// extraction can end with its last lanes still ending.
    package func idle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let isIdle = state.withLock { state -> Bool in
                guard state.free < width else { return true }
                state.idleWaiters.append(continuation)
                return false
            }
            if isIdle { continuation.resume() }
        }
    }

    /// Whether anything waits for a slot.
    package var hasWaiters: Bool { oldestWaiting.load(ordering: .relaxed) != .max }

    /// Whether an extraction older than `seniority` waits: a lane of a younger one that has run its share hands its slot
    /// over. A younger one never takes an older one's slots (an expansion opened later doesn't slow one running), only
    /// those it leaves.
    package func hasWaiter(olderThan seniority: UInt64) -> Bool {
        oldestWaiting.load(ordering: .relaxed) < seniority
    }

    private static let seniorities = Atomic<UInt64>(0)

    /// The next seniority, increasing across the process: an extraction's lanes take one when made.
    package static func nextSeniority() -> UInt64 {
        seniorities.add(1, ordering: .relaxed).newValue
    }

    /// Notes the slots held, for ``peakHeld``.
    private func notePeak(_ held: Int) {
        var current = peak.load(ordering: .relaxed)
        while held > current {
            let (exchanged, original) = peak.compareExchange(expected: current, desired: held, ordering: .relaxed)
            if exchanged { break }
            current = original
        }
    }

    private let handedOver = Atomic<Int>(0)

    /// Notes that a lane with jobs of its own left gives its slot to an older extraction, for ``handOvers``.
    func noteHandOver() { handedOver.add(1, ordering: .relaxed) }

    /// Times a lane did that since the pool was made (``FileSystemLanes``).
    package var handOvers: Int { handedOver.load(ordering: .relaxed) }

    /// The most slots held at once since the pool was made.
    package var peakHeld: Int { peak.load(ordering: .relaxed) }

    /// Slots held now.
    package var held: Int { width - state.withLock { $0.free } }

    // MARK: Saturation

    /// Extractions' time with jobs waiting for a lane, summed: the ended backlogs' lengths, and the running ones'
    /// (`count` running, their starts summed in `starts`).
    private struct Backlog {
        var count = 0
        var starts: UInt64 = 0
        var ended: UInt64 = 0
    }

    /// An extraction's jobs began waiting for a lane: returns when, for ``backlogEnded(startedAt:)``.
    package func backlogBegan() -> UInt64 {
        // The clock is read under the lock in all three: read before it, a later begin could be summed ahead of an
        // earlier read, and the total wrap.
        backlog.withLock { backlog in
            let now = DispatchTime.now().uptimeNanoseconds
            backlog.count += 1
            backlog.starts &+= now
            return now
        }
    }

    /// An extraction's queue emptied, its backlog having begun at `start`.
    package func backlogEnded(startedAt start: UInt64) {
        backlog.withLock { backlog in
            let now = DispatchTime.now().uptimeNanoseconds
            backlog.count -= 1
            backlog.starts &-= start
            backlog.ended &+= now &- start
        }
    }

    /// Extractions' time with jobs waiting for a lane on this container, summed over them since the pool was made
    /// (running backlogs counted to now). Sampled twice, its growth over the time between is the container's
    /// saturation: near 0 while the lanes keep up (a lone writer's jobs, a few large files), 1 or more while file
    /// creation is all the container takes (an Xcode archive's 167 K items keep its lanes' queue full).
    public func backlogTime() -> Duration {
        let nanoseconds = backlog.withLock { backlog in
            let now = DispatchTime.now().uptimeNanoseconds
            return backlog.ended &+ UInt64(backlog.count) &* now &- backlog.starts
        }
        return .nanoseconds(Int64(clamping: nanoseconds))
    }

    // MARK: Containers

    /// Pools by container key, and the same pools by volume (its file system id): an extraction finds its pool from one
    /// `fstatfs` and a lookup by integer; a container's key (a string) is made once per volume, from the same answer.
    private struct Pools {
        var byVolume: [UInt64: VolumeSlots] = [:]
        var byContainer: [String: VolumeSlots] = [:]
    }

    private static let pools = Mutex(Pools())

    /// The pool of the container holding the directory open at `descriptor` (made on first use, kept).
    package static func shared(for descriptor: Int32) -> VolumeSlots {
        let info = volumeInfo(of: descriptor)
        let volume = info.map(volumeID)
        if let volume, let pool = pools.withLock({ $0.byVolume[volume] }) { return pool }
        // The rare path: once per volume.
        let key = info.map(containerKey) ?? "unknown"
        return pools.withLock { pools in
            let pool = pools.byContainer[key] ?? VolumeSlots(width: defaultWidth)
            pools.byContainer[key] = pool
            if let volume { pools.byVolume[volume] = pool }
            return pool
        }
    }

    /// The pool of the container holding the directory at `path`, or `nil` when it can't be opened.
    public static func shared(forDirectoryAt path: FilePath) -> VolumeSlots? {
        // Unsafe: a C string of the path to `open`. Safe: valid during the call.
        let descriptor = unsafe path.withPlatformString { unsafe Sys.openat(AT_FDCWD, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard descriptor >= 0 else { return nil }
        defer { Sys.close(descriptor) }
        return shared(for: descriptor)
    }

    #if canImport(Darwin)
    private typealias VolumeInfo = statfs
    #else
    private typealias VolumeInfo = stat
    #endif

    /// What identifies the volume: `fstatfs`'s answer, or `fstat`'s where there are no file system ids.
    private static func volumeInfo(of descriptor: Int32) -> VolumeInfo? {
        var info = VolumeInfo()
        // Unsafe: the call writes `info`. Safe: a local of the type it writes.
        #if canImport(Darwin)
        return unsafe fstatfs(descriptor, &info) == 0 ? info : nil
        #else
        return unsafe fstat(descriptor, &info) == 0 ? info : nil
        #endif
    }

    /// The volume's identity: its file system id, or its device where there's none.
    private static func volumeID(_ info: VolumeInfo) -> UInt64 {
        #if canImport(Darwin)
        UInt64(UInt32(bitPattern: info.f_fsid.val.0)) << 32 | UInt64(UInt32(bitPattern: info.f_fsid.val.1))
        #else
        UInt64(info.st_dev)
        #endif
    }

    /// A key equal for every volume of one container: an APFS volume's device `/dev/diskNsM…` names its container
    /// `diskN`; other file systems are keyed by their file system id.
    private static func containerKey(_ info: VolumeInfo) -> String {
        #if canImport(Darwin)
        var info = info
        // The device's name, a NUL-terminated C string in the fixed-size field `fstatfs` filled.
        let device = withUnsafeBytes(of: &info.f_mntfromname) { raw in
            unsafe String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return containerKey(device: device, fileSystemID: (info.f_fsid.val.0, info.f_fsid.val.1))
        #else
        return "dev:\(info.st_dev)"
        #endif
    }

    /// `/dev/disk3s5` and `/dev/disk3s1s1` → `disk3`; anything else → its file system id.
    package static func containerKey(device: String, fileSystemID: (Int32, Int32)) -> String {
        let prefix = "/dev/disk"
        if device.utf8.starts(with: prefix.utf8) {
            let digits = device.utf8.dropFirst(prefix.utf8.count).prefix { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
            if !digits.isEmpty { return "disk" + String(decoding: digits, as: UTF8.self) }
        }
        return "fsid:\(fileSystemID.0):\(fileSystemID.1)"
    }
}
