import Bytes
import Dispatch
import Testing

/// Copies into spans and output spans, output spans over arrays, and `ByteBuffer`.
@Suite struct BufferTests {
    /// Memory that's malloc's counts whole. A large buffer's counts as far as it was used, by pages.
    @Test func heldByteCount() {
        var small = ByteBuffer(capacity: 256 << 10), large = ByteBuffer(capacity: 1 << 20)
        #expect(ByteBuffer(capacity: 0).heldByteCount == 0 && small.heldByteCount == 256 << 10 && large.heldByteCount == 0)
        small.append(copying: ([1] as [UInt8]).span.bytes)
        large.append(copying: ([1] as [UInt8]).span.bytes)
        #expect(small.heldByteCount == 256 << 10 && large.heldByteCount > 0 && large.heldByteCount <= 64 << 10)
        large.append(copying: [UInt8](repeating: 2, count: 500_000).span.bytes)
        large.removeAll()
        #expect((500_001...500_000 + 64 << 10).contains(large.heldByteCount) && large.heldByteCount.isMultiple(of: 4 << 10))
    }

    /// Every length the inline copies distinguish (0, 1–3, 4–7, 8–16, 17–32, 33–64) and the `memmove` path.
    static let lengths = [0, 1, 2, 3, 4, 7, 8, 15, 16, 17, 31, 32, 33, 47, 63, 64, 65, 200, 4_096]

