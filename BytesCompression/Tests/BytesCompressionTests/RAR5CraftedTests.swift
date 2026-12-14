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

    /// The incomplete table above, with a 15-bit code whose place is past the one used symbol but within the alphabet:
    /// unrar's zero-filled `DecodeNum` gives symbol 0 there (a 0 byte), and the first place (`A`) past the alphabet.
    static let pastTheUsedSymbols: [UInt8] = {
        var tables = Builder.Tables()
        tables.main = [UInt8](repeating: 0, count: 306)
        tables.main[65] = 1
        var stream = Builder(tables: tables)
        stream.writeTables()
        stream.write(0, 1)
        stream.write(0x4000, 15) // place 1: symbol 0
        stream.write(0x4123, 15) // place 0x124: symbol 0
        stream.write(0x7FFF, 15) // place 0x4000: past the alphabet, the first place
        stream.write(0, 1)
        return stream.block(tables: true, last: true)
    }()

    /// unrar 7.3.2 (`t -mt1`, `p -mt1`): `A 00 00 A A`.
    @Test func incompleteTablePastTheUsedSymbols() {
        #expect(File.decode([File(packed: Self.pastTheUsedSymbols, unpackedSize: 5)]) == .success([0x41, 0, 0, 0x41, 0x41]))
        Self.check([File(packed: Self.pastTheUsedSymbols, unpackedSize: 5)], count: 5, crc: 0x4B08_89A6)
    }

    /// A main table over-subscribed at 12 bits: literals 0–254 at 8 bits leave the prefix `FF` free, and the other 51
    /// symbols at 12 bits have 16 codes there. Those 16 (literal 255, the last match, the length slots) decode through
    /// the long path (the lookup is 11 bits) as unrar decodes them; the other 35 symbols can't be reached.
    static let overSubscribed: [UInt8] = {
        var tables = Builder.Tables()
        tables.main = (0..<306).map { $0 < 255 ? 8 : 12 }
        var stream = Builder(tables: tables)
        stream.writeTables()
        var generator = SplitMix64(seed: 21)
        var produced = 0
        var matched = false
        while produced < 20000 {
            switch generator.next() % 8 {
            case 0:
                stream.write(0xFF0, 12) // literal 255
                produced += 1
            case 1 where produced >= 300:
                // A match by a length slot of 0–8 (symbols 262–270, the codes FF7–FFF), within the last 256 bytes.
                let length = 2 + Int(generator.next() % 10)
                let (slot, bits, extra) = Builder.lengthSlot(length)
                stream.write(0xFF7 + UInt64(slot), 12)
                stream.write(UInt64(extra), bits)
                stream.distance(1 + Int(generator.next() % 256))
                produced += length
                matched = true
            case 2 where matched:
                stream.write(0xFF2, 12) // the last match again (symbol 257)
                produced += 1
            default:
                stream.literal(UInt8(generator.next() % 255))
                produced += 1
            }
        }
        return stream.block(tables: true, last: true)
    }()

    /// unrar 7.3.2 (`t -mt1`, `p -mt1`, the stream in an archive of unknown size): 27,656 bytes.
    @Test func overSubscribedMainTable() {
        Self.check([File(packed: Self.overSubscribed)], count: 27656, crc: 0x7286_0D12)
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
        // Inconsistent with the stream's own window: corrupt, not a limit.
        #expect(File.decode(larger) == .failure(.invalidValue))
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

    /// Decoding before a stream starts, after its memory goes, and parameters no header can state.
    @Test func misuse() {
        var decoder = RAR5Decoder()
        // Unsafe: room for the output. Safe: deallocated on return.
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: 16, alignment: 16)
        defer { unsafe room.deallocate() }
        var output = unsafe OutputRawSpan(buffer: room, initializedCount: 0)
        #expect(throws: BytesError.invalidValue) { _ = try decoder.transform(RawSpan(), into: &output, flush: .finish) }
        // `reset()` before any stream does nothing.
        decoder.reset()
        #expect(throws: BytesError.invalidValue) { _ = try decoder.decompress(RawSpan(), into: &output) }
        #expect(throws: BytesError.invalidValue) {
            try decoder.reset(for: RAR5Parameters(dictionarySize: -1), solid: false, decodedSize: nil)
        }
        #expect(throws: BytesError.invalidValue) {
            try decoder.reset(for: RAR5Parameters(dictionarySize: 0x20000), solid: false, decodedSize: -1)
        }
        _ = unsafe output.finalize(for: room)
    }

    /// The caller's dictionary limit: at it decodes, past it (and past the default 4 GiB) throws `limitExceeded` before
    /// a window is made; a solid file past it too.
    @Test func dictionaryLimit() {
        let packed = Builder.stream { stream in stream.literals(Array("limit".utf8)) }
        let limit = 0x20000 << 3
        var decoder = RAR5Decoder(maximumDictionarySize: limit)
        #expect(decoder.maximumDictionarySize == limit)
        #expect(RAR5Decoder().maximumDictionarySize == 1 << 32)
        #expect(RAR5Decoder.defaultMaximumDictionarySize == 1 << 32)
        for size in [limit - 1, limit] {
            #expect(File.decode([File(packed: packed, unpackedSize: 5, dictionarySize: size)], with: &decoder) == .success(Array("limit".utf8)))
        }
        #expect(File.decode([File(packed: packed, unpackedSize: 5, dictionarySize: limit + 1)], with: &decoder) == .failure(.limitExceeded))
        let solid = [
            File(packed: packed, unpackedSize: 5, dictionarySize: limit),
            File(packed: packed, unpackedSize: 5, dictionarySize: limit + 1, solid: true),
        ]
        #expect(File.decode(solid, with: &decoder) == .failure(.limitExceeded))
        // The default refuses RAR7's largest before allocating anything.
        var defaults = RAR5Decoder()
        #expect(throws: BytesError.limitExceeded) {
            try defaults.reset(for: RAR5Parameters(dictionarySize: (1 << 32) + 1, algorithm: .rar7), solid: false, decodedSize: nil)
        }
        var largest = RAR5Decoder(maximumDictionarySize: 64 << 30)
        #expect(File.decode([File(packed: packed, unpackedSize: 5, dictionarySize: 6 << 30)], with: &largest) == .success(Array("limit".utf8)))
    }

    /// `releaseMemory()`: the next stream decodes as on a new decoder; until one starts, decoding throws, and a solid
    /// file can't continue the stream that went. A new decoder's first file starts afresh, solid or not (unrar's
    /// `Init` with no window).
    @Test func releaseMemory() {
        let first = Builder.stream { stream in stream.literals(Array("first file".utf8)) }
        let second = Builder.stream { stream in
            stream.literals(Array("second".utf8))
            stream.match(length: 6, distance: 6)
        }
        let files = [File(packed: first, unpackedSize: 10), File(packed: second, unpackedSize: 12, solid: true)]
        var decoder = RAR5Decoder()
        let expected = File.decode(files)
        #expect(expected == .success(Array("first filesecondsecond".utf8)))
        #expect(File.decode(files, with: &decoder) == expected)
        decoder.releaseMemory()
        // Unsafe: room for the output. Safe: deallocated on return.
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: 16, alignment: 16)
        defer { unsafe room.deallocate() }
        var output = unsafe OutputRawSpan(buffer: room, initializedCount: 0)
        #expect(throws: BytesError.invalidValue) { _ = try decoder.transform(first.span.bytes, into: &output, flush: .finish) }
        decoder.reset()
        #expect(throws: BytesError.invalidValue) { _ = try decoder.transform(first.span.bytes, into: &output, flush: .finish) }
        _ = unsafe output.finalize(for: room)
        #expect(File.decode([files[1]], with: &decoder) == .failure(.invalidValue))
        #expect(File.decode(files, with: &decoder) == expected)
        // A solid first file on a new decoder.
        var solidFirst = files
        solidFirst[0].solid = true
        #expect(File.decode(solidFirst) == expected)
    }

    /// A 16 MiB window (mapped) with 12 MiB of it written goes back to the system at `releaseMemory()`.
    @Test func releaseMemoryGivesTheWindowBack() async {
        await #expect(processExitsWith: .success) {
            // A byte, then 3,072 matches of 4 KiB (the longest the builder codes is 4,097).
            let count = 1 + 3072 * 4096
            let packed = Builder.stream { stream in
                stream.literal(0x5A)
                for _ in 0..<3072 {
                    stream.match(length: 4096, distance: 1)
                }
            }
            var decoder = RAR5Decoder()
            var room = [UInt8](repeating: 0, count: 1 << 20)
            try! decoder.reset(for: RAR5Parameters(dictionarySize: 16 << 20), solid: false, decodedSize: count)
            var offset = 0
            var produced = 0
            var status = TransformStatus.needsInput
            while status != .finished {
                let progress = try! room.withOutputRawSpan { span throws(BytesError) in
                    try decoder.transform(packed.span.bytes.extracting(offset...), into: &span, flush: .finish)
                }
                offset += progress.consumed
                produced += progress.produced
                status = progress.status
            }
            precondition(produced == count, "decoded \(produced)")
            let held = ProcessMemory.physicalFootprint
            decoder.releaseMemory()
            let released = ProcessMemory.physicalFootprint
            precondition(held - released >= 10 << 20, "releaseMemory gave back \(held - released) bytes")
        }
    }

    /// The stream's last block marks its end: all its data given without `.finish`, a file finishes (unrar's `Unpack5`
    /// stops there, whatever follows), its block header waiting or decoded, whatever the chunking. Without its last
    /// block, a file waits for input; `.finish` then makes it `insufficientData`.
    @Test(arguments: [1, 3, 100, Int.max])
    func endsByItself(chunk: Int) {
        let text = Array("ends by itself, ends by itself".utf8)
        let blocks = Builder.stream(last: false) { stream in stream.literals(text[..<15]) }
            + Builder.continuation { stream in stream.literals(text[15...]) }
        for packed in [Builder.stream { stream in stream.literals(text) }, blocks] {
            var decoder = RAR5Decoder()
            var output: [UInt8] = []
            var offset = 0
            var status = TransformStatus.needsInput
            try! decoder.reset(for: RAR5Parameters(dictionarySize: 0x20000), solid: false, decodedSize: text.count)
            while status != .finished && offset < packed.count {
                let end = packed.count - offset > chunk ? offset + chunk : packed.count
                let progress = try! decoder.transform(packed.span.bytes.extracting(offset..<end), appending: &output, flush: .none)
                offset += progress.consumed
                status = progress.status
            }
            #expect(status == .finished, "chunk \(chunk)")
            #expect(output == text)
            #expect(offset == packed.count)
            // Cut in the last block: it waits, and `.finish` says it's cut.
            var cut = RAR5Decoder()
            try! cut.reset(for: RAR5Parameters(dictionarySize: 0x20000), solid: false, decodedSize: text.count)
            output = []
            let short = packed.span.bytes.extracting(0..<(packed.count - 10))
            #expect(try! cut.transform(short, appending: &output, flush: .none).status == .needsInput)
            #expect(throws: BytesError.insufficientData) { _ = try cut.transform(RawSpan(), appending: &output, flush: .finish) }
        }
        // No packed data: only `.finish` ends it.
        var empty = RAR5Decoder()
        try! empty.reset(for: RAR5Parameters(dictionarySize: 0x20000), solid: false, decodedSize: 0)
        var output: [UInt8] = []
        #expect(try! empty.transform(RawSpan(), appending: &output, flush: .none).status == .needsInput)
        #expect(try! empty.transform(RawSpan(), appending: &output, flush: .finish).status == .finished)
    }
}
