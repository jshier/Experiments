import BytesCrypto
import Dispatch
import Foundation
import Synchronization
import Testing

@Suite struct KeyDerivationCacheTests {
    /// What a wipe saw: the key's storage before and after (the same: wiped in place, not a copy), and its bytes after.
    struct Wiped: Equatable {
        var before: UInt
        var after: UInt
        var cleared: Bool
    }

    /// Values the cache's closures and the test's threads share.
    final class Shared<Value: Sendable>: Sendable {
        let value: Mutex<Value>
        init(_ value: Value) { self.value = Mutex(value) }
        var current: Value { value.withLock { $0 } }
        func update(_ body: (inout Value) -> Void) { value.withLock { body(&$0) } }
    }

    /// A cache of 32-byte array keys whose wipes are recorded in `wiped`.
    static func cache(capacity: Int = 8, _ wiped: Shared<[Wiped]>) -> KeyDerivationCache<Int, [UInt8]> {
        KeyDerivationCache(capacity: capacity) { (keys: inout [UInt8]) in
            let before = address(keys)
            secureZero(&keys)
            let record = Wiped(before: before, after: address(keys), cleared: keys.allSatisfy { $0 == 0 })
            wiped.update { $0.append(record) }
        }
    }

    static func address(_ keys: [UInt8]) -> UInt {
        keys.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
    }

    static func key(_ id: Int) -> [UInt8] { [UInt8](repeating: UInt8(id), count: 32) }

    /// Callers asking for one ID at once derive it once: the first derives (holding on until all 8 have asked: without
    /// the waiting, each would derive), the others wait and get the same keys. On threads of their own (they block).
    @Test(.timeLimit(.minutes(1))) func concurrentCallersDeriveOnce() {
        let cache = Self.cache(Shared([]))
        let callers = 8
        let arrived = Shared(0)
        let results = Shared<[[UInt8]]>([])
        let done = DispatchGroup()
        for _ in 0..<callers {
            done.enter()
            Thread {
                arrived.update { $0 += 1 }
                let keys = cache.keys(for: 7) {
                    while arrived.current < callers {
                        sched_yield()
                    }
                    return Self.key(7)
                }
                results.update { $0.append(keys) }
                done.leave()
            }.start()
        }
        done.wait()
        #expect(cache.derivationCount == 1)
        #expect(results.current == [[UInt8]](repeating: Self.key(7), count: callers))
    }

    /// A derivation can ask for another ID (no lock is held while it runs), and a key being derived is never dropped:
    /// with room for one, both are kept.
    @Test func derivationsNestAndPendingKeysStay() {
        let wiped = Shared<[Wiped]>([])
        let cache = Self.cache(capacity: 1, wiped)
        let outer = cache.keys(for: 1) {
            #expect(cache.keys(for: 2) { Self.key(2) } == Self.key(2))
            return Self.key(1)
        }
        #expect(outer == Self.key(1))
        #expect(cache.derivationCount == 2)
        #expect(wiped.current.isEmpty)
        // Both kept: neither derived again.
        #expect(cache.keys(for: 1) { Self.key(0) } == Self.key(1))
        #expect(cache.keys(for: 2) { Self.key(0) } == Self.key(2))
        #expect(cache.derivationCount == 2)
    }

    /// At capacity, the oldest ready key is dropped and wiped in place (its own storage, not a copy); one needed again is
    /// derived again. The keys kept are wiped when the cache goes.
    @Test func dropsOldestAndWipesInPlace() {
        let wiped = Shared<[Wiped]>([])
        var addresses: [UInt] = []
        do {
            let cache = Self.cache(capacity: 2, wiped)
            for id in 1...3 {
                addresses.append(Self.address(cache.keys(for: id) { Self.key(id) }))
            }
            #expect(cache.derivationCount == 3)
            // 1 went: its storage, cleared.
            #expect(wiped.current == [Wiped(before: addresses[0], after: addresses[0], cleared: true)])
            // 2 and 3 kept; 1 again drops 2.
            #expect(cache.keys(for: 3) { Self.key(0) } == Self.key(3))
            addresses.append(Self.address(cache.keys(for: 1) { Self.key(1) }))
            #expect(cache.derivationCount == 4)
            #expect(wiped.current.count == 2 && wiped.current[1] == Wiped(before: addresses[1], after: addresses[1], cleared: true))
        }
        // The cache gone: 3 and the second 1, in place.
        let last = Array(wiped.current.dropFirst(2))
        #expect(Set(last.map(\.before)) == [addresses[2], addresses[3]])
        #expect(last.allSatisfy { $0.before == $0.after && $0.cleared })
    }
}
