//
//  Monitor.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

/// A lock, and waiting for what it guards to change: `pthread`'s, as Synchronization's `Mutex` has no condition.
@safe
final class Monitor: @unchecked Sendable {
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    private let condition = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
    /// Under the lock.
    private var waitingCount = 0

    init() {
        // Unsafe (all of it here): C's functions on addresses. Safe: both are allocated as long as this lives, made once, and never moved.
        unsafe mutex.initialize(to: pthread_mutex_t())
        unsafe condition.initialize(to: pthread_cond_t())
        let results = unsafe (pthread_mutex_init(mutex, nil), pthread_cond_init(condition, nil))
        precondition(results == (0, 0), "No lock")
    }

    deinit {
        unsafe pthread_cond_destroy(condition)
        unsafe pthread_mutex_destroy(mutex)
        unsafe condition.deallocate()
        unsafe mutex.deallocate()
    }

    func lock() { unsafe pthread_mutex_lock(mutex) }
    func unlock() { unsafe pthread_mutex_unlock(mutex) }

    /// Whether anybody waits. Under the lock, as all below.
    var hasWaiting: Bool { waitingCount > 0 }
    /// Gives the lock up until somebody has changed something, or for no reason: look again.
    func wait() {
        waitingCount += 1
        unsafe pthread_cond_wait(condition, mutex)
        waitingCount -= 1
    }

    func wakeOne() { unsafe pthread_cond_signal(condition) }
    func wakeAll() { unsafe pthread_cond_broadcast(condition) }
}
