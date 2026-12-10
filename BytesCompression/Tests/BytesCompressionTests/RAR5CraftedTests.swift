import Bytes
import BytesCompression
import BytesTestSupport
import Testing

/// Streams written symbol by symbol for what encoders never write: window wraps, filter queues, write-outs, and
/// borders. Each expected size and CRC-32 is unrar 7.3.2's output (`unrar p -mt1`; its multithreaded decoder differs
/// on some).
struct RAR5CraftedTests {
    typealias Builder = RAR5StreamBuilder
    typealias File = RAR5CraftedFile

    /// The smallest window.
    static let window = 0x40000

    static func random(_ count: Int, seed: UInt64) -> [UInt8] {
        var generator = SplitMix64(seed: seed)
        return (0..<count).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
    }

    /// Input and output sizes per call: whole, small pieces, and a few bytes of room.
    static let chunkings = [(Int.max, 1 << 22), (4096, 1000), (1 << 20, 50)]

    /// Checks the files decode to unrar's output with every chunking.
    static func check(
        _ files: [File], count: Int, crc: UInt32, chunkings: [(Int, Int)] = chunkings,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for (input, output) in chunkings {
            switch File.decode(files, inputChunk: input, outputChunk: output) {
            case let .success(bytes):
                #expect(bytes.count == count, "input \(input), output \(output)", sourceLocation: sourceLocation)
                #expect(CRC32.checksum(bytes.span.bytes) == crc, "input \(input), output \(output)", sourceLocation: sourceLocation)
            case let .failure(error):
                Issue.record("input \(input), output \(output): \(error)", sourceLocation: sourceLocation)
            }
        }
    }

    /// A match whose distance is within 16 bytes of the window's size, after a match whose 16-byte copy overran
    /// into the bytes it reads (the previous pass's): they're restored.
    @Test(arguments: [window - 15, window - 5, window])
    func historyAfterMatch(distance: Int) {
        let packed = Builder.stream { stream in
            stream.literals(Self.random(Self.window + 2000, seed: 4))
            stream.match(length: 20, distance: 1000)
            stream.match(length: 10, distance: distance)
            stream.literals(Self.random(10, seed: 5))
        }
        let crc: UInt32 = switch distance {
        case Self.window - 15: 0x5F17_3CAD
        case Self.window - 5: 0x82B0_CB94
        default: 0xD663_4738
        }
        Self.check([File(packed: packed, unpackedSize: Self.window + 2040)], count: Self.window + 2040, crc: crc)
    }

    /// A filter longer than the window is never applied: the file stops at the write-out before it.
    @Test func filterLongerThanWindow() {
        let packed = Builder.stream { stream in
            stream.literals(repeatElement(0x61, count: 100))
            stream.filter(start: 0, length: 300_000, kind: 1)
            stream.literals(Self.random(400_000, seed: 3))
        }
        Self.check([File(packed: packed, unpackedSize: 400_100)], count: 100, crc: 0xAF70_7A64)
    }

    /// A main table whose codes don't fill the code space: a code past them decodes as the first symbol.
    @Test func incompleteTable() {
        var tables = Builder.Tables()
        tables.main = [UInt8](repeating: 0, count: 306)
        tables.main[65] = 1
        tables.distance = [UInt8](repeating: 0, count: 64)
        tables.align = [UInt8](repeating: 0, count: 16)
        tables.length = [UInt8](repeating: 0, count: 44)
        var stream = Builder(tables: tables)
        stream.writeTables()
        stream.write(0, 1)
        stream.write(0x7FFF, 15)
        stream.write(0, 1)
        let packed = stream.block(tables: true, last: true)
        #expect(File.decode([File(packed: packed, unpackedSize: 3)]) == .success(Array("AAA".utf8)))
    }

    /// More filters than the queue holds (8,192): a write-out makes room.
    @Test func fullFilterQueue() {
        let packed = Builder.stream { stream in
            for _ in 0..<8200 {
                stream.filter(start: 0, length: 5, kind: 1)
                stream.literals([0xE8, 0x01, 0x00, 0x00, 0x00])
            }
        }
        Self.check([File(packed: packed, unpackedSize: 41000)], count: 41000, crc: 0xF0DE_D3D5)
    }

