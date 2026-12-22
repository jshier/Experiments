/// Writes LZX streams symbol by symbol for the decoder's tests: every block kind, code shape, and match is the caller's
/// choice. Written from Microsoft's "LZX Data Compression Format" (Cabinet SDK) and [MS-PATCH].
public struct LZXTestStream {
    public enum BlockKind: Sendable, CaseIterable { case verbatim, aligned, uncompressed }

    public enum Item: Sendable {
        case literal(UInt8)
        case match(length: Int, offset: Int)

        public var count: Int {
            switch self {
            case .literal: 1
            case let .match(length, _): length
            }
        }
    }

    /// One CFDATA block's packed bytes, and the bytes it decodes to.
    public typealias Frame = (packed: [UInt8], count: Int)

    public static let frameSize = 32768

    /// The position slots of a window: 30 at 32 KiB, 50 at 2 MiB.
    public static func slots(windowBits: Int) -> Int {
        slot(1 << windowBits)
    }

    static func extraBits(_ slot: Int) -> Int { slot < 4 ? 0 : min(slot / 2 - 1, 17) }
    static func base(_ slot: Int) -> Int { (0..<slot).reduce(0) { $0 + 1 << extraBits($1) } }
    /// The slot holding formatted offset `value`.
    static func slot(_ value: Int) -> Int {
        var slot = 0, next = 1
        while next <= value {
            slot += 1
            next += 1 << extraBits(slot)
        }
        return slot
    }

    let mainSymbols: Int
    var bits = LZXBits()
    public private(set) var frames: [Frame] = []
    var frameCount = 0
    var recent = [1, 1, 1]
    var mainLengths: [Int]
    var lengthLengths = [Int](repeating: 0, count: 249)
    /// Whether codes are made as uneven as they can be (lengths up to 16).
    public var skewsCodes = false
    /// How many bytes each frame decodes to, where they aren't 32 KiB (no encoder writes shorter ones but last).
    public var frameSizes: [Int] = []
    /// Never writes an offset as a repeated one (the format allows both).
    public var avoidsRepeats = false

    /// A stream for a window of `windowBits`, its header giving E8's `translationSize` (`nil`: no translation).
    public init(windowBits: Int, translationSize: Int? = nil) {
        mainSymbols = 256 + 8 * Self.slots(windowBits: windowBits)
        mainLengths = [Int](repeating: 0, count: mainSymbols)
        if let translationSize {
            bits.write(1, 1)
            bits.write(translationSize >> 16 & 0xFFFF, 16)
            bits.write(translationSize & 0xFFFF, 16)
        } else {
            bits.write(0, 1)
        }
    }

    /// `count` more bytes were written: at a frame's end the bitstream is aligned (`alignsBits`) and cut.
    private mutating func advance(_ count: Int, alignsBits: Bool = true) {
        frameCount += count
        precondition(frameCount <= currentSize, "a match over a frame's end")
        if frameCount == currentSize { endFrame(alignsBits: alignsBits) }
    }

    private var currentSize: Int { frames.count < frameSizes.count ? frameSizes[frames.count] : Self.frameSize }

    private mutating func endFrame(alignsBits: Bool = true) {
        if alignsBits { bits.align() }
        frames.append((bits.bytes, frameCount))
        bits.bytes = []
        frameCount = 0
    }

    /// Ends the stream: its last, shorter frame.
    public mutating func finish() -> [Frame] {
        if frameCount > 0 { endFrame() }
        return frames
    }

    /// An uncompressed block of `data`, setting the repeated offsets to `recent`. Its pad byte, for an odd size, goes in
    /// the frame its data ends in, or the next one's start (`padsNextFrame`) when that frame is full.
    public mutating func uncompressed(_ data: some Collection<UInt8>, recent: [Int]? = nil, padsNextFrame: Bool = true) {
        bits.write(3, 3)
        bits.write(data.count, 24)
        // 1 to 16 bits: a whole word where it's aligned already.
        bits.write(0, 16 - bits.count)
        self.recent = recent ?? self.recent
        for value in self.recent {
            for shift in stride(from: 0, to: 32, by: 8) {
                bits.bytes.append(UInt8(truncatingIfNeeded: value >> shift))
            }
        }
        let odd = data.count % 2 == 1
        var left = data[...]
        while !left.isEmpty {
            let part = left.prefix(currentSize - frameCount)
            bits.bytes += part
            left = left.dropFirst(part.count)
            if left.isEmpty, odd, !padsNextFrame { bits.bytes.append(0) }
            advance(part.count, alignsBits: false)
        }
        if odd, padsNextFrame { bits.bytes.append(0) }
    }

