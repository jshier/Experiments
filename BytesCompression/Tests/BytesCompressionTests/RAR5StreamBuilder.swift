import Bytes
import BytesCompression
import BytesTestSupport
import Testing

/// Hand-made RAR5 compressed streams (no archive around them): tables, literals, matches, and filters written
/// symbol by symbol, for the cases encoders never write. Expected outputs come from unrar 7.3.2 (`unrar p -mt1`).
struct RAR5StreamBuilder {
    /// Code lengths: main, distance, align, length.
    struct Tables {
        var main = [UInt8](repeating: 9, count: 306)
        var distance: [UInt8]
        var align = [UInt8](repeating: 4, count: 16)
        var length = [UInt8](repeating: 6, count: 44)

        init(extended: Bool = false) {
            distance = [UInt8](repeating: extended ? 7 : 6, count: extended ? 80 : 64)
        }

        var all: [UInt8] { main + distance + align + length }
    }

    /// Bits, most significant first: the whole bytes, then the last partial one's bits (zeros after them).
    var bytes: [UInt8] { pendingCount == 0 ? whole : whole + [UInt8(truncatingIfNeeded: pending << UInt64(8 - pendingCount))] }
    private(set) var bitLength = 0
    private var whole: [UInt8] = []
    /// The last `pendingCount` bits written (fewer than 8), right-aligned.
    private var pending: UInt64 = 0
    private var pendingCount = 0
    private let mainCodes: [(code: UInt64, length: Int)]
    private let distanceCodes: [(code: UInt64, length: Int)]
    private let alignCodes: [(code: UInt64, length: Int)]
    private let lengthCodes: [(code: UInt64, length: Int)]
    private let tables: Tables

    init(tables: Tables = Tables()) {
        self.tables = tables
        mainCodes = Self.canonical(tables.main)
        distanceCodes = Self.canonical(tables.distance)
        alignCodes = Self.canonical(tables.align)
        lengthCodes = Self.canonical(tables.length)
    }

    /// Canonical codes in unrar's order (by length, then symbol).
    private static func canonical(_ lengths: [UInt8]) -> [(code: UInt64, length: Int)] {
        var count = [Int](repeating: 0, count: 16)
        for length in lengths where length > 0 {
            count[Int(length)] += 1
        }
        var start = [UInt64](repeating: 0, count: 16)
        for length in 2..<16 {
            start[length] = (start[length - 1] + UInt64(count[length - 1])) << 1
        }
        return lengths.map { length in
            guard length > 0 else { return (0, 0) }
            defer { start[Int(length)] += 1 }
            return (start[Int(length)], Int(length))
        }
    }

    /// Writes `value`'s low `count` bits (at most 56), the most significant first.
    mutating func write(_ value: UInt64, _ count: Int) {
        precondition(count >= 0 && count <= 56, "write 0 through 56 bits")
        pending = pending << UInt64(count) | value & ((1 << UInt64(count)) - 1)
        pendingCount += count
        bitLength += count
        while pendingCount >= 8 {
            pendingCount -= 8
            whole.append(UInt8(truncatingIfNeeded: pending >> UInt64(pendingCount)))
        }
    }

    private mutating func emit(_ code: (code: UInt64, length: Int)) {
        precondition(code.length > 0, "a symbol without a code")
        write(code.code, code.length)
    }

    /// The tables: 20 level lengths of 5 (each level code its symbol), then each length as its level symbol.
    mutating func writeTables() {
        for _ in 0..<20 {
            write(5, 4)
        }
        for length in tables.all {
            write(UInt64(length), 5)
        }
    }

    mutating func literal(_ byte: UInt8) { emit(mainCodes[Int(byte)]) }

    mutating func literals(_ bytes: some Sequence<UInt8>) {
        for byte in bytes {
            literal(byte)
        }
    }

    /// A match length's slot, its extra bits' count, and their value.
    static func lengthSlot(_ value: Int) -> (slot: Int, bits: Int, extra: Int) {
        for slot in 0..<44 {
            let (base, bits) = slot < 8 ? (2 + slot, 0) : (2 + ((4 | (slot & 3)) << (slot / 4 - 1)), slot / 4 - 1)
            if value >= base && value < base + (1 << bits) { return (slot, bits, value - base) }
        }
        preconditionFailure("length \(value)")
    }

    /// A match's distance: its slot's code, then its extra bits and align code.
    mutating func distance(_ distance: Int) {
        for slot in 0..<tables.distance.count {
            let (base, bits) = slot < 4 ? (1 + slot, 0) : (1 + ((2 | (slot & 1)) << (slot / 2 - 1)), slot / 2 - 1)
            guard distance >= base && distance < base + (1 << bits) else { continue }
            emit(distanceCodes[slot])
            let extra = distance - base
            if bits >= 4 {
                if bits > 4 { write(UInt64(extra >> 4), bits - 4) }
                emit(alignCodes[extra & 15])
            } else if bits > 0 {
                write(UInt64(extra), bits)
            }
            return
        }
        preconditionFailure("distance \(distance)")
    }

