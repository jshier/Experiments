import Bytes
import BytesTesting
import BytesTestSupport
import Native7z
import Testing

/// The x86 filters (BCJ, BCJ2), whose opcodes are found 16 bytes at a time, against converters that look at each byte: the
/// BCJ loop as it was before 2026-12-25, and BCJ2's rules written out.
@Suite struct X86FilterTests {
    // MARK: References

    /// `Filter`'s x86 converter as it was, a byte at a time (7-Zip's `Bra86.c`).
    static func scalarX86(_ bytes: inout [UInt8], from start: Int, to end: Int, pc: UInt32, state: inout UInt32) -> Int {
        let size = end - start
        guard size >= 5 else { return 0 }
        func byte(_ offset: Int) -> UInt32 { UInt32(bytes[start + offset]) }
        let allowed = [true, true, true, false, true, false, false, false]
        let bitNumber = [0, 1, 2, 2, 3, 3, 3, 3]
        func isMSByte(_ byte: UInt32) -> Bool { byte == 0 || byte == 0xFF }
        let ip = pc &+ 5
        var position = 0
        var previous = -1
        var mask = state & 7
        let limit = size - 4
        while true {
            while position < limit, byte(position) & 0xFE != 0xE8 {
                position += 1
            }
            if position >= limit { break }
            let distance = position - previous
            if distance > 3 {
                mask = 0
            } else {
                mask = (mask << UInt32(distance - 1)) & 7
                if mask != 0 {
                    let check = byte(position + 4 - bitNumber[Int(mask)])
                    if !allowed[Int(mask)] || isMSByte(check) {
                        previous = position
                        mask = ((mask << 1) & 7) | 1
                        position += 1
                        continue
                    }
                }
            }
            previous = position
            if isMSByte(byte(position + 4)) {
                var source = byte(position + 1) | byte(position + 2) << 8 | byte(position + 3) << 16 | byte(position + 4) << 24
                var destination: UInt32
                while true {
                    destination = source &- (ip &+ UInt32(truncatingIfNeeded: position))
                    if mask == 0 { break }
                    let index = UInt32(bitNumber[Int(mask)] * 8)
                    let check = (destination >> (24 - index)) & 0xFF
                    if !isMSByte(check) { break }
                    source = destination ^ ((1 << (32 - index)) &- 1)
                }
                let top: UInt32 = (destination >> 24) & 1 == 0 ? 0 : 0xFF
                let stored = (destination & 0x00FF_FFFF) | top << 24
                for index in 0..<4 {
                    bytes[start + position + 1 + index] = UInt8(truncatingIfNeeded: stored >> UInt32(8 * index))
                }
                position += 5
            } else {
                mask = ((mask << 1) & 7) | 1
                position += 1
            }
        }
        let distance = position - previous
        state = distance > 3 ? 0 : (mask << UInt32(distance - 1)) & 7
        return position
    }

