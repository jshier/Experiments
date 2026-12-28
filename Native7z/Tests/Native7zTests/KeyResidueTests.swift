import Bytes
import BytesCrypto
import BytesTestSupport
import Foundation
import Native7z
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc

/// glibc's module doesn't show it (`_GNU_SOURCE`).
@_extern(c, "pthread_getattr_np")
private func pthread_getattr_np(_ thread: pthread_t, _ attributes: UnsafeMutablePointer<pthread_attr_t>) -> Int32
#endif

/// What an encrypted folder's keys leave on the stacks of the threads that decode it: nothing. A worker that waits between chunks may go on on another thread,
/// so each stretch has to clear its own.
@Suite struct KeyResidueTests {
    /// Ciphertext, handed on as another coder's output.
    private final class Ciphertext: ByteStream {
        private let bytes: [UInt8]
        private var position = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
            let count = min(bytes.count - position, output.freeCapacity)
            for byte in bytes[position..<(position + count)] {
                output.append(byte)
            }
            position += count
            return count > 0
        }
    }

    /// A thread that runs what it's given, one after the other, and whose stack can be looked at in between.
    private final class Worker: @unchecked Sendable {
        // Unchecked: everything goes back and forth through the semaphores.
        private var work: (() -> Void)?
        private var stack: UnsafeRawBufferPointer?
        private let given = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        private static let stackSize = 1 << 20

        init() {
            let thread = Thread { [self] in
                #if canImport(Darwin)
                let end = pthread_get_stackaddr_np(pthread_self())
                stack = UnsafeRawBufferPointer(start: end - Self.stackSize, count: Self.stackSize)
                #else
                // (All of it, without the guard page: glibc's own part is at its end.)
                var attributes = pthread_attr_t(), start: UnsafeMutableRawPointer?, size = 0
                precondition(pthread_getattr_np(pthread_self(), &attributes) == 0 && pthread_attr_getstack(&attributes, &start, &size) == 0)
                pthread_attr_destroy(&attributes)
                stack = UnsafeRawBufferPointer(start: start, count: size)
                #endif
                while true {
                    given.wait()
                    guard let work else {
                        done.signal()
                        return
                    }
                    Self.inItsOwnFrame(work)
                    self.work = nil
                    done.signal()
                }
            }
            thread.stackSize = Self.stackSize
            thread.start()
        }

        @inline(never) private static func inItsOwnFrame(_ work: () -> Void) { work() }

        func run(_ work: @escaping () -> Void) {
            self.work = work
            given.signal()
            done.wait()
        }

        /// How many of `words` are anywhere on the thread's stack, dead or not.
        func count(of words: Set<UInt64>) -> Int {
            var count = 0
            for offset in stride(from: 0, through: stack!.count - 8, by: 8) where words.contains(stack!.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) {
                count += 1
            }
            return count
        }

        func end() {
            given.signal()
            done.wait()
        }
    }

    /// The words of the round keys a decryptor has, but for any that could be something else.
    private static func words(of key: [UInt8]) -> Set<UInt64> {
        var decryptor = AES.CBCDecryptor(key: key.span.bytes, iv: SIMD16<UInt8>.zero), words: Set<UInt64> = []
        defer { decryptor.wipe() }
        withUnsafeBytes(of: &decryptor) { bytes in
            for offset in stride(from: 0, through: bytes.count - 8, by: 8) where Set(bytes[offset..<(offset + 8)]).count >= 5 {
                words.insert(bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
            }
        }
        return words
    }

    /// One stream begun on one thread, and read on two by turns, its last read ending within a block.
    @Test(.timeLimit(.minutes(1))) func threadsKeepNoKeys() {
        let key = SampleBytes.random(32, seed: 71), ciphertext = SampleBytes.random(40_000, seed: 72)
        let words = Self.words(of: key)
        #expect(words.count >= 20)
        let residue = KeyResidue(), aes = AESStream(residue: residue), stream = FolderStream(stream: aes, residue: residue)
        let workers = [Worker(), Worker()]
        workers[0].run {
            aes.input.reset(upstream: Ciphertext(ciphertext))
            aes.reset(key: key, iv: .zero, size: ciphertext.count - 10, properties: [])
        }
        var counts = [workers[0].count(of: words)], byteCount = 0
        for turn in 1...4 {
            workers[turn % 2].run {
                let storage = RawStorage(byteCount: 10_000)
                do throws(SevenZipError) {
                    // Unsafe: the storage's bytes, written within the call. Safe: they're this call's alone.
                    byteCount += try unsafe storage.withOutputRawSpan(overwriting: 0..<10_000) { output throws(SevenZipError) in
                        try stream.fill(&output)
                        return output.byteCount
                    }
                } catch {
                    Issue.record(error)
                }
            }
            counts.append(workers[turn % 2].count(of: words))
        }
        #expect(byteCount == ciphertext.count - 10)
        #expect(counts == [0, 0, 0, 0, 0])
        #expect(!residue.isThere)
        for worker in workers { worker.end() }
    }
}