    /// A verbatim or aligned block of `items`.
    public mutating func block(_ kind: BlockKind, _ items: [Item]) {
        if kind == .uncompressed { preconditionFailure("uncompressed(_:) writes those") }
        // The symbols: main, length footer, verbatim bits (and how many), aligned symbol.
        struct Symbol { var main: Int, footer: Int? = nil, extra = 0, extraBits = 0, aligned: Int? = nil, count = 1 }
        var symbols: [Symbol] = []
        symbols.reserveCapacity(items.count)
        for item in items {
            switch item {
            case let .literal(byte):
                symbols.append(Symbol(main: Int(byte)))
            case let .match(length, offset):
                var symbol = Symbol(main: 0, count: length)
                var slot: Int
                if !avoidsRepeats, let index = recent.firstIndex(of: offset) {
                    slot = index
                    recent.swapAt(0, index)
                } else {
                    let formatted = offset + 2
                    slot = Self.slot(formatted)
                    let bits = Self.extraBits(slot), footer = formatted - Self.base(slot)
                    if kind == .aligned, bits >= 3 {
                        symbol.extra = footer >> 3
                        symbol.extraBits = bits - 3
                        symbol.aligned = footer & 7
                    } else {
                        symbol.extra = footer
                        symbol.extraBits = bits
                    }
                    recent = [offset, recent[0], recent[1]]
                }
                let header = min(length - 2, 7)
                symbol.main = 256 + slot << 3 + header
                if header == 7 { symbol.footer = length - 9 }
                symbols.append(symbol)
            }
        }
        var main = [Int](repeating: 0, count: mainSymbols), footers = [Int](repeating: 0, count: 249), aligned = [Int](repeating: 0, count: 8)
        for symbol in symbols {
            main[symbol.main] += 1
            if let footer = symbol.footer { footers[footer] += 1 }
            if let low = symbol.aligned { aligned[low] += 1 }
        }
        let newMain = lengths(main, limit: 16), newFooters = lengths(footers, limit: 16), alignedLengths = lengths(aligned, limit: 7)
        bits.write(kind == .aligned ? 2 : 1, 3)
        bits.write(items.reduce(0) { $0 + $1.count }, 24)
        if kind == .aligned {
            for length in alignedLengths {
                bits.write(length, 3)
            }
        }
        writeLengths(Array(newMain[..<256]), previous: Array(mainLengths[..<256]))
        writeLengths(Array(newMain[256...]), previous: Array(mainLengths[256...]))
        writeLengths(newFooters, previous: lengthLengths)
        mainLengths = newMain
        lengthLengths = newFooters
        let mainCodes = TestHuffman.codes(newMain), footerCodes = TestHuffman.codes(newFooters), alignedCodes = TestHuffman.codes(alignedLengths)
        for symbol in symbols {
            bits.write(mainCodes[symbol.main], newMain[symbol.main])
            if let footer = symbol.footer { bits.write(footerCodes[footer], newFooters[footer]) }
            bits.write(symbol.extra, symbol.extraBits)
            if let low = symbol.aligned { bits.write(alignedCodes[low], alignedLengths[low]) }
            advance(symbol.count)
        }
    }

    private func lengths(_ frequencies: [Int], limit: Int) -> [Int] {
        guard skewsCodes else { return TestHuffman.lengths(frequencies, limit: limit) }
        // Each used symbol twice as frequent as the one before.
        var weight = 1
        return TestHuffman.lengths(frequencies.map { frequency in
            guard frequency > 0 else { return 0 }
            if weight < 1 << 40 { weight *= 2 }
            return weight
        }, limit: limit)
    }

    /// Code lengths as differences from `previous`, mod 17 (previous less new, as [MS-PATCH] has it and decoders agree: the
    /// SDK's text has the sign wrong), with runs (17, 18, 19), in a pretree's code.
    private mutating func writeLengths(_ lengths: [Int], previous: [Int]) {
        struct Code { var symbol: Int, extra = 0, extraBits = 0, then: Int? = nil }
        var codes: [Code] = []
        var index = 0
        while index < lengths.count {
            var run = 1
            while index + run < lengths.count, lengths[index + run] == lengths[index] {
                run += 1
            }
            let difference = (previous[index] - lengths[index] + 17) % 17
            if lengths[index] == 0, run >= 20 {
                run = min(run, 51)
                codes.append(Code(symbol: 18, extra: run - 20, extraBits: 5))
            } else if lengths[index] == 0, run >= 4 {
                run = min(run, 19)
                codes.append(Code(symbol: 17, extra: run - 4, extraBits: 4))
            } else if run >= 4 {
                run = min(run, 5)
                codes.append(Code(symbol: 19, extra: run - 4, extraBits: 1, then: difference))
            } else {
                run = 1
                codes.append(Code(symbol: difference))
            }
            index += run
        }
        var frequencies = [Int](repeating: 0, count: 20)
        for code in codes {
            frequencies[code.symbol] += 1
            if let then = code.then { frequencies[then] += 1 }
        }
        let pretree = TestHuffman.lengths(frequencies, limit: 15), pretreeCodes = TestHuffman.codes(pretree)
        for length in pretree {
            bits.write(length, 4)
        }
        for code in codes {
            bits.write(pretreeCodes[code.symbol], pretree[code.symbol])
            bits.write(code.extra, code.extraBits)
            if let then = code.then { bits.write(pretreeCodes[then], pretree[then]) }
        }
    }

