internal import Bytes

// Writing the meta-blocks `BrotliMetablock.swift` counts: clustering the literals' histograms into codes, the header
// (RFC 7932, 9.2), and the commands with their block switches.

/// Which code each type's contexts of literals use.
struct BrotliLiteralTrees {
    /// For each type and static context, its tree; `types * contexts` of them.
    var trees = InlineArray<247, UInt8>(repeating: 0)
    var count = 1
    /// Where each tree's counts are: its histogram's index among the types' contexts.
    var histograms = InlineArray<48, UInt8>(repeating: 0)

    static var unused: UInt8 { 255 }
}

extension BrotliEngine {
    /// The most bytes a header takes before its commands: each code's description at most 5 bits a symbol and 10 bytes more (48 literal trees,
    /// 16 of commands, 16 of distances), the context maps (at most 1,280 entries of 21 bits), and the block switches' codes.
    static var maximumHeader: Int { 22 << 10 }

    /// The literals' histograms (each type's contexts) clustered into codes: each joins the cluster that saves the most bits, if any does, code
    /// descriptions included; then clusters join each other while that saves. Trees are numbered by first use, which the context map codes best.
    private static func clusterLiterals(_ splitter: BrotliBlockSplitter) -> BrotliLiteralTrees {
        let contexts = splitter.width / 256
        let histogramCount = splitter.typeCount &* contexts
        var result = BrotliLiteralTrees()
        var costs = InlineArray<48, Float>(repeating: 0)
        var clusters = 0
        // Unsafe, in this function: histograms by index. Safe: `index` is below `types * contexts`, whose counts the splitter's region holds.
        @inline(__always)
        func counts(_ index: Int) -> UnsafeMutablePointer<UInt32> { unsafe splitter.histograms + index &* 256 }
        for index in 0..<histogramCount {
            let cost = unsafe BrotliHistogram.codedBits(counts(index), count: 256)
            guard cost > 0 else {
                result.trees[index] = BrotliLiteralTrees.unused
                continue
            }
            var best = -1
            var bestChange = clusters < BrotliMetablockWorkspace.literalTrees ? 0 : Float.infinity
            var bestCost: Float = 0
            for cluster in 0..<clusters {
                let joined = unsafe BrotliHistogram.codedBits(counts(index), plus: counts(Int(result.histograms[cluster])), count: 256)
                let change = joined - cost - costs[cluster]
                if change < bestChange {
                    bestChange = change
                    bestCost = joined
                    best = cluster
                }
            }
            if best >= 0 {
                unsafe BrotliHistogram.add(counts(index), to: counts(Int(result.histograms[best])), count: 256)
                costs[best] = bestCost
                result.trees[index] = UInt8(truncatingIfNeeded: best)
            } else {
                result.histograms[clusters] = UInt8(truncatingIfNeeded: index)
                costs[clusters] = cost
                result.trees[index] = UInt8(truncatingIfNeeded: clusters)
                clusters &+= 1
            }
        }
        // Clusters that grew alike.
        var target = 0
        while target < clusters {
            var other = target &+ 1
            while other < clusters {
                let joined = unsafe BrotliHistogram.codedBits(counts(Int(result.histograms[target])), plus: counts(Int(result.histograms[other])), count: 256)
                guard joined < costs[target] + costs[other] else {
                    other &+= 1
                    continue
                }
                unsafe BrotliHistogram.add(counts(Int(result.histograms[other])), to: counts(Int(result.histograms[target])), count: 256)
                costs[target] = joined
                let moved = clusters &- 1
                for index in 0..<histogramCount where result.trees[index] != BrotliLiteralTrees.unused {
                    if Int(result.trees[index]) == other {
                        result.trees[index] = UInt8(truncatingIfNeeded: target)
                    } else if Int(result.trees[index]) == moved {
                        result.trees[index] = UInt8(truncatingIfNeeded: other)
                    }
                }
                result.histograms[other] = result.histograms[moved]
                costs[other] = costs[moved]
                clusters = moved
                other = target &+ 1
            }
            target &+= 1
        }
        // Numbered by first use in the context map; contexts without literals repeat the tree before them.
        var numbers = InlineArray<48, UInt8>(repeating: BrotliLiteralTrees.unused)
        let histograms = result.histograms
        var next = 0
        var previous: UInt8 = 0
        for type in 0..<splitter.typeCount {
            for context in 0..<64 where contexts > 1 || context == 0 {
                let index = type &* contexts &+ (contexts > 1 ? Int(BrotliMetablockWorkspace.staticContexts[context]) : 0)
                let tree = result.trees[index]
                // (`0x80` marks an entry already numbered.)
                if tree == BrotliLiteralTrees.unused {
                    result.trees[index] = previous | 0x80
                } else if tree & 0x80 == 0 {
                    if numbers[Int(tree)] == BrotliLiteralTrees.unused {
                        numbers[Int(tree)] = UInt8(truncatingIfNeeded: next)
                        result.histograms[next] = histograms[Int(tree)]
                        next &+= 1
                    }
                    result.trees[index] = numbers[Int(tree)] | 0x80
                }
                previous = result.trees[index] & 0x7F
            }
        }
        for index in 0..<histogramCount {
            result.trees[index] &= 0x7F
        }
        result.count = max(next, 1)
        return result
    }

