import Bytes
import BytesTestSupport
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The 2026-12-10 additions the archive formats share: RAR5's lenient LEB128, records that stop at an incomplete one,
/// error mapping, and appending variable-length integers to arrays. (`utf8ValidPrefixByteCount` is tested with the
/// UTF-8 validation.)
@Suite struct ArchiveAdditionsTests {
    // MARK: LEB128's truncatingOverflow

    /// unrar's `RawRead::GetV`, transcribed: 7 bits a byte while the shift is below 64, the shifted-out bits lost
    /// (`uint64(byte & 0x7f) << shift` in C); `nil` where unrar runs out (it returns 0 there).
    static func unrarVint(_ bytes: [UInt8]) -> (value: UInt64, byteCount: Int)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var position = 0
        while position < bytes.count, shift < 64 {
            let byte = bytes[position]
            position += 1
            result |= UInt64(byte & 0x7F) &<< shift
            if byte & 0x80 == 0 { return (result, position) }
            shift += 7
        }
        return nil
    }

    /// Every tenth byte, after nine random continuing bytes, under every combination of the two flags: lenient, it
    /// matches unrar's formula for 0x00–0x7F; strict, only 0 and 1 pass (as before); a tenth byte that continues is
    /// invalid in both, with an eleventh byte after it or without.
    @Test func leb128TenthByteUnderEitherSetting() {
        var generator = SplitMix64(seed: 0x2A_2010)
        for trial in 0..<8 {
            let leading = (0..<9).map { _ in UInt8(truncatingIfNeeded: generator.next()) | 0x80 }
            for tenth in 0...255 {
                for eleventh in [nil, 0x00, 0x01] as [UInt8?] {
                    let bytes = leading + [UInt8(tenth)] + (eleventh.map { [$0] } ?? [])
                    for truncating in [false, true] {
                        for minimal in [false, true] {
                            let decoded = LEB128(requiringMinimal: minimal, truncatingOverflow: truncating).decode(bytes.span.bytes, at: 0)
                            let label = "trial \(trial), tenth \(tenth), truncating \(truncating), minimal \(minimal)"
                            if tenth >= 0x80 {
                                // Eleven bytes or more: invalid either way (unrar: 0).
                                #expect(decoded.byteCount == -1, "\(label)")
                                #expect(Self.unrarVint(bytes) == nil)
                                continue
                            }
                            let kept = UInt8(tenth) & 1
                            let valid = (truncating || tenth <= 1) && (!minimal || kept != 0)
                            if valid {
                                let unrar = Self.unrarVint(bytes)
                                #expect(decoded.byteCount == 10 && unrar?.byteCount == 10 && decoded.value == unrar?.value, "\(label)")
                            } else {
                                #expect(decoded.byteCount == -1, "\(label)")
                            }
                        }
                    }
                }
            }
        }
    }

    /// Through a reader: the lenient read consumes all ten bytes, and leaves the cursor where it was when it throws;
    /// a value cut short still waits for more (`insufficientData`), lenient or not.
    @Test func leb128TruncatingReads() throws {
        let bytes: [UInt8] = Array(repeating: 0xFF, count: 9) + [0x7F, 0x2A]
        var reader = AlignedBytesReader(bytes.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(.leb128()) }
        #expect(reader.byteOffset == 0)
        #expect(try reader.read(.leb128(truncatingOverflow: true)) == UInt64.max)
        #expect(try reader.read(.leb128(truncatingOverflow: true)) == 0x2A)
        let cut = Array(bytes[0..<9])
        var short = AlignedBytesReader(cut.span)
        #expect(throws: BytesError.insufficientData) { _ = try short.read(.leb128(truncatingOverflow: true)) }
        // Shorter forms and the encoding's other properties are unchanged.
        #expect(LEB128(truncatingOverflow: true).byteCount(of: .max) == 10)
        #expect(LEB128.leb128(maxByteCount: 4, truncatingOverflow: true).maximumByteCount == 4)
        #expect(LEB128(truncatingOverflow: true) != LEB128())
    }

    // MARK: Records that stop at an incomplete one

    /// Zip extra fields: a 2-byte id and a 2-byte size, little-endian; 9 bytes, then 4.
    static let extra: [UInt8] = [0x55, 0x54, 0x05, 0x00, 0x01, 0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]

    /// Cut at every byte (and with a record that claims more than is there after the cut), the loop stops quietly
    /// with the complete records read and the cursor at the first incomplete one's start.
    @Test func recordsStopAtAnIncompleteRecord() throws {
        let ends = [9, 13] // Where each record ends.
        for length in 0...Self.extra.count {
            for overclaiming in [false, true] {
                // A third record claiming 0x100 bytes, with whatever of its header fits.
                let input = Array(Self.extra[0..<length]) + (overclaiming && length == Self.extra.count ? [0x02, 0x00, 0x00, 0x01, 0xAA] : [])
                var reader = BytesReader(input.span)
                var seen: [UInt16] = []
                try reader.forEachRecord(tag: Byte2.self, length: Byte2.self, .littleEndian, stoppingAtIncompleteRecord: true) {
                    id, _ throws(BytesError) in
                    seen.append(id)
                }
                let complete = ends.filter { $0 <= length }
                #expect(seen == Array([0x5455, 0x0001].prefix(complete.count)), "length \(length)")
                #expect(reader.byteOffset == (complete.last ?? 0), "length \(length)")
                // The throwing default, for contrast: a header that fits with a value that doesn't throws.
                var strict = BytesReader(input.span)
                let headerFits = input.count - (complete.last ?? 0) >= 4
                if headerFits {
                    #expect(throws: BytesError.insufficientData) {
                        try strict.forEachRecord(tag: Byte2.self, length: Byte2.self, .littleEndian) { _, _ throws(BytesError) in }
                    }
                }
            }
        }
    }

    /// The byte-ordered cursors' form, padded values: a record whose padding isn't all there stops it too; a length
    /// that can't fit in an `Int` is still invalid.
    @Test func orderedRecordsStopAtAnIncompleteRecord() throws {
        // A 3-byte value padded to 4, then a 1-byte value padded to 4: cut in its padding (15), and in its header (9).
        let options: [UInt8] = [0x01, 0x00, 0x03, 0x00, 0xA, 0xB, 0xC, 0x00, 0x02, 0x00, 0x01, 0x00, 0xD, 0x00, 0x00, 0x00]
        for length in [options.count, options.count - 1, 9] {
            let input = Array(options[0..<length])
            var reader = LittleEndianBytesReader(input.span)
            var values: [Int] = []
            try reader.forEachRecord(tag: Byte2.self, length: Byte2.self, paddedTo: 4, stoppingAtIncompleteRecord: true) {
                _, value throws(BytesError) in
                values.append(value.remainingByteCount)
            }
            #expect(values == (length == options.count ? [3, 1] : [3]), "length \(length)")
            #expect(reader.byteOffset == (length == options.count ? options.count : 8), "length \(length)")
        }
        let huge: [UInt8] = [0x01, 0x00] + Array(repeating: 0xFF, count: 8)
        var reader = LittleEndianBytesReader(huge.span)
        #expect(throws: BytesError.invalidValue) {
            try reader.forEachRecord(tag: Byte2.self, length: Byte8.self, stoppingAtIncompleteRecord: true) { _, _ throws(BytesError) in }
        }
        #expect(reader.byteOffset == 0)
    }

    // MARK: Error mapping

    enum Inner: Error, Equatable { case bad(Int) }
    enum Outer: Error, Equatable { case wrapped(Inner, at: Int), other }

    /// A parser whose error mapping reads its state while the body mutates its reader (Native7z's `HeaderParser`).
    struct Parser {
        var position = 0

        func malformed(_ error: Inner) -> Outer { .wrapped(error, at: position) }

        mutating func step(failing: Bool) throws(Inner) -> Int {
            position += 1
            if failing { throw .bad(position) }
            return position
        }

        /// A closure calling the method: it reads `self` when it runs, after the body.
        mutating func next(failing: Bool) throws(Outer) -> Int {
            try rethrowing(as: { malformed($0) }) { () throws(Inner) in try step(failing: failing) }
        }

        /// The method itself (`as: malformed`): a struct's method reference captures a copy of `self` where it's
        /// written, before the body runs, so it sees the state from before.
        mutating func nextWithMethodReference(failing: Bool) throws(Outer) -> Int {
            try rethrowing(as: malformed) { () throws(Inner) in try step(failing: failing) }
        }
    }

    struct Token: ~Copyable {
        let value: Int
    }

    @Test func rethrowingMapsErrors() throws {
        var parser = Parser()
        #expect(try parser.next(failing: false) == 1)
        // A closure sees what the body changed before it threw; a method reference, the state before the call.
        #expect(throws: Outer.wrapped(.bad(2), at: 2)) { _ = try parser.next(failing: true) }
        #expect(throws: Outer.wrapped(.bad(3), at: 2)) { _ = try parser.nextWithMethodReference(failing: true) }
        // Typed throughout: the error needs no cast.
        do throws(Outer) {
            _ = try rethrowing(as: { (_: Inner) in Outer.other }) { () throws(Inner) in throw .bad(0) }
        } catch {
            #expect(error == .other)
        }
        // A noncopyable result.
        let token = try rethrowing(as: { (_: Inner) in Outer.other }) { () throws(Inner) in Token(value: 7) }
        #expect(token.value == 7)
    }

    /// `on:` and `from:`: results that borrow from the source (spans, sections), errors mapped, escapable results too.
    @Test func rethrowingWithASource() throws {
        let bytes: [UInt8] = Array(0..<10)
        var reader = AlignedBytesReader(bytes.span.bytes)
        let first = try rethrowing(as: { Outer.wrapped(.bad($0 == .insufficientData ? 1 : 0), at: 0) }, on: &reader) {
            reader throws(BytesError) in try reader.read(byteCount: 4)
        }
        // The span outlives the call, borrowing the reader's bytes; the reader moved past them.
        #expect(first.byteCount == 4 && first.byte(at: 3) == 3 && reader.byteOffset == 4)
        var section = try rethrowing(as: { (_: BytesError) in Outer.other }, on: &reader) { reader throws(BytesError) in
            try reader.readSection(byteCount: 3)
        }
        #expect(try section.read(UInt8.self) == 4 && reader.byteOffset == 7)
        // An escapable result, and the error mapped (nothing consumed by the failed read).
        #expect(try rethrowing(as: { (_: BytesError) in Outer.other }, on: &reader) { reader throws(BytesError) in
            try reader.read(UInt8.self)
        } == 7)
        #expect(throws: Outer.wrapped(.bad(1), at: 0)) {
            _ = try rethrowing(as: { Outer.wrapped(.bad($0 == .insufficientData ? 1 : 0), at: 0) }, on: &reader) {
                reader throws(BytesError) in try reader.read(byteCount: 3)
            }.byteCount
        }
        #expect(reader.byteOffset == 8)

        // `from:`: a value made from a span, borrowing it.
        let tail = try rethrowing(as: { (_: BytesError) in Outer.other }, from: bytes.span.bytes) { span throws(BytesError) in
            var reader = AlignedBytesReader(span)
            try reader.skip(byteCount: 6)
            return reader.remainingBytes
        }
        #expect(tail.byteCount == 4 && tail.byte(at: 0) == 6)
        #expect(throws: Outer.other) {
            _ = try rethrowing(as: { (_: BytesError) in Outer.other }, from: bytes.span.bytes) { span throws(BytesError) in
                try AlignedBytesReader(span, atByteOffset: 11).remainingBytes
            }.byteCount
        }
    }

    @Test func rethrowingAsyncMapsErrors() async throws {
        func work(_ value: Int) async throws(Inner) -> Int {
            await Task.yield()
            if value < 0 { throw .bad(value) }
            return value
        }
        #expect(try await rethrowingAsync(as: { Outer.wrapped($0, at: 0) }) { () async throws(Inner) in try await work(3) } == 3)
        await #expect(throws: Outer.wrapped(.bad(-1), at: 0)) {
            _ = try await rethrowingAsync(as: { Outer.wrapped($0, at: 0) }) { () async throws(Inner) in try await work(-1) }
        }
        // The synchronous form in an asynchronous function.
        #expect(throws: Outer.other) {
            _ = try rethrowing(as: { (_: Inner) in Outer.other }) { () throws(Inner) in throw .bad(1) }
        }
        let token = try await rethrowingAsync(as: { (_: Inner) in Outer.other }) { () async throws(Inner) in Token(value: 9) }
        #expect(token.value == 9)
    }

    // MARK: Appending variable-length integers to arrays

    /// The same bytes as a writer's, for LEB128 and QUIC at every length boundary.
    @Test func appendingEncodedIntegers() throws {
        var values: [UInt64] = [0, 1, 63, 64, 127, 128, 16_383, 16_384, 1 << 30 - 1, 1 << 30, 1 << 62 - 1, 1 << 62, .max]
        values += (1...9).map { (UInt64(1) << UInt64(7 * $0)) - 1 }
        for value in values {
            var appended: [UInt8] = [0xEE]
            appended.append(value, as: .leb128())
            var expected = [UInt8](repeating: 0xEE, count: 11)
            var span = expected.mutableSpan
            var writer = AlignedBytesWriter(&span)
            try writer.skip(byteCount: 1)
            try writer.write(value, as: .leb128())
            let written = writer.byteCount
            #expect(appended == Array(expected[0..<written]), "\(value)")
            if value < 1 << 62 {
                var quic: [UInt8] = []
                quic.append(value, as: .quic)
                var reader = AlignedBytesReader(quic.span)
                #expect(try reader.read(.quic) == value && reader.isAtEnd, "\(value)")
            }
        }
    }

    /// A value the encoding can't store traps (`SIGTRAP`: a precondition, not some other crash).
    @Test func appendingAnUnencodableValueTraps() async {
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            var bytes: [UInt8] = []
            bytes.append(128, as: .leb128(maxByteCount: 1))
        }
    }
}
