import Bytes
import BytesAsync
import BytesTesting
import Synchronization
import Testing

/// `AsyncBufferPool`: buffers at their offsets, handed to one holder at a time, closing, the extra bytes, and its checks.
@Suite struct AsyncBufferPoolTests {
    @Test func buffersAndExtraBytesAreDistinct() {
        let pool = AsyncBufferPool(count: 3, stride: 100, extraByteCount: 10)
        #expect(pool.storage.byteCount == 310)
        var taken: [Int] = []
        while let index = pool.tryAcquire() {
            taken.append(index)
        }
        // From 0 up at first, then nothing.
        #expect(taken == [0, 1, 2])
        // Each byte says where it is: its buffer and offset.
        func mark(_ index: Int, _ offset: Int) -> UInt8 { UInt8(truncatingIfNeeded: index &* 101 &+ offset) }
        for index in taken {
            // Unsafe: buffer `index`'s bytes, to write. Safe: this test holds every buffer.
            unsafe pool.withOutputRawSpan(index) { output in
                for offset in 0..<100 { output.append(mark(index, offset)) }
            }
        }
        // Unsafe: the extra bytes past the buffers. Safe: the pool allocated 10 bytes there, this test's alone.
        let extra = unsafe pool.extraBytes
        #expect(extra.count == 10 && pool.extraByteCount == 10)
        unsafe extra.initializeMemory(as: UInt8.self, repeating: 0xEE)
        for index in taken {
            let bytes = pool.bytes(index, count: 100)
            #expect((0..<100).allSatisfy { bytes.byte(at: $0) == mark(index, $0) })
            #expect(pool.bytes(index, at: 37, count: 2).byte(at: 1) == mark(index, 38))
            // Unsafe: a held buffer's byte 50, read once. Safe: within it.
            #expect(unsafe pool.pointer(index, at: 50).load(as: UInt8.self) == mark(index, 50))
            // Unsafe: bytes 60..<70 of a held buffer, read once. Safe: within it.
            #expect(unsafe pool.buffer(index, at: 60, count: 10)[3] == mark(index, 63))
            // Unsafe: writes byte 7 of a held buffer. Safe: this test holds it; restored below.
            unsafe pool.withMutableBytes(index, at: 7, count: 1) { $0.storeBytes(of: 0, toByteOffset: 0, as: UInt8.self) }
            #expect(pool.bytes(index, count: 8).byte(at: 7) == 0 && pool.bytes(index, count: 9).byte(at: 8) == mark(index, 8))
            // Unsafe: as above.
            unsafe pool.withMutableBytes(index, at: 7, count: 1) { $0.storeBytes(of: mark(index, 7), toByteOffset: 0, as: UInt8.self) }
        }
        // An empty range at the end is allowed.
        #expect(pool.bytes(2, at: 100, count: 0).byteCount == 0)
        // Last released, first handed out.
        pool.release(0)
        pool.release(2)
        #expect(pool.tryAcquire() == 2)
        #expect(pool.tryAcquire() == 0)
        #expect(pool.bytes(1, count: 100).byte(at: 7) == mark(1, 7))
        // The extra bytes weren't touched by the buffers' writes, nor the buffers by theirs.
        let storage = pool.storage
        #expect(storage.bytes(300..<310).byte(at: 0) == 0xEE && storage.bytes(300..<310).byte(at: 9) == 0xEE)
        #expect(pool.bytes(2, at: 99, count: 1).byte(at: 0) == mark(2, 99))
    }

    @Test func activeBuffersFirst() {
        let pool = AsyncBufferPool(count: 4, stride: 16, active: 2)
        #expect(pool.activeCount == 2)
        #expect(pool.tryAcquire() == 0)
        #expect(pool.tryAcquire() == 1)
        #expect(pool.tryAcquire() == nil)
        pool.activateAll()
        #expect(pool.activeCount == 4)
        #expect(Set([pool.tryAcquire(), pool.tryAcquire()]) == [2, 3])
    }