    /// Google's `BrotliOptimizeHuffmanCountsForRle`: evens out counts that hardly differ, so that their code's lengths come in runs.
    static func smoothCounts(_ counts: inout MutableSpan<UInt32>) {
        var length = counts.count
        var used = 0
        var smallest = UInt32.max
        for index in 0..<length where counts[index] != 0 {
            used &+= 1
            smallest = min(smallest, counts[index])
        }
        guard used >= 16 else { return }
        while counts[length &- 1] == 0 {
            length &-= 1
        }
        if smallest < 4 && length &- used < 6 {
            for index in 1..<(length &- 1) where counts[index] == 0 && counts[index &- 1] != 0 && counts[index &+ 1] != 0 {
                counts[index] = 1
            }
        }
        guard used >= 28 else { return }
        // The runs there already: 5 zeros or more, 7 equal counts or more.
        var isRun = InlineArray<704, Bool>(repeating: false)
        var start = 0
        for index in 1...length where index == length || counts[index] != counts[start] {
            if index &- start >= (counts[start] == 0 ? 5 : 7) {
                for position in start..<index {
                    isRun[position] = true
                }
            }
            start = index
        }
        // Strides of counts near their mean (24.8 fixed point), replaced by it.
        let streakLimit = 1240
        @inline(__always)
        func count(_ index: Int) -> Int { index < length ? Int(counts[index]) : 0 }
        var stride = 0
        var limit = 256 &* (count(0) &+ count(1) &+ count(2)) / 3 &+ 420
        var sum = 0
        for index in 0...length {
            let isEnd = index == length || isRun[index] || (index != 0 && isRun[index &- 1])
            if isEnd || abs(256 &* count(index) &- limit) >= streakLimit {
                if stride >= 4 || (stride >= 3 && sum == 0) {
                    let mean = sum == 0 ? 0 : max((sum &+ stride / 2) / stride, 1)
                    for position in (index &- stride)..<index {
                        counts[position] = UInt32(truncatingIfNeeded: mean)
                    }
                }
                stride = 0
                sum = 0
                limit = index &+ 2 < length
                    ? 256 &* (count(index) &+ count(index &+ 1) &+ count(index &+ 2)) / 3 &+ 420
                    : 256 &* count(index)
            }
            stride &+= 1
            if index < length {
                sum &+= count(index)
                if stride >= 4 { limit = (256 &* sum &+ stride / 2) / stride }
                if stride == 4 { limit &+= 120 }
            }
        }
    }

    /// NBLTYPES or NTREES (RFC 7932, 9.2): 1 through 256.
    private static func writeCount(_ count: Int, to writer: inout BitWriter) {
        let value = count &- 1
        guard value > 0 else {
            writer.add(0, bitCount: 1)
            return
        }
        let bits = 63 &- value.leadingZeroBitCount
        writer.add(UInt64(1 | bits &<< 1), bitCount: 4)
        writer.add(UInt64(value &- 1 &<< bits), bitCount: bits)
    }

    /// The code of a block's length, and its extra bits.
    private static func blockLengthSymbol(_ length: Int) -> Int {
        var symbol = length >= 177 ? (length >= 753 ? 20 : 14) : (length >= 41 ? 7 : 0)
        while symbol < 25 && length >= Int(Brotli.blockCountBases[symbol &+ 1]) {
            symbol &+= 1
        }
        return symbol
    }