    // MARK: Whole streams

    /// `data` as an encoder writes E8 translation: relative call targets made absolute, frame by frame ([MS-PATCH] 2.2.2).
    public static func translated(_ data: [UInt8], size: Int, firstFrame: Int = 0) -> [UInt8] {
        var data = data
        for start in stride(from: 0, to: data.count, by: frameSize) {
            let frame = firstFrame + start / frameSize, count = min(frameSize, data.count - start)
            guard frame < 32768, count > 10 else { continue }
            var index = 0
            while index < count - 10 {
                defer { index += 1 }
                guard data[start + index] == 0xE8 else { continue }
                let at = start + index + 1, pointer = frame * frameSize + index
                let displacement = Int(Int32(bitPattern: (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[at + $1]) << UInt32(8 * $1) }))
                var target = pointer + displacement
                if target >= 0, target < size + pointer {
                    if target >= size { target = displacement - size }
                    for byte in 0..<4 {
                        data[at + byte] = UInt8(truncatingIfNeeded: target >> (8 * byte))
                    }
                }
                index += 4
            }
        }
        return data
    }

    /// Where each frame of `count` bytes ends.
    static func frameEnds(_ count: Int, _ sizes: [Int]) -> [Int] {
        var ends: [Int] = [], end = 0
        while end < count {
            end += ends.count < sizes.count ? sizes[ends.count] : frameSize
            ends.append(end)
        }
        return ends
    }

    /// `data` as literals and matches found by the last occurrence of three bytes, none over a frame's end or past
    /// `windowBits`; two-byte matches at a recent offset too.
    public static func items(_ data: [UInt8], windowBits: Int, frameSizes: [Int] = []) -> [Item] {
        let ends = frameEnds(data.count, frameSizes)
        var items: [Item] = []
        var last = [Int](repeating: -1, count: 1 << 16)
        var position = 0, recent = 1
        let farthest = 1 << windowBits - 3
        func hash(_ at: Int) -> Int { (Int(data[at]) * 0x9E5 ^ Int(data[at + 1]) * 0x1F35 ^ Int(data[at + 2]) * 0x6B7) & 0xFFFF }
        while position < data.count {
            let end = min(data.count, ends.first { $0 > position } ?? .max)
            func length(_ offset: Int) -> Int {
                var length = 0
                while length < 257, position + length < end, data[position + length] == data[position + length - offset] {
                    length += 1
                }
                return length
            }
            var best = 0, offset = 0
            if position + 3 <= data.count {
                let previous = last[hash(position)]
                if previous >= 0, position - previous <= farthest {
                    offset = position - previous
                    best = length(offset)
                }
            }
            if best < 3, position >= recent, length(recent) >= 2 {
                offset = recent
                best = length(recent)
            }
            let step: Int
            if best >= 2, best >= 3 || offset == recent {
                items.append(.match(length: best, offset: offset))
                recent = offset
                step = best
            } else {
                items.append(.literal(data[position]))
                step = 1
            }
            for at in position..<(position + step) where at + 3 <= data.count {
                last[hash(at)] = at
            }
            position += step
        }
        return items
    }

    /// `data` (translated already, if the stream says so) in blocks of about `blockSize` bytes, their kinds in turn.
    public mutating func encode(_ data: [UInt8], windowBits: Int, blockSize: Int = 60000, kinds: [BlockKind] = [.verbatim, .aligned]) {
        var block: [Item] = [], count = 0, position = 0, turn = 0
        func isDue(_ next: Int) -> Bool { count >= blockSize || next == data.count }
        for item in Self.items(data, windowBits: windowBits, frameSizes: frameSizes) {
            block.append(item)
            count += item.count
            guard isDue(position + count) else { continue }
            let kind = kinds[turn % kinds.count]
            turn += 1
            if kind == .uncompressed {
                uncompressed(data[position..<(position + count)])
            } else {
                self.block(kind, block)
            }
            position += count
            block = []
            count = 0
        }
    }
}
