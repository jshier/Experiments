internal import Darwin

/// A lock that's taken in one function and let go of in another, or only if it's free, which no closure could say: those who use it say what it guards. Everything else has its state in a
/// `Mutex`, where the compiler sees to that.
@safe
final class ThreadLock: @unchecked Sendable {
    // Unsafe: C's structure, which must stay where it is. Safe: allocated here and freed at the end, when no thread can hold it.
    private let state = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)

    init() { unsafe state.initialize(to: os_unfair_lock_s()) }
    deinit { unsafe state.deallocate() }

    func lock() { unsafe os_unfair_lock_lock(state) }
    /// - Returns: `false` if another thread has it.
    func lockIfFree() -> Bool { unsafe os_unfair_lock_trylock(state) }
    func unlock() { unsafe os_unfair_lock_unlock(state) }
}