    /// A category's block types, the codes of its switches, and its first block's length. Leaves each switch's bits in `switches`.
    ///
    /// - Returns: The bits the switches take in the data.
    private static func writeBlockSplit(_ splitter: BrotliBlockSplitter, to writer: inout BitWriter) -> Int {
        writeCount(splitter.typeCount, to: &writer)
        // Unsafe, in this function: flushes as the other headers' (`maximumHeader`), and the blocks' types, lengths, and switches by index.
        // Safe: indices are below `blockCount`, which the regions hold.
        unsafe writer.unsafeFlush()
        guard splitter.isSplit else { return 0 }
        var typeCounts = InlineArray<21, UInt32>(repeating: 0)
        var lengthCounts = InlineArray<26, UInt32>(repeating: 0)
        // The type codes: 0 the type before last, 1 the one after the last, or a type plus 2. A stream's last two are 1 and 0.
        var last = 1
        var beforeLast = 0
        for block in 0..<splitter.blockCount {
            let type = unsafe Int(splitter.types[block])
            let code = type == last &+ 1 ? 1 : type == beforeLast ? 0 : type &+ 2
            beforeLast = last
            last = type
            if block > 0 { typeCounts[code] &+= 1 }
            lengthCounts[blockLengthSymbol(unsafe Int(splitter.lengths[block]))] &+= 1
            unsafe splitter.switches[block] = UInt64(code)
        }
        var typeCodes = BrotliCode<21>()
        var lengthCodes = BrotliCode<26>()
        typeCodes.build(typeCounts.span, maximumLength: 15)
        lengthCodes.build(lengthCounts.span, maximumLength: 15)
        typeCodes.store(alphabet: splitter.typeCount &+ 2, to: &writer)
        lengthCodes.store(to: &writer)
        var total = 0
        for block in 0..<splitter.blockCount {
            let code = unsafe Int(splitter.switches[block])
            let length = unsafe Int(splitter.lengths[block])
            let symbol = blockLengthSymbol(length)
            let extraBits = Int(Brotli.blockCountExtraBits[symbol])
            let lengthBits = Int(lengthCodes.lengths[symbol])
            let value = UInt64(lengthCodes.codewords[symbol]) | UInt64(length &- Int(Brotli.blockCountBases[symbol])) &<< UInt64(lengthBits)
            if block == 0 {
                writer.add(value, bitCount: lengthBits &+ extraBits)
                unsafe writer.unsafeFlush()
            } else {
                // At most 15 + 15 + 24 bits, below the count in the top byte.
                let typeBits = Int(typeCodes.lengths[code])
                let count = typeBits &+ lengthBits &+ extraBits
                unsafe splitter.switches[block] = UInt64(typeCodes.codewords[code]) | value &<< UInt64(typeBits) | UInt64(count) &<< 56
                total &+= count
            }
        }
        return total
    }