    static func pattern(_ count: Int, seed: UInt8 = 1) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ Int(seed)) }
    }

    @Test(arguments: lengths)
    func copyBytesFromASpan(count: Int) {
        let source = Self.pattern(count)
        for offset in [0, 1, 5] {
            var buffer = [UInt8](repeating: 0xEE, count: count + offset + 3)
            var span = buffer.mutableSpan
            span.copyBytes(from: source.span.bytes, toByteOffset: offset)
            _ = consume span
            // Exactly `source` at `offset`; nothing before or after touched.
            #expect(Array(buffer[..<offset]) == [UInt8](repeating: 0xEE, count: offset))
            #expect(Array(buffer[offset..<(offset + count)]) == source)
            #expect(Array(buffer[(offset + count)...]) == [0xEE, 0xEE, 0xEE])
        }
    }

    @Test func copyBytesFromASpanIntoARawSpan() {
        var buffer = [UInt8](repeating: 0, count: 8)
        var span = buffer.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        // (Typed: an untyped literal is an `[Int]`, whose `span.bytes` is 24 bytes.)
        raw.copyBytes(from: ([1, 2, 3] as [UInt8]).span.bytes, toByteOffset: 5) // Fills to the end exactly.
        _ = consume raw
        _ = consume span
        #expect(buffer == [0, 0, 0, 0, 0, 1, 2, 3])
    }

    @Test(arguments: [(0..<10, 0), (6..<16, 0), (0..<10, 6), (3..<13, 2), (2..<12, 5), (4..<4, 0), (0..<16, 0)])
    func copyBytesWithinOverlapping(range: Range<Int>, offset: Int) {
        let original = Self.pattern(16)
        var buffer = original
        var span = buffer.mutableSpan
        span.copyBytes(within: range, toByteOffset: offset)
        _ = consume span
        var expected = original
        expected.replaceSubrange(offset..<(offset + range.count), with: original[range])
        #expect(buffer == expected)
    }

    @Test(arguments: lengths)
    func appendCopyingToAnOutputSpan(count: Int) {
        let source = Self.pattern(count)
        let prefix: [UInt8] = [9, 9]
        let bytes = [UInt8](capacity: count + 2) { (output: inout OutputSpan<UInt8>) in
            output.withBytesWriter { writer in try! writer.write(prefix.span) }
        }
        var result = bytes
        result.append(addingCapacity: count) { (output: inout OutputSpan<UInt8>) in
            // Unsafe: the test's way to reach an `OutputRawSpan`: one over the array's new capacity.
            unsafe output.withUnsafeMutableBufferPointer { buffer, initializedCount in
                let region = UnsafeMutableRawBufferPointer(buffer)
                var raw = unsafe OutputRawSpan(buffer: region, initializedCount: initializedCount)
                raw.append(copying: source.span)
                initializedCount = unsafe raw.finalize(for: region)
            }
        }
        #expect(result == prefix + source)
    }

    @Test func withFreeCapacityCountsOnlyWhatIsReported() {
        var buffer = [UInt8](repeating: 0, count: 16)
        let (produced, result) = buffer.withOutputRawSpan { output in
            output.append(1)
            let result = output.withFreeCapacity { span, written in
                #expect(span.byteCount == 15)
                span.copyBytes(from: ([2, 3, 4, 5] as [UInt8]).span.bytes, toByteOffset: 0)
                written = 3 // The fourth byte isn't kept.
                return "done"
            }
            // A sized span: exactly 2 bytes, both kept.
            output.withFreeCapacity(byteCount: 2) { span, written in
                #expect(span.byteCount == 2)
                span.copyBytes(from: ([7, 8] as [UInt8]).span.bytes, toByteOffset: 0)
                written = 2
            }
            return (output.byteCount, result)
        }
        #expect(result == "done")
        #expect(produced == 6)
        #expect(Array(buffer[..<6]) == [1, 2, 3, 4, 7, 8])
    }

    /// Byte groups of every storage shape appended as exactly their bytes: 3-, 6-, and 15-byte groups are stored
    /// wider than they are.
    @Test func outputSpanAppendsByteGroups() {
        var buffer = [UInt8](repeating: 0, count: 64)
        let produced = buffer.withOutputRawSpan { output in
            output.append(Byte2(ascii: "\r\n"))
            output.append(Byte3(ascii: ", i"))
            output.append(Byte4(ascii: "W/\"x"))
            output.append(Byte6(ascii: "bytes "))
            output.append(Byte8(ascii: "HTTP/1.1"))
            output.append(Byte15(ascii: "0123456789abcde"))
            output.append(Byte16(ascii: "fghijklmnopqrstu"))
            return output.byteCount
        }
        let expected = Array("\r\n, iW/\"xbytes HTTP/1.10123456789abcdefghijklmnopqrstu".utf8)
        #expect(produced == expected.count)
        #expect(Array(buffer[..<produced]) == expected)
    }

    @Test func withFreeCapacityAppendsNothingWhenItThrows() {
        var buffer = [UInt8](repeating: 0, count: 8)
        let produced = buffer.withOutputRawSpan { output in
            #expect(throws: BytesError.invalidValue) {
                try output.withFreeCapacity { span, written throws(BytesError) in
                    span.copyBytes(from: ([1, 2] as [UInt8]).span.bytes, toByteOffset: 0)
                    written = 2
                    throw .invalidValue
                }
            }
            return output.byteCount
        }
        #expect(produced == 0)
    }

    @Test func outputSpanOverAnArrayFromAnOffset() throws {
        var buffer: [UInt8] = [1, 2, 3, 0, 0, 0, 0]
        let produced = try buffer.withOutputRawSpan(overwritingFrom: 3) { output throws(BytesError) in
            try output.withBytesWriter { writer throws(BytesError) in try writer.write(0xA0_B0 as Byte2) }
            return output.byteCount
        }
        #expect(produced == 2)
        #expect(buffer == [1, 2, 3, 0xA0, 0xB0, 0, 0]) // The count doesn't change.
    }

    @Test func outputSpanOverAnArrayKeepsTheErrorType() {
        var buffer = [UInt8](repeating: 0, count: 2)
        // The typed error arrives as itself (through the array's `withUnsafeMutableBytes`, Swift 6.4.2 delivered
        // garbage, swiftlang/swift#90291).
        #expect(throws: BytesError.insufficientCapacity) {
            try buffer.withOutputRawSpan { output throws(BytesError) in
                try output.withBytesWriter { writer throws(BytesError) in try writer.write(0x01_02_03 as Byte3) }
            }
        }
    }

    @Test func outputSpanOverAnArrayKeepsWhatWasWrittenBeforeAnError() {
        var buffer = [UInt8](repeating: 0, count: 4)
        #expect(throws: BytesError.mismatch) {
            try buffer.withOutputRawSpan(overwritingFrom: 1) { output throws(BytesError) in
                output.append(copying: ([7, 8] as [UInt8]).span)
                throw .mismatch
            }
        }
        #expect(buffer == [0, 7, 8, 0])
    }

    /// What 8 bytes of 0xEE are after `body`.
    private static func bytes(after body: (UnsafeMutableRawBufferPointer) -> Void) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xEE, count: 8)
        // Unsafe: the array's memory as a buffer pointer. Safe: used only within the closure.
        bytes.withUnsafeMutableBytes { unsafe body($0) }
        return bytes
    }

    @Test func outputSpanOverABufferPointer() {
        // Unsafe, here and in the tests below: writes the helper's buffer. Safe: the closure's alone while it runs.
        let bytes = unsafe Self.bytes { buffer in
            let (count, room) = unsafe buffer.withOutputRawSpan { output in
                let room = output.freeCapacity
                output.append(copying: ([1, 2, 3] as [UInt8]).span)
                return room
            }
            #expect(count == 3)
            #expect(room == 8)
        }
        #expect(bytes == [1, 2, 3, 0xEE, 0xEE, 0xEE, 0xEE, 0xEE])
    }

    @Test func outputSpanOverABufferPointerAfterInitializedBytes() {
        let bytes = unsafe Self.bytes { buffer in
            let (count, before) = unsafe buffer.withOutputRawSpan(initializedCount: 6) { output in
                let before = output.byteCount
                output.append(copying: ([1, 2] as [UInt8]).span)
                return before
            }
            #expect(count == 8)
            #expect(before == 6)
            // Full from the start: no room, and everything counted.
            let full = unsafe buffer.withOutputRawSpan(initializedCount: 8) { $0.freeCapacity }
            #expect(full == (8, 0))
        }
        #expect(bytes == [0xEE, 0xEE, 0xEE, 0xEE, 0xEE, 0xEE, 1, 2])
    }

    @Test func outputSpanOverAnEmptyBufferPointer() {
        // Unsafe: a buffer with no memory. Safe: nothing is read or written.
        let empty = unsafe UnsafeMutableRawBufferPointer(start: nil, count: 0)
        let result = unsafe empty.withOutputRawSpan { $0.freeCapacity }
        #expect(result == (0, 0))
    }

    @Test func outputSpanOverABufferPointerWhenItsBodyThrows() {
        let bytes = unsafe Self.bytes { buffer in
            var written = 0
            // The error keeps its type; what was appended before it stays, and `body` can say how much that was.
            do throws(BytesError) {
                _ = try unsafe buffer.withOutputRawSpan { output throws(BytesError) in
                    output.append(copying: ([1, 2, 3] as [UInt8]).span)
                    written = output.byteCount
                    throw .mismatch
                }
                Issue.record("nothing thrown")
            } catch {
                #expect(error == .mismatch)
            }
            #expect(written == 3)
            // The memory takes another span at once.
            let count = unsafe buffer.withOutputRawSpan { $0.append(9) }.count
            #expect(count == 1)
        }
        #expect(bytes == [9, 2, 3, 0xEE, 0xEE, 0xEE, 0xEE, 0xEE])
    }

    // MARK: - ByteBuffer

    @Test func byteBufferFillsAndDrains() {
        var buffer = ByteBuffer(capacity: 8)
        #expect(buffer.isEmpty && !buffer.isFull && buffer.freeCapacity == 8)
        let added = buffer.fill { output in
            output.append(copying: [1, 2, 3, 4, 5].span)
            return output.byteCount
        }
        #expect(added == 5)
        #expect([UInt8](copying: buffer.unread) == [1, 2, 3, 4, 5])
        buffer.consume(2)
        #expect([UInt8](copying: buffer.unread) == [3, 4, 5] && buffer.unreadByteCount == 3)
        #expect(buffer.freeCapacity == 3)
        buffer.consume(3)
        // Empty: the next fill starts at the front again.
        #expect(buffer.isEmpty && buffer.freeCapacity == 8)
    }

    @Test func byteBufferCompactsBelowItsThreshold() {
        var buffer = ByteBuffer(capacity: 8) // Compacts when fewer than 4 bytes are free at the end.
        buffer.fill { output in output.append(copying: [1, 2, 3, 4, 5, 6].span) }
        buffer.consume(4)
        #expect(buffer.freeCapacity == 2)
        // 2 free at the end, under the threshold: the unread [5, 6] move to the front first.
        buffer.fill { output in
            #expect(output.freeCapacity == 6)
            output.append(copying: [7, 8, 9].span)
        }
        #expect([UInt8](copying: buffer.unread) == [5, 6, 7, 8, 9])

        var lazy = ByteBuffer(capacity: 8, compactingBelow: 1)
        lazy.fill { output in output.append(copying: [1, 2, 3, 4, 5, 6].span) }
        lazy.consume(4)
        // 2 free at the end, not under this buffer's threshold: no move, a smaller fill.
        lazy.fill { output in #expect(output.freeCapacity == 2) }
        // (`#expect` can't take a call on a `~Copyable` value as its whole condition.)
        let moved = lazy.compact()
        let movedAgain = lazy.compact() // Already at the front.
        #expect(moved && !movedAgain)
        #expect([UInt8](copying: lazy.unread) == [5, 6] && lazy.freeCapacity == 6)
    }

    @Test func byteBufferWhenFull() {
        var buffer = ByteBuffer(capacity: 4)
        buffer.fill { output in output.append(copying: [1, 2, 3, 4].span) }
        let full = buffer.isFull
        #expect(full)
        buffer.fill { output in #expect(output.freeCapacity == 0) }
        buffer.consume(1)
        #expect(!buffer.isFull && buffer.freeCapacity == 0) // Room only after compacting.
        buffer.removeAll()
        #expect(buffer.isEmpty && buffer.freeCapacity == 4)
    }

    @Test func byteBufferKeepsWhatAThrowingFillAppended() {
        var buffer = ByteBuffer(capacity: 8)
        #expect(throws: BytesError.invalidValue) {
            try buffer.fill { output throws(BytesError) in
                output.append(copying: [1, 2].span)
                throw .invalidValue
            }
        }
        #expect([UInt8](copying: buffer.unread) == [1, 2])
    }

    /// Lanes on other threads read and rewrite their own quarters of a mutable span in place, and the lending call
    /// returns its body's result.
    @Test func lentMutableSpanIsReadAndWrittenInPlace() {
        let source = Self.pattern(4_096)
        var buffer = source
        var span = buffer.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        // Unsafe: the span's memory as a pointer, on four threads. Safe: each lane touches only its own 1,024 bytes,
        // and `concurrentPerform` returns before the lending call does.
        let lent = unsafe raw.withLentBytes { bytes in
            DispatchQueue.concurrentPerform(iterations: 4) { lane in
                let quarter = unsafe UnsafeMutableRawBufferPointer(rebasing: bytes.buffer[(lane * 1_024)..<((lane + 1) * 1_024)])
                for index in quarter.indices {
                    unsafe quarter[index] = unsafe quarter[index] &* 3 &+ UInt8(lane)
                }
            }
            return unsafe bytes.buffer.count
        }
        _ = consume raw
        _ = consume span
        #expect(lent == 4_096)
        #expect(buffer == source.indices.map { source[$0] &* 3 &+ UInt8($0 / 1_024) })
    }

    @Test func lentMutableSpanPassesOnItsBodysError() {
        var buffer = [UInt8](repeating: 0, count: 4)
        var span = buffer.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        #expect(throws: BytesError.invalidValue) {
            // Unsafe: a store through the lent pointer. Safe: index 0 of 4 bytes, on this thread, during the call.
            try unsafe raw.withLentBytes { bytes throws(BytesError) in
                unsafe bytes.buffer[0] = 7
                throw .invalidValue
            }
        }
        _ = consume raw
        _ = consume span
        #expect(buffer == [7, 0, 0, 0])
    }
}