    /// A filter starting a window ahead, in the next pass of the window.
    @Test func filterInNextWindow() {
        var first = Builder()
        first.writeTables()
        first.literals(repeatElement(0x78, count: 50))
        first.filter(start: Self.window + 3, length: 5, kind: 1)
        first.literals(repeatElement(0x79, count: 3))
        let second = Builder.continuation { stream in
            stream.literals([0xE8, 0x01, 0x00, 0x00, 0x00])
            stream.literals(repeatElement(0x7A, count: 10))
        }
        let packed = first.block(tables: true, last: false) + second
        Self.check([File(packed: packed, unpackedSize: 68)], count: 68, crc: 0x8071_0610)
    }

    /// A solid file whose stream holds more than its size: the next file starts where the first's size ends.
    @Test func solidFileDecodedPastItsSize() {
        let first = Builder.stream { stream in
            stream.literals(repeatElement(0x61, count: 997))
            stream.literals([0x58, 0x59, 0x5A])
        }
        let second = Builder.stream { stream in stream.match(length: 10, distance: 1) }
        let files = [File(packed: first, unpackedSize: 10), File(packed: second, unpackedSize: 10, solid: true)]
        let expected = [UInt8](repeating: 0x61, count: 10) + [UInt8](repeating: 0x5A, count: 10)
        #expect(File.decode(files) == .success(expected))
    }

    /// A two-literal pair entry (`ab`, 2-bit codes) one byte before the first write border's stop (`offset` 1): unrar
    /// decodes a literal a symbol, so it writes out after `a` and (past the solid file's size) stops there; the next
    /// file's match repeats `a`. Decoded as one symbol, the pair stopped after `b`. Offset 2: the stop after a whole
    /// pair (`b`); 3: a pair, then the next pair one byte before the stop (`a`). Expected outputs are unrar 7.3.2 `-mt1`'s.
    @Test(arguments: [(1, UInt8(0x61)), (2, 0x62), (3, 0x61)])
    func pairAtTheWriteBorder(offset: Int, repeated: UInt8) {
        var tables = Builder.Tables()
        tables.main = [UInt8](repeating: 10, count: 306)
        tables.main[0x61] = 2
        tables.main[0x62] = 2
        var first = Builder(tables: tables)
        first.writeTables()
        // `x`, then matches of distance 1 to the pair's place: the first border's stop is 0x1004 before the window's
        // 0x40000.
        first.literal(0x78)
        var position = 1
        let target = 0x40000 - 0x1004 - offset
        while position < target {
            let length = min(target - position, 4000)
            first.match(length: length, distance: 1)
            position += length
        }
        for _ in 0..<4 {
            first.literals([0x61, 0x62])
        }
        // Symbols after, so the pair isn't in the block's last bytes (where pairs are split anyway).
        first.literals(repeatElement(0x78, count: 200))
        var second = Builder(tables: tables)
        second.writeTables()
        second.match(length: 10, distance: 1)
        let files = [
            File(packed: first.block(tables: true, last: true), unpackedSize: 10),
            File(packed: second.block(tables: true, last: true), unpackedSize: 10, solid: true),
        ]
        let expected = [UInt8](repeating: 0x78, count: 10) + [UInt8](repeating: repeated, count: 10)
        #expect(File.decode(files) == .success(expected))
    }

    /// A filtered block is written whole, past the file's size.
    @Test func filterPastSize() {
        let packed = Builder.stream { stream in
            stream.literals(repeatElement(0x61, count: 100))
            stream.filter(start: 0, length: 50, kind: 1)
            for index in 0..<50 {
                stream.literal(index == 12 ? 0xE8 : index == 13 ? 0x01 : 0x62)
            }
        }
        Self.check([File(packed: packed, unpackedSize: 10)], count: 60, crc: 0x81CD_C4F2)
    }

    /// A solid file keeps the window, whose size its dictionary can't exceed.
    @Test func solidDictionary() {
        func literals(_ byte: UInt8) -> [UInt8] {
            Builder.stream { stream in stream.literals(repeatElement(byte, count: 10)) }
        }
        let files = [
            File(packed: literals(0x61), unpackedSize: 10, dictionarySize: 0x20000 << 5),
            File(packed: literals(0x62), unpackedSize: 10),
            File(packed: literals(0x63), unpackedSize: 10, dictionarySize: 0x20000 << 3, solid: true),
        ]
        #expect(File.decode(files) == .success(Array("aaaaaaaaaabbbbbbbbbbcccccccccc".utf8)))
        var larger = files
        larger[2].dictionarySize = 0x20000 << 6
        #expect(File.decode(larger) == .failure(.limitExceeded))
    }