    /// A context map (RFC 7932, 7.3): `entry(index)` for each of `count`, trees numbered by first use, moved to front, zeros in runs.
    @inline(__always)
    private static func writeContextMap(count: Int, trees: Int, to writer: inout BitWriter, _ entry: (Int) -> UInt8) {
        writeCount(trees, to: &writer)
        // Unsafe: unchecked flushes. Safe: the header's room (`maximumHeader`).
        unsafe writer.unsafeFlush()
        guard trees > 1 else { return }
        // At most 16 types of 64 contexts... (literals: 9 types; distances: 16 types of 4 contexts).
        var values = InlineArray<1216, UInt8>(repeating: 0)
        var order = InlineArray<48, UInt8>(repeating: 0)
        for tree in 0..<48 {
            order[tree] = UInt8(truncatingIfNeeded: tree)
        }
        var longestRun = 0
        var run = 0
        for index in 0..<count {
            let tree = entry(index)
            var rank = 0
            while order[rank] != tree {
                rank &+= 1
            }
            var position = rank
            while position > 0 {
                order[position] = order[position &- 1]
                position &-= 1
            }
            order[0] = tree
            values[index] = UInt8(truncatingIfNeeded: rank)
            run = rank == 0 ? run &+ 1 : 0
            longestRun = max(longestRun, run)
        }
        // RLEMAX: runs of 2^k zeros and up to 2^k - 1 more, k to 6 as Google's.
        let maximumPrefix = longestRun > 0 ? min(63 &- longestRun.leadingZeroBitCount, 6) : 0
        var symbols = InlineArray<1216, UInt8>(repeating: 0)
        var extras = InlineArray<1216, UInt8>(repeating: 0)
        var symbolCount = 0
        var counts = InlineArray<64, UInt32>(repeating: 0)
        var index = 0
        while index < count {
            var symbol = Int(values[index])
            var extra = 0
            if symbol != 0 {
                symbol &+= maximumPrefix
                index &+= 1
            } else {
                var length = 1
                while index &+ length < count && values[index &+ length] == 0 && length < (2 &<< maximumPrefix) &- 1 {
                    length &+= 1
                }
                index &+= length
                symbol = 63 &- length.leadingZeroBitCount
                extra = length &- 1 &<< symbol
            }
            symbols[symbolCount] = UInt8(truncatingIfNeeded: symbol)
            extras[symbolCount] = UInt8(truncatingIfNeeded: extra)
            counts[symbol] &+= 1
            symbolCount &+= 1
        }
        if maximumPrefix > 0 {
            writer.add(UInt64(1 | (maximumPrefix &- 1) &<< 1), bitCount: 5)
        } else {
            writer.add(0, bitCount: 1)
        }
        var codes = BrotliCode<64>()
        codes.build(counts.span, maximumLength: 15)
        codes.store(alphabet: trees &+ maximumPrefix, to: &writer)
        for index in 0..<symbolCount {
            let symbol = Int(symbols[index])
            writer.add(UInt64(codes.codewords[symbol]), bitCount: Int(codes.lengths[symbol]))
            if symbol > 0 && symbol <= maximumPrefix { writer.add(UInt64(extras[index]), bitCount: symbol) }
            unsafe writer.unsafeFlush()
        }
        writer.add(1, bitCount: 1) // IMTF: the decoder undoes the move to front.
    }

    /// Builds the code for `counts`, writes its description, and leaves `length << 16 | codeword` for each symbol in `codes`.
    ///
    /// - Returns: The bits its symbols take in the data.
    @inline(never)
    private static func writeCode<let size: Int>(
        _ counts: UnsafeMutablePointer<UInt32>, _ codes: UnsafeMutablePointer<UInt32>, _ code: inout BrotliCode<size>, to writer: inout BitWriter
    ) -> Int {
        // Unsafe: spans over `size` counts, and stores of `size` codes. Safe: the callers' histograms and codes have that many.
        var smoothed = InlineArray<size, UInt32>(repeating: 0)
        for symbol in 0..<size {
            smoothed[symbol] = unsafe counts[symbol]
        }
        var span = smoothed.mutableSpan
        smoothCounts(&span)
        code.build(smoothed.span, maximumLength: 15)
        code.store(to: &writer)
        var bits = 0
        for symbol in 0..<size {
            let length = UInt32(code.lengths[symbol])
            unsafe codes[symbol] = length &<< 16 | (length == 0 ? 0 : code.codewords[symbol])
            unsafe bits &+= Int(counts[symbol]) &* Int(length)
        }
        return bits
    }