    /// What BCJ2's decoder gives for its four streams, `size` bytes, a byte at a time.
    static func scalarBCJ2(main: [UInt8], calls: [UInt8], jumps: [UInt8], bits: [UInt8], size: Int) -> [UInt8] {
        var output: [UInt8] = []
        var next = (main: 0, calls: 0, jumps: 0, bits: 5)
        var models = [UInt32](repeating: 1024, count: 258)
        var range: UInt32 = 0xFFFF_FFFF
        var code = bits[1..<5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        var previous: UInt8 = 0
        while output.count < size {
            let byte = main[next.main]
            next.main += 1
            output.append(byte)
            guard byte & 0xFE == 0xE8 || previous == 0x0F && byte & 0xF0 == 0x80 else {
                previous = byte
                continue
            }
            if output.count == size { break }
            let model = byte == 0xE8 ? 2 + Int(previous) : byte == 0xE9 ? 1 : 0
            if range < 1 << 24 {
                range <<= 8
                code = code << 8 | UInt32(bits[next.bits])
                next.bits += 1
            }
            let bound = (range >> 11) * models[model]
            guard code >= bound else {
                range = bound
                models[model] += (2048 - models[model]) >> 5
                previous = byte
                continue
            }
            range -= bound
            code -= bound
            models[model] -= models[model] >> 5
            let absolute: UInt32
            if byte == 0xE8 {
                absolute = calls[next.calls..<(next.calls + 4)].reduce(0) { $0 << 8 | UInt32($1) }
                next.calls += 4
            } else {
                absolute = jumps[next.jumps..<(next.jumps + 4)].reduce(0) { $0 << 8 | UInt32($1) }
                next.jumps += 4
            }
            let relative = absolute &- UInt32(truncatingIfNeeded: output.count + 4)
            for index in 0..<4 where output.count < size {
                output.append(UInt8(truncatingIfNeeded: relative >> UInt32(8 * index)))
            }
            previous = UInt8(truncatingIfNeeded: relative >> 24)
        }
        return output
    }

    // MARK: Inputs

    /// Bytes the filters look at (E8, E9, 0F, 8x, 00, FF), one in `spacing`, among others.
    static func bytes(_ count: Int, spacing: UInt64, _ random: inout SplitMix64) -> [UInt8] {
        let special: [UInt8] = [0xE8, 0xE9, 0x0F, 0x80, 0x8F, 0x00, 0xFF, 0x00, 0xFF, 0xE8, 0x0F, 0xEA]
        return (0..<count).map { _ in
            let value = random.next()
            return value % spacing == 0 ? special[Int(value >> 32) % special.count] : UInt8(truncatingIfNeeded: value >> 40)
        }
    }

    /// `bytes` converted in calls of the sizes `cuts` gives (the rest in one), each starting at what the one before left
    /// unfinished, as the coder does; what each call finished and the state it left compared too.
    static func expectSameX86(_ bytes: [UInt8], startOffset: UInt32 = 0, cuts: [Int] = [], _ label: @autoclosure () -> String, sourceLocation: SourceLocation = #_sourceLocation) {
        var ours = bytes, theirs = bytes
        var filter = Filter(kind: .x86, startOffset: startOffset)
        var state: UInt32 = 0
        var start = 0
        for end in cuts + [bytes.count] {
            let finished = ours.withUnsafeMutableBytes { buffer in
                var span = MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(rebasing: buffer[start..<end]))
                return filter.process(&span)
            }
            let expected = scalarX86(&theirs, from: start, to: end, pc: startOffset &+ UInt32(start), state: &state)
            guard finished == expected, filter.x86State == state, ours == theirs else {
                let first = ours.indices.first { ours[$0] != theirs[$0] }
                Issue.record(
                    "\(label()): \(start)..<\(end) finished \(finished), expected \(expected); state \(filter.x86State), expected \(state); first difference \(String(describing: first))",
                    sourceLocation: sourceLocation
                )
                return
            }
            start += finished
        }
    }

    // MARK: BCJ

    @Test func bcjMatchesTheByteLoop() {
        var random = SplitMix64(seed: 0xE8)
        for count in Array(0...70) + [255, 256, 257, 4_000] {
            for spacing in [1, 2, 5, 40] as [UInt64] {
                let bytes = Self.bytes(count, spacing: spacing, &random)
                Self.expectSameX86(bytes, startOffset: UInt32(truncatingIfNeeded: random.next()), "\(count) bytes, 1 in \(spacing)")
            }
        }
    }

    /// One opcode, and two with 0 through 5 bytes between them, at every offset round two blocks, its address's top byte 00,
    /// FF, or neither, the buffer ending 0 through 20 bytes after it.
    @Test func bcjFindsAnOpcodeAnywhere() {
        for offset in 0..<36 {
            for gap in 0...5 {
                for top in [0x00, 0xFF, 0x12] as [UInt8] {
                    for after in [0, 3, 4, 5, 11, 12, 20] {
                        var bytes = [UInt8](repeating: 0x90, count: offset + 1 + gap + after)
                        bytes[offset] = 0xE8
                        if gap > 0 { bytes[offset + gap] = 0xE9 }
                        for index in [offset + 4, offset + gap + 4] where index < bytes.count && bytes[index] == 0x90 {
                            bytes[index] = top
                        }
                        Self.expectSameX86(bytes, startOffset: 0x1000, "opcode at \(offset), another \(gap) on, top \(top), \(after) after")
                    }
                }
            }
        }
    }

    @Test func bcjAcrossCalls() {
        var random = SplitMix64(seed: 0xE9)
        for spacing in [1, 1, 1, 1, 2, 2, 3, 20] as [UInt64] {
            let bytes = Self.bytes(90, spacing: spacing, &random)
            for cut in 0...bytes.count {
                Self.expectSameX86(bytes, cuts: [cut], "cut at \(cut), 1 in \(spacing)")
            }
            // Trickled in.
            Self.expectSameX86(bytes, cuts: Array(1..<bytes.count), "a byte more a call, 1 in \(spacing)")
        }
    }

