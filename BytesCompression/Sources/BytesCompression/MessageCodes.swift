internal import Bytes

/// A dynamic block's codes and header, for blocks of a few hundred symbols, in memory the encoder keeps.
///
/// `HuffmanCodeBuilder`'s algorithm and `DynamicHeader`'s run lengths, with the same results, but over the symbols a block
/// uses rather than over the whole alphabets several times: that was 30 of the 35 thousand instructions of a 125-byte
/// message.
struct MessageCodes: ~Copyable {
    /// Each used symbol's codeword, reversed, in bits 0–15, and its length above; for the others whatever was there. The
    /// literals' and lengths' 288, the distances' 32, and the header's 32.
    private var codes: UninitializedBuffer<UInt32>
    /// The used symbols of each alphabet in order, from the same places.
    private var symbols: UninitializedBuffer<UInt16>
    /// A tree's nodes.
    private var nodes: UninitializedBuffer<UInt32>
    /// The header's run-length items: a symbol in bits 0–4, its extra bits above.
    private var items: UninitializedBuffer<UInt16>

    private var literals = Alphabet()
    private var distances = Alphabet()
    private var lengths = Alphabet()
    private var itemCount = 0
    private var codeLengthCount = 0

    private struct Alphabet {
        /// The number of used symbols, and the last one.
        var used = 0
        var last = 0
        /// The bits all its symbols take.
        var bits = 0
    }

    private static var distanceStart: Int { 288 }
    private static var lengthStart: Int { 320 }
    private static var codeCount: Int { 352 }
    private static var itemCapacity: Int { 320 }

    /// The bytes it holds from its first ``reserve()`` on.
    static var byteCount: Int { codeCount &* 6 &+ 288 &* 4 &+ itemCapacity &* 2 }

    init() {
        codes = UninitializedBuffer(count: 1)
        symbols = UninitializedBuffer(count: 1)
        nodes = UninitializedBuffer(count: 1)
        items = UninitializedBuffer(count: 1)
    }

    var isReserved: Bool { codes.count > 1 }

    mutating func reserve() {
        guard !isReserved else { return }
        codes = UninitializedBuffer(count: Self.codeCount)
        symbols = UninitializedBuffer(count: Self.codeCount)
        nodes = UninitializedBuffer(count: 288)
        items = UninitializedBuffer(count: Self.itemCapacity)
    }

    /// The literals' and lengths' codes.
    var literalCodes: Span<UInt32> {
        @_lifetime(borrow self) get { codes.span.extracting(0..<288) }
    }

    var distanceCodes: Span<UInt32> {
        @_lifetime(borrow self) get { codes.span.extracting(Self.distanceStart..<Self.lengthStart) }
    }

    /// Builds the codes for a block's symbols and its header.
    ///
    /// - Returns: The bits the block takes without its matches' extra bits: with these codes (header and all), and with
    ///   the fixed ones.
    mutating func build(_ frequencies: borrowing DeflateFrequencies) -> (dynamic: Int, fixed: Int) {
        let literalFrequencies = frequencies.literalLength.span.extracting(0..<286)
        let distanceFrequencies = frequencies.distance.span.extracting(0..<30)
        literals = buildCode(literalFrequencies, start: 0, maximumLength: 14)
        distances = buildCode(distanceFrequencies, start: Self.distanceStart, maximumLength: 15)
        let headerBits = buildHeader()
        var fixed: UInt32 = 3
        let symbols = symbols.span
        for index in 0..<literals.used {
            let symbol = Int(symbols[index])
            fixed &+= literalFrequencies[symbol] &* (symbol < 144 ? 8 : symbol < 256 ? 9 : symbol < 280 ? 7 : 8)
        }
        for index in 0..<30 {
            fixed &+= distanceFrequencies[index] &* 5
        }
        return (3 &+ headerBits &+ literals.bits &+ distances.bits, Int(fixed))
    }