    /// Filters queued out of order: unrar's write-out takes them in queue order, whatever the chunking or blocks.
    @Test(arguments: [true, false])
    func filtersOutOfOrder(split: Bool) {
        var data = [UInt8](repeating: 0x61, count: 600)
        data.replaceSubrange(100..<105, with: [0xE8, 0x01, 0x00, 0x00, 0x00])
        data.replaceSubrange(500..<505, with: [0xE8, 0x01, 0x00, 0x00, 0x00])
        var first = Builder()
        first.writeTables()
        first.filter(start: 500, length: 5, kind: 1)
        first.filter(start: 100, length: 5, kind: 1)
        first.literals(data[..<300])
        let packed: [UInt8]
        if split {
            packed = first.block(tables: true, last: false) + Builder.continuation { $0.literals(data[300...]) }
        } else {
            first.literals(data[300...])
            packed = first.block(tables: true, last: true)
        }
        Self.check(
            [File(packed: packed, unpackedSize: 600)], count: 600, crc: 0x0565_FAE3,
            chunkings: [(.max, 1 << 22), (1, 1 << 20), (.max, 50)]
        )
    }

    enum EmptyBlock: CaseIterable { case middle, tablesOnly, last }

    /// A block without symbols, or with only tables, is skipped.
    @Test(arguments: EmptyBlock.allCases)
    func emptyBlock(_ kind: EmptyBlock) {
        var packed = Builder.stream(last: false) { $0.literals(Array("abc".utf8)) }
        if kind == .last {
            packed += Builder.continuation(last: true) { _ in }
            #expect(File.decode([File(packed: packed, unpackedSize: nil)]) == .success(Array("abc".utf8)))
            return
        }
        var middle = Builder()
        if kind == .tablesOnly { middle.writeTables() }
        packed += middle.block(tables: kind == .tablesOnly, last: false)
        packed += Builder.continuation { $0.literals(Array("def".utf8)) }
        for size in [nil, 6] {
            #expect(File.decode([File(packed: packed, unpackedSize: size)]) == .success(Array("abcdef".utf8)))
        }
    }

    /// Many one-symbol blocks with a full filter queue waiting: each write-out walks the queue once, not per symbol.
    @Test(.timeLimit(.minutes(1)))
    func tinyBlocksWithWaitingFilters() {
        var first = Builder()
        first.writeTables()
        for _ in 0..<8000 {
            first.filter(start: 200_000, length: 1, kind: 1)
        }
        var packed = first.block(tables: true, last: false)
        let count = 20000
        for index in 0..<count {
            packed += Builder.continuation(last: index == count - 1) { $0.literal(0x61) }
        }
        Self.check([File(packed: packed, unpackedSize: count)], count: count, crc: 0xCABD_8731, chunkings: [(.max, 1 << 22)])
    }

    /// Input that ends just before or past the staging area's middle, in a filter symbol: an error, not a trap.
    @Test(arguments: [131_070, 131_072])
    func endInFilterSymbol(total: Int) {
        var stream = Builder()
        stream.writeTables()
        var generator = SplitMix64(seed: 7)
        while (stream.bitLength + 9) / 8 < total - 6 {
            stream.literal(UInt8(truncatingIfNeeded: generator.next()))
        }
        let filterAt = stream.bitLength
        stream.filter(start: 0, length: 0, kind: 0)
        for _ in 0..<1000 {
            stream.literal(UInt8(truncatingIfNeeded: generator.next()))
        }
        let packed = stream.block(tables: true, last: true)
        let cut = Array(packed[..<(packed.count - stream.bytes.count + filterAt / 8 + 1)])
        #expect(throws: BytesError.self) { try File.decode([File(packed: cut, unpackedSize: nil)]).get() }
    }

    /// A compressed file without packed data (unrar: no block, nothing written).
    @Test(arguments: [0, nil])
    func noPackedData(size: Int?) {
        #expect(File.decode([File(packed: [], unpackedSize: size)]) == .success([]))
    }

    /// Dictionaries past unrar's 64 GiB, and decoding before `start`.
    @Test func misuse() {
        var decoder = RAR5Decoder()
        #expect(throws: BytesError.limitExceeded) {
            try decoder.start(dictionarySize: 1 << 37, extendedDistances: true, solid: false, unpackedSize: nil)
        }
        // Unsafe: room for the output. Safe: deallocated on return.
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: 16, alignment: 16)
        defer { unsafe room.deallocate() }
        var output = unsafe OutputRawSpan(buffer: room, initializedCount: 0)
        #expect(throws: BytesError.invalidValue) {
            _ = try decoder.decode(RawSpan(), inputEnded: true, into: &output)
        }
        _ = unsafe output.finalize(for: room)
    }
}
