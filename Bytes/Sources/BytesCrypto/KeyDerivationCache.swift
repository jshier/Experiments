internal import Dispatch
internal import Synchronization

/// Keys derived from a password, kept by what else they were derived from (a salt, an iteration count): archive
/// formats' key derivations are slow by design (7-Zip's 2^19 SHA-256 rounds, RAR5's PBKDF2), and an archive's files or
/// folders usually share a salt.
///
/// ```swift
/// let cache = KeyDerivationCache<Salt, [UInt8]>(wipe: { secureZero(&$0) })
/// let key = cache.keys(for: salt) { derive(password, salt) }
/// ```
///
/// Each key is derived once: the first caller for an ID derives it (outside the lock) while later callers for the same
/// ID wait for it, rather than each repeat the work (workers starting together: 8 workers took 4.66 s of CPU for one
/// RAR5 key, one 0.53 s); different IDs derive in parallel. At most `capacity` keys are kept, the oldest one ready
/// dropped first (a key being derived is never dropped).
///
/// Keys dropped, and those kept when the cache goes, are wiped with the `wipe` given at `init`, in place: a value's own
/// bytes where the cache keeps them (each key's in memory of its own, never moved), an array's storage when the cache
/// holds the last reference to it. A copy a caller still holds is the caller's (wiping the cache's shared array copies it
/// first: the caller's bytes stay as they were).
///
/// Not inlinable: it's called once per file or folder, beside a derivation of milliseconds.
public final class KeyDerivationCache<ID: Equatable & Sendable, Keys: Sendable>: Sendable {
    /// Keys being derived: callers for them wait on `group`, then look them up again (no copy kept here to wipe).
    private final class Pending: Sendable {
        let group = DispatchGroup()
    }

    /// A key's memory, wiped when the last reference goes: the cache's, or that of a caller just copying it. (In the slots
    /// themselves, a value's bytes were left behind whenever their array grew.)
    private final class Ready: @unchecked Sendable {
        // @unchecked: written in `init`, and in `deinit`, when there's no other reference.
        var keys: Keys
        let wipe: @Sendable (inout Keys) -> Void

        init(_ keys: Keys, wipe: @escaping @Sendable (inout Keys) -> Void) {
            self.keys = keys
            self.wipe = wipe
        }

        deinit { wipe(&keys) }
    }

    /// One key, ready or being derived.
    private struct Slot {
        var id: ID
        /// When it was added: the oldest ready one is dropped first.
        var order: Int
        var ready: Ready?
        var pending: Pending?
    }

    /// What a lookup found.
    private enum Found {
        case ready(Ready)
        case wait(Pending)
        case derive(Pending)
    }

    private struct State {
        var slots: [Slot] = []
        var added = 0
    }

    private let capacity: Int
    private let wipe: @Sendable (inout Keys) -> Void
    private let state = Mutex(State())
    private let derivations = Atomic<Int>(0)

    /// A cache keeping at most `capacity` keys, wiping each it drops with `wipe`.
    ///
    /// - Parameters:
    ///   - capacity: The most keys kept; at least 1.
    ///   - wipe: Clears a key's bytes in place (``secureZero(_:)-([UInt8])``, or zeroing a value's own bytes).
    public init(capacity: Int = 8, wipe: @escaping @Sendable (inout Keys) -> Void) {
        precondition(capacity > 0, "a key cache keeps at least one key")
        self.capacity = capacity
        self.wipe = wipe
    }

    /// How many keys were derived (for tests and measurements): one per ID, unless dropped and needed again.
    public var derivationCount: Int { derivations.load(ordering: .relaxed) }

    /// The keys for `id`: kept, waited for (another caller is deriving them), or derived here by `derive`.
    ///
    /// - Parameters:
    ///   - id: What the keys are derived from besides the password.
    ///   - derive: Derives them; called on this thread, with no lock held. It mustn't ask for the same `id` (it would
    ///     wait for itself); other IDs are fine.
    /// - Returns: The keys.
    public func keys(for id: ID, derive: () -> Keys) -> Keys {
        let found = state.withLock { state -> Found in
            if let index = state.slots.firstIndex(where: { $0.id == id }) {
                if let ready = state.slots[index].ready { return .ready(ready) }
                return .wait(state.slots[index].pending!)
            }
            let pending = Pending()
            pending.group.enter()
            let slot = Slot(id: id, order: state.added, ready: nil, pending: pending)
            state.added += 1
            if state.slots.count >= capacity, let oldest = Self.oldestReady(state.slots) {
                // (Its key's wiped as the last reference goes.)
                state.slots[oldest] = slot
            } else {
                state.slots.append(slot)
            }
            return .derive(pending)
        }
        switch found {
        case let .ready(ready):
            return ready.keys
        case let .wait(pending):
            // Another caller derives them (milliseconds to a second); this one would only repeat the work. Then they're
            // kept (or, dropped already by others' keys, derived again).
            pending.group.wait()
            return keys(for: id, derive: derive)
        case let .derive(pending):
            let derived = derive()
            derivations.add(1, ordering: .relaxed)
            let ready = Ready(derived, wipe: wipe)
            state.withLock { state in
                if let index = state.slots.firstIndex(where: { $0.id == id }) {
                    state.slots[index].ready = ready
                    state.slots[index].pending = nil
                }
            }
            pending.group.leave()
            return derived
        }
    }

    /// The index of the ready slot added first, if any is ready.
    private static func oldestReady(_ slots: [Slot]) -> Int? {
        var oldest: Int?
        for index in 0..<slots.count where slots[index].ready != nil {
            if oldest.map({ slots[index].order < slots[$0].order }) ?? true { oldest = index }
        }
        return oldest
    }
}