    /// Counts the commands' symbols into blocks. `commands`' last symbol is already its command's.
    ///
    /// - Returns: The bits of the commands' and distances' extra bits.
    @inline(never)
    private static func countSymbols(
        _ buffer: RawSpan, from start: Int, _ commands: Span<BrotliCommand>, contextOffsets: UnsafePointer<UInt16>, contextRows: UnsafePointer<UInt16>,
        literals: inout BrotliBlockSplitter, commands commandBlocks: inout BrotliBlockSplitter, distances: inout BrotliBlockSplitter
    ) -> Int {
        // Unsafe, in this function: counting by pointer. Safe: a literal is a byte and its context's offset at most 12 * 256, a command's symbol
        // below 704, a distance's below 64, each within its category's set; `contextOffsets` has 1,024 entries for a class (0 to 3) times 256
        // plus a byte, `contextRows` 256. Input bytes are those of the meta-block, and the two before it.
        let hasContexts = literals.width > 256
        var position = start
        var extraBits = 0
        var literalCounts = unsafe literals.current
        var literalRoom = literals.target
        var commandCounts = unsafe commandBlocks.current
        var commandRoom = commandBlocks.target
        var distanceCounts = unsafe distances.current
        var distanceRoom = distances.target
        for index in commands.indices {
            let command = commands[index]
            let symbol = Int(command.symbol)
            unsafe commandCounts[symbol] &+= 1
            commandRoom &-= 1
            if commandRoom == 0 {
                commandBlocks.finishBlock(length: commandBlocks.target)
                unsafe commandCounts = commandBlocks.current
                commandRoom = commandBlocks.target
            }
            var run = Int(command.insert)
            if run > 0 {
                var previous = position > 0 ? Int(WordReads.byte(buffer, position &- 1)) : 0
                var row = position > 1 ? unsafe Int(contextRows[Int(WordReads.byte(buffer, position &- 2))]) : unsafe Int(contextRows[0])
                while run > 0 {
                    let count = min(run, literalRoom)
                    let end = position &+ count
                    if hasContexts {
                        while position < end {
                            let literal = Int(WordReads.byte(buffer, position))
                            unsafe literalCounts[Int(contextOffsets[row | previous]) &+ literal] &+= 1
                            unsafe row = Int(contextRows[previous])
                            previous = literal
                            position &+= 1
                        }
                    } else {
                        while position < end {
                            unsafe literalCounts[Int(WordReads.byte(buffer, position))] &+= 1
                            position &+= 1
                        }
                    }
                    run &-= count
                    literalRoom &-= count
                    if literalRoom == 0 {
                        literals.finishBlock(length: literals.target)
                        unsafe literalCounts = literals.current
                        literalRoom = literals.target
                    }
                }
            }
            position &+= Int(command.copy)
            if command.copy > 0 && symbol >= 128 {
                let distance = distanceSymbol(Int(command.distanceCode))
                extraBits &+= distance.extraBits
                unsafe distanceCounts[distance.symbol] &+= 1
                distanceRoom &-= 1
                if distanceRoom == 0 {
                    distances.finishBlock(length: distances.target)
                    unsafe distanceCounts = distances.current
                    distanceRoom = distances.target
                }
            }
        }
        if literalRoom < literals.target || literals.blockCount == 0 { literals.finishBlock(length: max(literals.target &- literalRoom, 1)) }
        if commandRoom < commandBlocks.target || commandBlocks.blockCount == 0 { commandBlocks.finishBlock(length: max(commandBlocks.target &- commandRoom, 1)) }
        if distanceRoom < distances.target || distances.blockCount == 0 { distances.finishBlock(length: max(distances.target &- distanceRoom, 1)) }
        return extraBits
    }