    /// A match of `length` bytes (unrar adds up to 3 to the coded length for long distances).
    mutating func match(length: Int, distance: Int) {
        let bonus = (distance > 0x100 ? 1 : 0) + (distance > 0x2000 ? 1 : 0) + (distance > 0x40000 ? 1 : 0)
        let (slot, bits, extra) = Self.lengthSlot(length - bonus)
        emit(mainCodes[262 + slot])
        write(UInt64(extra), bits)
        self.distance(distance)
    }

    private mutating func filterNumber(_ value: Int) {
        let count = value < 0x100 ? 1 : value < 0x1_0000 ? 2 : value < 0x100_0000 ? 3 : 4
        write(UInt64(count - 1), 2)
        for index in 0..<count {
            write(UInt64((value >> (8 * index)) & 0xFF), 8)
        }
    }

    /// A filter of `kind` (0 delta, 1 E8, 2 E8E9, 3 ARM, 4–7 unknown) on `length` bytes `start` bytes ahead.
    mutating func filter(start: Int, length: Int, kind: Int) {
        emit(mainCodes[256])
        filterNumber(start)
        filterNumber(length)
        write(UInt64(kind), 3)
        if kind == 0 { write(0, 5) }
    }

    /// The bits as a block: its header, then the bytes.
    func block(tables: Bool, last: Bool) -> [UInt8] {
        let size = bytes.count
        let bitSize = bitLength % 8 == 0 ? 8 : bitLength % 8
        let byteCount = size < 0x100 ? 1 : size < 0x1_0000 ? 2 : 3
        let flags = (bitSize - 1) | ((byteCount - 1) << 3) | (last ? 0x40 : 0) | (tables ? 0x80 : 0)
        let check = UInt8(truncatingIfNeeded: 0x5A ^ flags ^ size ^ (size >> 8) ^ (size >> 16))
        var block: [UInt8] = [UInt8(flags), check]
        for index in 0..<byteCount {
            block.append(UInt8((size >> (8 * index)) & 0xFF))
        }
        return block + bytes
    }

    /// One block holding the tables and what `body` writes.
    static func stream(last: Bool = true, _ body: (inout Self) -> Void) -> [UInt8] {
        var builder = Self()
        builder.writeTables()
        body(&builder)
        return builder.block(tables: true, last: last)
    }

    /// One block without tables.
    static func continuation(last: Bool = true, _ body: (inout Self) -> Void) -> [UInt8] {
        var builder = Self()
        body(&builder)
        return builder.block(tables: false, last: last)
    }
}

/// A file of a crafted stream: its packed data and header fields.
struct RAR5CraftedFile {
    var packed: [UInt8]
    var unpackedSize: Int?
    var dictionarySize = 0x20000
    var solid = false
}

extension RAR5CraftedFile {
    /// The files decoded in order by one decoder, `inputChunk` bytes of input and `outputChunk` of room a call (the
    /// last with `.finish`): all the output, or the error. A call that breaks the progress rule (no progress with room
    /// and input, unless it asks for input having taken all it was given) fails the test.
    static func decode(_ files: [Self], inputChunk: Int = .max, outputChunk: Int = 1 << 22) -> Result<[UInt8], BytesError> {
        var decoder = RAR5Decoder()
        return decode(files, with: &decoder, inputChunk: inputChunk, outputChunk: outputChunk)
    }

    /// ``decode(_:inputChunk:outputChunk:)`` with a given decoder (its limit, or a stream to continue).
    static func decode(
        _ files: [Self], with decoder: inout RAR5Decoder, inputChunk: Int = .max, outputChunk: Int = 1 << 22
    ) -> Result<[UInt8], BytesError> {
        var output: [UInt8] = []
        // Unsafe: room for each call's output. Safe: deallocated on return, used only by this function.
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: outputChunk, alignment: 16)
        defer { unsafe room.deallocate() }
        for file in files {
            do throws(BytesError) {
                try decoder.reset(for: RAR5Parameters(dictionarySize: file.dictionarySize), solid: file.solid, decodedSize: file.unpackedSize)
                var offset = 0
                var status = TransformStatus.needsInput
                while status != .finished {
                    let end = file.packed.count - offset > inputChunk ? offset + inputChunk : file.packed.count
                    let ended = end == file.packed.count
                    var span = unsafe OutputRawSpan(buffer: room, initializedCount: 0)
                    let progress = try decoder.transform(
                        file.packed.span.bytes.extracting(offset..<end), into: &span, flush: ended ? .finish : .none
                    )
                    status = progress.status
                    // Unsafe: the bytes written. Safe: `finalize` counts them within `room`.
                    let produced = unsafe span.finalize(for: room)
                    output += unsafe room[..<produced]
                    offset += progress.consumed
                    #expect(progress.produced == produced)
                    if ended { #expect(status != .needsInput, "needs input at .finish") }
                    guard progress.consumed > 0 || produced > 0 || status == .finished || (status == .needsInput && offset == end) else {
                        Issue.record("no progress at input \(offset) of \(file.packed.count), output \(output.count): \(status)")
                        return .failure(.invalidValue)
                    }
                }
            } catch {
                return .failure(error)
            }
        }
        return .success(output)
    }
}