    /// Builds one alphabet's code, whose symbols' codes, and whose list of used symbols, begin at `start`.
    @inline(never)
    private mutating func buildCode(_ frequencies: Span<UInt32>, start: Int, maximumLength: Int) -> Alphabet {
        let alphabetCount = frequencies.count
        var allCodes = codes.mutableSpan
        var codes = allCodes._mutatingExtracting(start..<(start &+ alphabetCount))
        var allSymbols = symbols.mutableSpan
        var symbols = allSymbols._mutatingExtracting(start..<(start &+ alphabetCount))
        var nodes = nodes.mutableSpan
        let raw = frequencies.bytes
        var used = 0
        var symbol = 0
        while symbol < alphabetCount {
            let end = min(symbol &+ 8, alphabetCount)
            // Eight unused symbols at a time: most of the alphabet, in a short block.
            if end &- symbol == 8 {
                let low = WordReads.load64(raw, symbol &* 4) | WordReads.load64(raw, symbol &* 4 &+ 8)
                let high = WordReads.load64(raw, symbol &* 4 &+ 16) | WordReads.load64(raw, symbol &* 4 &+ 24)
                if low | high == 0 {
                    symbol = end
                    continue
                }
            }
            while symbol < end {
                // No branch: which of these are used is anyone's guess.
                symbols[used] = UInt16(truncatingIfNeeded: symbol)
                used &+= frequencies[symbol] != 0 ? 1 : 0
                symbol &+= 1
            }
        }
        if used < 2 {
            // A complete code needs two symbols, of one bit: the used one's, and another's.
            let symbol = used == 1 ? Int(symbols[0]) : 0
            let other = symbol == 0 ? 1 : 0
            let bits = Int(frequencies[symbol])
            symbols[0] = UInt16(min(symbol, other))
            symbols[1] = UInt16(max(symbol, other))
            codes[min(symbol, other)] = 1 &<< 16
            codes[max(symbol, other)] = 1 &<< 16 | 1
            return Alphabet(used: 2, last: max(symbol, other), bits: bits)
        }
        Self.sort(symbols.span.extracting(0..<used), frequencies, into: &nodes)
        HuffmanCodeBuilder.buildTree(&nodes, used)
        var lengthCounts: InlineArray<16, Int> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        HuffmanCodeBuilder.computeLengthCounts(&nodes, root: used &- 2, &lengthCounts, maximumLength)
        // Each length's first codeword (RFC 1951, 3.2.2); then the least frequent symbols get the longest codes.
        var next: InlineArray<16, UInt32> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        var length = 1
        while length < maximumLength {
            next[length &+ 1] = (next[length] &+ UInt32(truncatingIfNeeded: lengthCounts[length])) &<< 1
            length &+= 1
        }
        var index = 0
        while length >= 1 {
            var left = lengthCounts[length]
            while left > 0 {
                codes[Int(nodes[index] & HuffmanCodeBuilder.symbolMask)] = UInt32(truncatingIfNeeded: length) &<< 16
                index &+= 1
                left &-= 1
            }
            length &-= 1
        }
        // Codewords go up in the symbols' order.
        var bits: UInt32 = 0
        index = 0
        while index < used {
            let symbol = Int(symbols[index])
            index &+= 1
            let length = codes[symbol] &>> 16
            let slot = Int(length & 15)
            let code = next[slot]
            next[slot] = code &+ 1
            codes[symbol] = code.bitReversed &>> (32 &- length) | length &<< 16
            bits &+= frequencies[symbol] &* length
        }
        return Alphabet(used: used, last: Int(symbols[used &- 1]), bits: Int(bits))
    }

    /// Sorts used symbols by frequency, then symbol, into `sorted` as `HuffmanCodeBuilder`'s nodes: a counting sort of
    /// frequencies below 63, and a heap sort of what's above.
    private static func sort(_ symbols: Span<UInt16>, _ frequencies: Span<UInt32>, into sorted: inout MutableSpan<UInt32>) {
        var places = InlineArray<64, UInt16>(repeating: 0)
        for index in symbols.indices {
            places[Int(min(frequencies[Int(symbols[index])], 63))] &+= 1
        }
        var place: UInt16 = 0
        for frequency in 0..<64 {
            let count = places[frequency]
            places[frequency] = place
            place &+= count
        }
        let frequentStart = Int(places[63])
        for index in symbols.indices {
            let symbol = symbols[index]
            let frequency = frequencies[Int(symbol)]
            let bucket = Int(min(frequency, 63))
            sorted[Int(places[bucket])] = UInt32(symbol) | frequency &<< HuffmanCodeBuilder.symbolBits
            places[bucket] &+= 1
        }
        HuffmanCodeBuilder.heapSort(&sorted, from: frequentStart, to: symbols.count)
    }

    // MARK: - The header

    /// The run-length items (RFC 1951, 3.2.7) and their code.
    private struct Items: ~Copyable, ~Escapable {
        var items: MutableSpan<UInt16>
        var count = 0
        var frequencies: InlineArray<19, UInt32> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]