    /// Writes the meta-block of `buffer[start..<end]` from the parsed commands, with block types and literal contexts; or
    /// uncompressed, if that's smaller.
    ///
    /// - Returns: Whether it was written compressed (with the commands).
    mutating func writeSplitMetablock(_ buffer: RawSpan, from start: Int, to end: Int, commandCount parsedCount: Int) -> Bool {
        let length = end &- start
        guard length > 0 else { return true }
        guard Self.shouldCompress(buffer, from: start, to: end, commands.span.extracting(0..<parsedCount), piece: 64 << 10) else {
            writeUncompressedMetablock(buffer, from: start, to: end)
            return false
        }
        // The last command has no copy: its insert-and-copy symbol still has to be coded, for a copy of 2 that the meta-block ends before.
        var commandCount = parsedCount
        do {
            var list = commands.mutableSpan
            let insert = Int(list[commandCount &- 1].insert)
            if insert == 0 {
                commandCount &-= 1
            } else {
                list[commandCount &- 1].symbol = Self.command(insert: insert, copy: 2, distanceCode: 0).symbol
            }
        }
        typealias Workspace = BrotliMetablockWorkspace
        // Unsafe, in this function: the workspace's regions by its layout's offsets, and the trees' codes in them. Safe: the layout holds them, trees and types are below its limits,
        // and `self` keeps the workspace.
        let base = unsafe metablock.prepare()
        let contextOffsets = unsafe UnsafePointer((base + Workspace.contextOffsets).assumingMemoryBound(to: UInt16.self))
        let contextRows = unsafe UnsafePointer((base + Workspace.contextRows).assumingMemoryBound(to: UInt16.self))
        // Contexts cost as much again for a few hundred literals as their codes save.
        var literalCount = 0
        for index in 0..<commandCount {
            literalCount &+= Int(commands.span[index].insert)
        }
        let usesContexts = literalCount >= 600
        var literals = unsafe BrotliBlockSplitter(
            base, category: 0, histograms: Workspace.literalHistograms, width: usesContexts ? Workspace.literalWidth : 256, alphabet: 256,
            maximumTypes: Workspace.literalTypes, minimumBlock: usesContexts ? 4096 : 1024, threshold: 400
        )
        var commandBlocks = unsafe BrotliBlockSplitter(
            base, category: 1, histograms: Workspace.commandHistograms, width: Workspace.commandWidth, alphabet: Workspace.commandWidth,
            maximumTypes: Workspace.commandTypes, minimumBlock: 1024, threshold: 500
        )
        var distances = unsafe BrotliBlockSplitter(
            base, category: 2, histograms: Workspace.distanceHistograms, width: Workspace.distanceWidth, alphabet: Workspace.distanceWidth,
            maximumTypes: Workspace.distanceTypes, minimumBlock: 1024, threshold: 400
        )
        var dataBits = unsafe Self.countSymbols(
            buffer, from: start, commands.span.extracting(0..<commandCount), contextOffsets: contextOffsets, contextRows: contextRows,
            literals: &literals, commands: &commandBlocks, distances: &distances
        )
        let trees = Self.clusterLiterals(literals)
        let contexts = literals.width / 256
        if trees.count == 1 { literals.joinBlocks() }

        // The header. Nothing before `stagingEnd` changes, so a meta-block that turns out larger than the data is forgotten by not moving it.
        precondition(staging.count &- stagingEnd >= Self.maximumHeader, "No room for a Brotli meta-block's header")
        let room = staging.count
        var span = staging.mutableSpan
        var writer = BitWriter(MutableRawSpan(mutating: &span), byteOffset: stagingEnd, bits: pendingBits, bitCount: pendingBitCount)
        let firstBit = writer.bitPosition
        Self.writeMetablockLength(length, isUncompressed: false, to: &writer)
        dataBits &+= Self.writeBlockSplit(literals, to: &writer)
        dataBits &+= Self.writeBlockSplit(commandBlocks, to: &writer)
        dataBits &+= Self.writeBlockSplit(distances, to: &writer)
        writer.add(0, bitCount: 6) // NPOSTFIX 0, NDIRECT 0.
        for _ in 0..<literals.typeCount {
            writer.add(UInt64(contexts > 1 ? Workspace.contextMode : 0), bitCount: 2)
        }
        unsafe writer.unsafeFlush()
        Self.writeContextMap(count: literals.typeCount &* 64, trees: trees.count, to: &writer) { index in
            trees.trees[(index &>> 6) &* contexts &+ (contexts > 1 ? Int(Workspace.staticContexts[index & 63]) : 0)]
        }
        Self.writeContextMap(count: distances.typeCount &* 4, trees: distances.typeCount, to: &writer) { UInt8(truncatingIfNeeded: $0 &>> 2) }
        let literalCodes = unsafe (base + Workspace.literalCodes).assumingMemoryBound(to: UInt32.self)
        let commandCodes = unsafe (base + Workspace.commandCodes).assumingMemoryBound(to: UInt32.self)
        let distanceCodes = unsafe (base + Workspace.distanceCodes).assumingMemoryBound(to: UInt32.self)
        var literalCode = BrotliCode<256>()
        for tree in 0..<trees.count {
            unsafe dataBits &+= Self.writeCode(literals.histograms + Int(trees.histograms[tree]) &* 256, literalCodes + tree &* 256, &literalCode, to: &writer)
        }
        var commandCode = BrotliCode<704>()
        for type in 0..<commandBlocks.typeCount {
            let counts = unsafe commandBlocks.set(type)
            unsafe dataBits &+= Self.writeCode(counts, commandCodes + type &* 704, &commandCode, to: &writer) &+ Self.extraBits(counts)
        }
        var distanceCode = BrotliCode<64>()
        for type in 0..<distances.typeCount {
            unsafe dataBits &+= Self.writeCode(distances.set(type), distanceCodes + type &* 64, &distanceCode, to: &writer)
        }
        // All of it against the data stored (a header of 3 to 4 bytes, and a byte's padding).
        if writer.bitPosition &- firstBit &+ dataBits >= (length &+ 4) &* 8 {
            writeUncompressedMetablock(buffer, from: start, to: end)
            return false
        }
        // (Not the same as room for the data: the last copy may be up to `maximumCopy` long.)
        precondition((writer.bitPosition &+ dataBits) / 8 &+ 2 &* BitWriter.slack <= room, "No room for a Brotli meta-block")
        unsafe Self.writeSplitCommands(
            buffer, from: start, commands.span.extracting(0..<commandCount), contextOffsets: contextOffsets, contextRows: contextRows, trees: trees,
            literals: literals, commands: commandBlocks, distances: distances,
            literalCodes: literalCodes, commandCodes: commandCodes, distanceCodes: distanceCodes, to: &writer
        )
        stagingEnd = writer.byteOffset
        pendingBits = writer.pendingBits
        pendingBitCount = writer.pendingBitCount
        return true
    }