    /// Many tasks, few buffers: each fills the buffer it holds with its own byte and checks it before releasing, so two
    /// holders of one buffer would show as a changed byte; a lost wakeup hangs the test.
    @Test(.ownThreads(timeLimit: .minutes(1))) func oneHolderAtATime() async {
        let pool = AsyncBufferPool(count: 3, stride: 4_096, waiters: 32)
        let overlaps = Atomic<Int>(0)
        await withTaskGroup(of: Void.self) { group in
            for task in 0..<32 {
                group.addTask {
                    for round in 0..<50 {
                        guard let index = await pool.acquire() else { return }
                        let mark = UInt8(truncatingIfNeeded: task &* 50 &+ round)
                        // Unsafe: the held buffer's bytes, to write. Safe: this task holds `index` until the release
                        // below.
                        unsafe pool.withMutableBytes(index, count: 4_096) { bytes in
                            for offset in 0..<4_096 { bytes.storeBytes(of: mark, toByteOffset: offset, as: UInt8.self) }
                        }
                        let bytes = pool.bytes(index, count: 4_096)
                        if !(0..<4_096).allSatisfy({ bytes.byte(at: $0) == mark }) { overlaps.add(1, ordering: .relaxed) }
                        pool.release(index)
                    }
                }
            }
        }
        #expect(overlaps.load(ordering: .relaxed) == 0)
        #expect(Set((0..<3).compactMap { _ in pool.tryAcquire() }) == [0, 1, 2])
    }

    /// Closing wakes a task waiting for a buffer with `nil`, and later requests get `nil` at once.
    @Test(.ownThreads(timeLimit: .minutes(1))) func closingEndsWaits() async {
        let pool = AsyncBufferPool(count: 1, stride: 8)
        let held = pool.tryAcquire()
        #expect(held == 0)
        async let waited = pool.acquire()
        pool.close()
        #expect(await waited == nil)
        #expect(await pool.acquire() == nil)
        #expect(pool.tryAcquire() == nil)
        pool.release(0)
    }

    /// Every accessor traps outside its buffer, on index 0 too (where the storage's own check wouldn't catch a range
    /// running into the next buffer).
    @Test func rangesOutsideABufferTrap() async {
        await #expect(processExitsWith: .failure) {
            _ = AsyncBufferPool(count: 2, stride: 8).bytes(2, count: 1)
        }
        await #expect(processExitsWith: .failure) {
            _ = AsyncBufferPool(count: 2, stride: 8).bytes(0, at: 4, count: 5)
        }
        await #expect(processExitsWith: .failure) {
            _ = AsyncBufferPool(count: 2, stride: 8).bytes(0, at: -1, count: 1)
        }
        await #expect(processExitsWith: .failure) {
            _ = AsyncBufferPool(count: 2, stride: 8).bytes(0, at: 9, count: 0)
        }
        await #expect(processExitsWith: .failure) {
            // Unsafe: never dereferenced; the call traps first.
            _ = unsafe AsyncBufferPool(count: 2, stride: 8).pointer(0, at: 9)
        }
        await #expect(processExitsWith: .failure) {
            // Unsafe: never dereferenced; the call traps first.
            _ = unsafe AsyncBufferPool(count: 2, stride: 8).buffer(0, at: 4, count: 5)
        }
        await #expect(processExitsWith: .failure) {
            // Unsafe: the call traps before `body` runs.
            unsafe AsyncBufferPool(count: 2, stride: 8).withMutableBytes(0, at: 1, count: 8) { _ in }
        }
        await #expect(processExitsWith: .failure) {
            // Unsafe: the call traps before `body` runs.
            unsafe AsyncBufferPool(count: 2, stride: 8).withOutputRawSpan(-1) { _ in }
        }
        await #expect(processExitsWith: .failure) {
            AsyncBufferPool(count: 2, stride: 8).release(2)
        }
        await #expect(processExitsWith: .failure) {
            _ = AsyncBufferPool(count: -1, stride: 8)
        }
    }
}