        @_lifetime(copy items)
        init(_ items: consuming MutableSpan<UInt16>) { self.items = items }

        @inline(__always) @_lifetime(self: copy self)
        mutating func add(_ symbol: Int, extra: Int = 0) {
            frequencies[symbol] &+= 1
            items[count] = UInt16(truncatingIfNeeded: symbol | extra &<< 5)
            count &+= 1
        }

        @inline(__always) @_lifetime(self: copy self)
        mutating func addZeros(_ zeros: Int) {
            var left = zeros
            while left >= 11 {
                let count = min(left, 138)
                add(18, extra: count &- 11)
                left &-= count
            }
            if left >= 3 {
                add(17, extra: left &- 3)
                left = 0
            }
            while left > 0 {
                add(0)
                left &-= 1
            }
        }

        @inline(__always) @_lifetime(self: copy self)
        mutating func addRun(of length: Int, _ count: Int) {
            guard count > 0 else { return }
            add(length)
            var left = count &- 1
            while left >= 3 {
                let count = min(left, 6)
                add(16, extra: count &- 3)
                left &-= count
            }
            while left > 0 {
                add(length)
                left &-= 1
            }
        }
    }

    /// - Returns: The header's bits after the block's type.
    @inline(never)
    private mutating func buildHeader() -> Int {
        let frequencies: InlineArray<19, UInt32>
        do {
            let codes = codes.span
            let symbols = symbols.span
            var list = Items(items.mutableSpan)
            // The next place in the sequence of all lengths, and the run of equal ones up to it.
            var position = 0
            var runLength = 0
            var run = 0
            let distancePlace = literals.last &+ 1
            for index in 0..<(literals.used &+ distances.used) {
                let isDistance = index >= literals.used
                let entry = isDistance ? Self.distanceStart &+ index &- literals.used : index
                let symbol = Int(symbols[entry])
                let length = Int(codes[isDistance ? Self.distanceStart &+ symbol : symbol] &>> 16)
                let place = isDistance ? distancePlace &+ symbol : symbol
                if place != position || length != runLength {
                    list.addRun(of: runLength, run)
                    list.addZeros(place &- position)
                    runLength = length
                    run = 0
                }
                run &+= 1
                position = place &+ 1
            }
            list.addRun(of: runLength, run)
            itemCount = list.count
            frequencies = list.frequencies
        }
        do {
            var codes = codes.mutableSpan
            for symbol in 0..<19 {
                codes[Self.lengthStart &+ symbol] = 0
            }
        }
        lengths = buildCode(frequencies.span, start: Self.lengthStart, maximumLength: 7)
        let order = Deflate.codeLengthOrder
        var count = 19
        while count > 4 && codes.span[Self.lengthStart &+ Int(order[count &- 1])] == 0 {
            count &-= 1
        }
        codeLengthCount = count
        let extraBits = 2 &* frequencies[16] &+ 3 &* frequencies[17] &+ 7 &* frequencies[18]
        return 14 &+ 3 &* count &+ lengths.bits &+ Int(extraBits)
    }

    /// Writes the block's type (not final, dynamic codes) and header.
    @inline(never)
    func writeHeader(into room: inout MutableRawSpan, _ writer: MessageBitWriter) -> MessageBitWriter {
        var bits = writer
        let codes = codes.span.extracting(Self.lengthStart..<(Self.lengthStart &+ 19))
        let items = items.span.extracting(0..<itemCount)
        bits.add(
            0b100 | UInt64(literals.last &- 256) &<< 3 | UInt64(distances.last) &<< 8 | UInt64(codeLengthCount &- 4) &<< 13, bitCount: 17
        )
        bits.flush(into: &room)
        let order = Deflate.codeLengthOrder
        // 19 lengths of 3 bits: 57 at most, less than the 7 bits left take to 64 but one.
        for index in 0..<codeLengthCount {
            bits.add(UInt64(codes[Int(order[index])] &>> 16), bitCount: 3)
            if index == 9 { bits.flush(into: &room) }
        }
        bits.flush(into: &room)
        for index in items.indices {
            let item = Int(items[index])
            let symbol = item & 0x1F
            bits.add(code: codes[symbol])
            let extraBits = symbol < 16 ? 0 : symbol == 16 ? 2 : symbol == 17 ? 3 : 7
            bits.add(UInt64(item &>> 5), bitCount: extraBits)
            bits.flush(into: &room)
        }
        return bits
    }
}