    /// The commands' lengths' extra bits.
    private static func extraBits(_ counts: UnsafePointer<UInt32>) -> Int {
        var bits = 0
        for cell in 0..<11 {
            let insertCode = Int(Brotli.cellInsertCodes[cell])
            let copyCode = Int(Brotli.cellCopyCodes[cell])
            for index in 0..<64 {
                // Unsafe: an unchecked read. Safe: 11 cells of 64 symbols are the alphabet.
                let count = unsafe Int(counts[cell &* 64 &+ index])
                bits &+= count &* (Int(Brotli.insertExtraBits[insertCode &+ index &>> 3]) &+ Int(Brotli.copyExtraBits[copyCode &+ index & 7]))
            }
        }
        return bits
    }

    /// Writes the commands, as `writeCommands`, each category's block switches where its blocks end.
    @inline(never)
    private static func writeSplitCommands(
        _ buffer: RawSpan, from start: Int, _ commands: Span<BrotliCommand>, contextOffsets: UnsafePointer<UInt16>, contextRows: UnsafePointer<UInt16>,
        trees: BrotliLiteralTrees, literals: BrotliBlockSplitter, commands commandBlocks: BrotliBlockSplitter, distances: BrotliBlockSplitter,
        literalCodes: UnsafePointer<UInt32>, commandCodes: UnsafePointer<UInt32>, distanceCodes: UnsafePointer<UInt32>, to writer: inout BitWriter
    ) {
        // Unsafe, in this function: unchecked flushes, and codes by pointer. Safe: the caller found that these commands take less than the data, for
        // which the staging buffer has room; symbols are below their alphabets, as when they were counted, and blocks below their
        // counts: each category's lengths add up to its symbols.
        let contexts = literals.width / 256
        let hasContexts = contexts > 1 && trees.count > 1
        // The current block type's trees: each context's codes, 256 apart.
        var treeCodes = unsafe InlineArray<16, UnsafePointer<UInt32>>(repeating: literalCodes)
        @inline(__always)
        func selectTrees(_ type: Int) {
            for context in 0..<contexts {
                unsafe treeCodes[context] = literalCodes + Int(trees.trees[type &* contexts &+ context]) &* 256
            }
        }
        var literalBlock = 0
        var literalRoom = unsafe Int(literals.lengths[0])
        selectTrees(unsafe Int(literals.types[0]))
        var commandBlock = 0
        var commandRoom = unsafe Int(commandBlocks.lengths[0])
        var currentCommandCodes = unsafe commandCodes + Int(commandBlocks.types[0]) &* 704
        var distanceBlock = 0
        var distanceRoom = unsafe Int(distances.lengths[0])
        var currentDistanceCodes = unsafe distanceCodes + Int(distances.types[0]) &* 64

        @inline(__always)
        func add(_ code: UInt32) {
            writer.add(UInt64(code & 0xFFFF), bitCount: Int(code &>> 16))
        }
        @inline(__always)
        func addSwitch(_ bits: UInt64) {
            writer.add(bits & 0x00FF_FFFF_FFFF_FFFF, bitCount: Int(bits &>> 56))
            unsafe writer.unsafeFlush()
        }

        var position = start
        for index in commands.indices {
            let command = commands[index]
            let insert = Int(command.insert)
            let copy = Int(command.copy)
            let symbol = Int(command.symbol)
            if commandRoom == 0 {
                commandBlock &+= 1
                unsafe addSwitch(commandBlocks.switches[commandBlock])
                unsafe commandRoom = Int(commandBlocks.lengths[commandBlock])
                unsafe currentCommandCodes = commandCodes + Int(commandBlocks.types[commandBlock]) &* 704
            }
            commandRoom &-= 1
            let cell = symbol &>> 6
            let insertCode = Int(Brotli.cellInsertCodes[cell]) &+ (symbol &>> 3 & 7)
            let copyCode = Int(Brotli.cellCopyCodes[cell]) &+ (symbol & 7)
            add(unsafe currentCommandCodes[symbol])
            writer.add(UInt64(insert &- Int(Brotli.insertBases[insertCode])), bitCount: Int(Brotli.insertExtraBits[insertCode]))
            unsafe writer.unsafeFlush()
            let copyValue = copy == 0 ? 0 : copy &+ Int(command.wordExcess) &- Int(Brotli.copyBases[copyCode])
            writer.add(UInt64(copyValue), bitCount: Int(Brotli.copyExtraBits[copyCode]))
            unsafe writer.unsafeFlush()
            var run = insert
            if run > 0 {
                var previous = position > 0 ? Int(WordReads.byte(buffer, position &- 1)) : 0
                var row = position > 1 ? unsafe Int(contextRows[Int(WordReads.byte(buffer, position &- 2))]) : unsafe Int(contextRows[0])
                while run > 0 {
                    if literalRoom == 0 {
                        literalBlock &+= 1
                        unsafe addSwitch(literals.switches[literalBlock])
                        unsafe literalRoom = Int(literals.lengths[literalBlock])
                        selectTrees(unsafe Int(literals.types[literalBlock]))
                    }
                    let count = min(run, literalRoom)
                    run &-= count
                    literalRoom &-= count
                    let end = position &+ count
                    if hasContexts {
                        // At most 15 bits each, 3 between flushes.
                        @inline(__always)
                        func addLiteral() {
                            let literal = Int(WordReads.byte(buffer, position))
                            let codes = unsafe treeCodes[Int(contextOffsets[row | previous]) &>> 8]
                            add(unsafe codes[literal])
                            unsafe row = Int(contextRows[previous])
                            previous = literal
                            position &+= 1
                        }
                        while position &+ 3 <= end {
                            addLiteral()
                            addLiteral()
                            addLiteral()
                            unsafe writer.unsafeFlush()
                        }
                        while position < end {
                            addLiteral()
                        }
                    } else {
                        let codes = unsafe treeCodes[0]
                        while position &+ 3 <= end {
                            add(unsafe codes[Int(WordReads.byte(buffer, position))])
                            add(unsafe codes[Int(WordReads.byte(buffer, position &+ 1))])
                            add(unsafe codes[Int(WordReads.byte(buffer, position &+ 2))])
                            unsafe writer.unsafeFlush()
                            position &+= 3
                        }
                        while position < end {
                            add(unsafe codes[Int(WordReads.byte(buffer, position))])
                            position &+= 1
                        }
                        previous = Int(WordReads.byte(buffer, end &- 1))
                    }
                    unsafe writer.unsafeFlush()
                }
            }
            guard copy > 0 else { break }
            position &+= copy
            if symbol >= 128 {
                if distanceRoom == 0 {
                    distanceBlock &+= 1
                    unsafe addSwitch(distances.switches[distanceBlock])
                    unsafe distanceRoom = Int(distances.lengths[distanceBlock])
                    unsafe currentDistanceCodes = distanceCodes + Int(distances.types[distanceBlock]) &* 64
                }
                distanceRoom &-= 1
                let (distanceSymbol, extraBits, extra) = distanceSymbol(Int(command.distanceCode))
                add(unsafe currentDistanceCodes[distanceSymbol])
                writer.add(UInt64(extra), bitCount: extraBits)
                unsafe writer.unsafeFlush()
            }
        }
    }
}