    // MARK: BCJ2

    /// Gives `bytes` in pieces of at most `piece`.
    final class Pieces: ByteStream {
        var bytes: ArraySlice<UInt8>
        let piece: Int

        init(_ bytes: [UInt8], piece: Int) {
            self.bytes = bytes[...]
            self.piece = piece
        }

        func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
            guard !bytes.isEmpty else { return false }
            let count = min(piece, output.freeCapacity)
            for byte in bytes.prefix(count) {
                output.append(byte)
            }
            bytes = bytes.dropFirst(count)
            return true
        }
    }

    /// The stream's output for the four inputs, read into spans of `room` bytes, its main input in one piece.
    static func bcj2(main: [UInt8], calls: [UInt8], jumps: [UInt8], bits: [UInt8], size: Int, room: Int, piece: Int) throws -> [UInt8] {
        let stream = BCJ2Stream()
        stream.main.reset(upstream: Pieces(main, piece: piece))
        stream.calls.reset(upstream: Pieces(calls, piece: 1 << 16))
        stream.jumps.reset(upstream: Pieces(jumps, piece: 1 << 16))
        stream.rangeCoder.reset(upstream: Pieces(bits, piece: 1 << 16))
        stream.reset(size: size)
        var output: [UInt8] = []
        var more = true
        while more {
            let part = try [UInt8](unsafeUninitializedCapacity: room) { buffer, count in
                var span = OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(buffer), initializedCount: 0)
                more = try stream.read(into: &span)
                count = span.finalize(for: UnsafeMutableRawBufferPointer(buffer))
            }
            output += part
        }
        return output
    }

    /// Any four streams decode to something, so random ones will do.
    static func expectSameBCJ2(_ main: [UInt8], rooms: [Int], pieces: [Int] = [1 << 16], _ random: inout SplitMix64, _ label: @autoclosure () -> String) throws {
        let targets = (0..<(4 * main.count + 8)).map { _ in UInt8(truncatingIfNeeded: random.next() >> 32) }
        // The code starts high, so the first marker's bit says its target was moved: one that's missed shows.
        let bits = [0, 0xC0] + (0..<(main.count + 8)).map { _ in UInt8(truncatingIfNeeded: random.next() >> 32) }
        let expected = scalarBCJ2(main: main, calls: targets, jumps: targets.reversed(), bits: bits, size: main.count)
        for room in rooms {
            for piece in pieces {
                let output = try bcj2(main: main, calls: targets, jumps: targets.reversed(), bits: bits, size: main.count, room: room, piece: piece)
                #expect(output == expected, "\(label()), \(room) at a time, main in \(piece)s")
            }
        }
    }

    @Test func bcj2MatchesTheByteLoop() throws {
        var random = SplitMix64(seed: 0x0F80)
        for count in Array(1...40) + [255, 1_000] {
            for spacing in [1, 4, 30] as [UInt64] {
                try Self.expectSameBCJ2(Self.bytes(count, spacing: spacing, &random), rooms: [4_096], &random, "\(count) bytes, 1 in \(spacing)")
            }
        }
        // Every room and piece: a call's end between any two bytes, a 0F and its 8x included.
        for spacing in [1, 4, 30] as [UInt64] {
            let bytes = Self.bytes(300, spacing: spacing, &random)
            try Self.expectSameBCJ2(bytes, rooms: Array(1...40), &random, "1 in \(spacing)")
            try Self.expectSameBCJ2(bytes, rooms: [4_096], pieces: Array(1...40), &random, "1 in \(spacing)")
        }
    }

    /// Each kind of marker, and bytes that only look like one, at every offset round two blocks.
    @Test func bcj2FindsAMarkerAnywhere() throws {
        var random = SplitMix64(seed: 0x80)
        for marker in [[0xE8], [0xE9], [0x0F, 0x80], [0x0F, 0x8F], [0x0F, 0x90], [0x0E, 0x80], [0x0F, 0x0F, 0x85], [0x0F, 0xE8, 0x80]] as [[UInt8]] {
            for offset in 0..<36 {
                for after in [0, 1, 15, 16, 20] {
                    let main = [UInt8](repeating: 0x90, count: offset) + marker + [UInt8](repeating: 0x90, count: after)
                    try Self.expectSameBCJ2(main, rooms: [4_096], &random, "\(marker) at \(offset), \(after) after")
                }
            }
        }
    }
}
