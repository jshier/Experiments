internal import Bytes

/// `JSONIndexer`'s checks and nodes, for a whole text that isn't short, each of its steps in a loop of its own over 1 KB.
///
/// A block takes some 450 instructions whatever is in it, in one chain from its bytes to its nodes: all in one loop, hardly two blocks fit into what a core looks ahead (about 630 instructions on
/// an M1), so the time was the chain's, and the state of all the steps didn't fit into the registers. A step's loop is short enough for its blocks to overlap. And a step can leave out blocks that
/// have nothing for it: those inside of a string, those without a number or a word, and for what follows what all gaps, if a chunk has no blanks.
///
/// Up to 1.5 times as fast as one loop, by 1.2 in the middle; 5% slower where every block has something of everything. Texts below 256 bytes, where nothing overlaps, are left to the one loop, and so is a check without nodes: that has less to spill, and gains on some texts what it loses on others.
enum JSONPasses {
    /// From 256 bytes on, where there are the instructions for it: lookups in a table by 16 bytes at once.
    @inline(__always)
    static func isFaster(for text: RawSpan) -> Bool { ByteLanes.isLookupVectorized && text.byteCount >= 256 }

    /// Blocks in a chunk: their masks are two times 1,024 bytes, as much as `withUnsafeTemporaryAllocation` takes from the stack.
    private static var chunk: Int { 16 }

    // What a byte is, by its lower and its upper half: a quote, a backslash, an opening and a closing bracket, a colon, a comma, a space, another blank.
    @inline(__always) private static var lowKinds: SIMD16<UInt8> { SIMD16(0x40, 0, 0x01, 0, 0, 0, 0, 0, 0, 0x80, 0x90, 0x04, 0x22, 0x88, 0, 0) }
    @inline(__always) private static var highKinds: SIMD16<UInt8> { SIMD16(0x80, 0, 0x61, 0x10, 0, 0x0E, 0, 0x0C, 0, 0, 0, 0, 0, 0, 0, 0) }

    /// As `JSONIndexer.indexShort`, and looks for bytes that aren't ASCII on the way: going through all of the text first takes 3% longer.
    ///
    /// - Parameter asciiEnd: Set to a place before which everything is ASCII, and to the text's length if all of it is.
    /// - Precondition: Unsafe: as there, and ``isFaster(for:)``; `maximumDepth` is at most `JSONIndexer.maximumDepth`.
    // (One function, with all state in locals: with a step's state in a structure that others see it was 5% to 10% slower.)
    @unsafe @inline(never)
    static func index(_ text: RawSpan, maximumDepth: Int, maximumNodeCount: Int, into nodes: UnsafeMutablePointer<JSONNode>, asciiEnd: inout Int) -> Int? {
        let count = text.byteCount
        precondition(count >= 72, "too short a text")
        asciiEnd = count
        guard let first = text.firstByteOffset(where: { !$0.jsonBlanks }), text.byte(at: first) | 0x20 == UInt8(ascii: "{") else { return nil }

        return text.withUnsafeBytes { bytes -> Int? in
            // The last blocks are read from a copy with blanks after them: a block and the 8 bytes a word is read with have to be there.
            // Unsafe, all of this closure: loads through a pointer into the text, and stores through `nodes` and into memory of its own. Safe: blocks are read while 72 bytes are left, and then
            // from the copy, whose 136 bytes have room for the at most 71 that are left and a block of blanks after them. The last 136 bytes have room for 17 stacks, and one is only saved for
            // each 63 of the at most `maximumDepth` levels, and read after that. A chunk has at most as many blocks as the two buffers have room for.
            // The nodes' room is the precondition; a block has 64 at most, and none is begun with more than `nodeLimit`. They're written before what follows what is checked, so this holds for any
            // text: starts and ends take turns (quotes do, a scalar's do, and a bracket is both), as long as no scalar ends where a bracket opens, which is refused. So the ends are at most one
            // behind the starts, a container's node has its end's place when it's opened, and nothing is written there again but its link. Links are followed only for a bracket that closes one
            // that's open, by the same steps as the stack.
            let base = unsafe bytes.baseAddress.unsafelyUnwrapped, tailStart = (count &- 72) & ~63 &+ 64
            return withUnsafeTemporaryAllocation(byteCount: 272, alignment: 16) { memory -> Int? in
                withUnsafeTemporaryAllocation(of: JSONStringMasks.self, capacity: chunk) { stringMasks -> Int? in
                    withUnsafeTemporaryAllocation(of: JSONStructureMasks.self, capacity: chunk) { structureMasks -> Int? in
                        let copy = unsafe memory.baseAddress.unsafelyUnwrapped, savedStacks = unsafe (copy + 136).bindMemory(to: UInt64.self, capacity: 17)
                        let strings = unsafe stringMasks.baseAddress.unsafelyUnwrapped, marks = unsafe structureMasks.baseAddress.unsafelyUnwrapped
                        var source = unsafe base, offset = 0, limit = tailStart

                        var isInString: UInt64 = 0, plainStrings = RunScan(), escapes = JSONEscapeStep(), lateError: UInt64 = 0
                        var numbers = JSONNumberStep(), grammar = JSONGrammarStep()
                        // Brackets: a bit for each open one, 1 for an object, the innermost lowest, below a 1 that marks the stack's end.
                        var stack: UInt64 = 1, isInObject: UInt64 = ~0, depth = 0, savedCount = 0
                        // (In a wrong text there may be more nodes to a byte until that's found.)
                        let nodeLimit = min(maximumNodeCount, count / 2 &+ min(maximumDepth, count))
                        var startCount = 0, endCount = 0, container: UInt32 = 0
                        // `counted`: the places in the root's last block up to its end.
                        var rootEnd = -1, counted: UInt64 = ~0

                        while rootEnd < 0 {
                            if unlikely(offset >= limit) {
                                guard limit == tailStart else { return nil }
                                for index in 0..<17 { unsafe copy.storeBytes(of: 0x2020_2020_2020_2020, toByteOffset: index &* 8, as: UInt64.self) }
                                unsafe copy.copyMemory(from: base + tailStart, byteCount: count &- tailStart)
                                unsafe source = UnsafeRawPointer(copy) - tailStart
                                limit = (count &>> 6 &+ 1) &* 64
                            }
                            let end = min(offset &+ chunk &* 64, limit)

                            // MARK: Strings and structure

                            var filled = 0, blanksSeen: UInt64 = 0, bytesSeen = SIMD16<UInt8>()
                            let chunkStart = offset
                            repeat {
                                let block = unsafe InterleavedByteBlock(loadingFrom: source + offset), kinds = block.classes(low: lowKinds, high: highKinds)
                                bytesSeen |= block.combinedBits.vector
                                let backslashes = kinds.bit1
                                var escaped: UInt64 = 0, error: UInt64 = lateError
                                if backslashes | escapes.pending != 0 {
                                    let result = escapes.next(block, backslashes)
                                    escaped = result.escaped
                                    error |= result.error
                                }
                                let quotes = kinds.bit0 & ~escaped
                                // From each opening quote up to its closing one.
                                let inside = quotes.prefixXOR ^ isInString
                                isInString = UInt64(bitPattern: Int64(bitPattern: inside) &>> 63)
                                let openingQuotes = quotes & inside, closingQuotes = quotes & ~inside, outside = ~(quotes | inside)
                                let blanks = (kinds.bit6 | kinds.bit7) & outside
                                blanksSeen |= blanks
                                // Control characters are only right as blanks, and backslashes in strings.
                                error |= block.mask { $0.matching(in: 0x00...0x1F) } & ~blanks | backslashes & outside
                                let openings = kinds.bit2 & outside, closings = kinds.bit3 & outside, colons = kinds.bit4 & outside, commas = kinds.bit5 & outside
                                // Quotes that are reached from the opening one without a backslash on the way; the others' strings have escapes.
                                let escapedEnds = closingQuotes & ~plainStrings.end(from: openingQuotes, over: inside & ~backslashes)
                                unsafe strings[filled] = JSONStringMasks(
                                    offset: offset, openingQuotes: openingQuotes, closingQuotes: closingQuotes, inside: inside, escapedEnds: escapedEnds,
                                    scalarStarts: outside & ~(openings | closings | colons | commas | blanks), scalarEnds: 0
                                )
                                unsafe marks[filled] = JSONStructureMasks(
                                    blanks: blanks, openings: openings, closings: closings, colons: colons, commas: commas, objects: 0, objectOpenings: 0, error: error
                                )
                                // A block that's all in a string has nothing for the others: the next one is written over it, and has its error.
                                let isKept = inside & ~quotes != ~0
                                lateError = isKept ? 0 : error == 0 ? 0 : 1
                                filled &+= isKept ? 1 : 0
                                offset &+= 64
                            } while offset < end
                            if unlikely(asciiEnd == count), ByteLanes(bytesSeen).nonASCII.any { asciiEnd = min(chunkStart, count &- 1) }

                            // MARK: Numbers and words

                            for index in 0..<filled where unsafe strings[index].scalarStarts | numbers.pending != 0 {
                                unsafe numbers.next(at: source + strings[index].offset, &strings[index], &marks[index])
                            }

                            // MARK: Nodes and brackets

                            var used = 0
                            blocks: while used < filled {
                                let s = unsafe strings[used], openings = unsafe marks[used].openings, place = unsafe source + s.offset
                                // (An opening bracket's end isn't known yet, but has its place among the others'.)
                                let starts = s.openingQuotes | s.scalarStarts | openings
                                let ends = s.closingQuotes | s.scalarEnds | openings
                                if unlikely(s.scalarEnds & openings != 0) { return nil }
                                // (For debug builds: the room that `JSONIndexer.capacity` has, with what a block's last nodes are written in.)
                                assert(startCount <= nodeLimit && endCount <= startCount, "more nodes than there's room for")
                                unsafe JSONNode.write(starts, to: UnsafeMutableRawPointer(nodes + startCount), ends, to: UnsafeMutableRawPointer(nodes + endCount) + 4, at: s.offset)
                                var others = s.escapedEnds
                                while others != 0 {
                                    let bit = others & (0 &- others)
                                    others ^= bit
                                    unsafe nodes[endCount &+ (ends & (bit &- 1)).nonzeroBitCount].end |= JSONNode.hasEscapes
                                }
                                endCount &+= ends.nonzeroBitCount
                                var left = unsafe openings | marks[used].closings, changes: UInt64 = 0, objectOpenings: UInt64 = 0, error: UInt64 = 0
                                while left != 0 {
                                    let index = left.trailingZeroBitCount, bit = left & (0 &- left)
                                    let isObject = unsafe UInt64((place + index).load(as: UInt8.self) &>> 5) & 1
                                    left ^= bit
                                    let before = stack
                                    let node = UInt32(truncatingIfNeeded: startCount &+ (starts & (bit &- 1)).nonzeroBitCount)
                                    if openings & bit != 0 {
                                        guard depth < maximumDepth else { return nil }
                                        depth &+= 1
                                        if unlikely(stack &>> 63 != 0) {
                                            unsafe savedStacks[savedCount] = stack
                                            savedCount &+= 1
                                            stack = 1
                                        }
                                        stack = stack &<< 1 | isObject
                                        objectOpenings |= isObject &<< UInt64(truncatingIfNeeded: index)
                                        // (Until it's closed, its node keeps the one it's in.)
                                        unsafe nodes[Int(node)].end = container
                                        unsafe nodes[Int(node)].start |= JSONNode.containerFlag
                                        container = node
                                    } else {
                                        error |= (stack ^ isObject) & 1
                                        stack &>>= 1
                                        depth &-= 1
                                        let outer = unsafe nodes[Int(container)].end
                                        unsafe nodes[Int(container)].end = node
                                        container = outer
                                        if unlikely(stack <= 1) {
                                            if savedCount > 0 {
                                                savedCount &-= 1
                                                stack = unsafe savedStacks[savedCount]
                                            } else {
                                                // The root's end. (Or a bracket that closes nothing, before any other: found below.)
                                                rootEnd = s.offset &+ index &+ 1
                                                counted = bit | (bit &- 1)
                                                break
                                            }
                                        }
                                    }
                                    changes |= ((before ^ stack) & 1) &<< UInt64(truncatingIfNeeded: index)
                                }
                                // What's directly in an object.
                                var objects = isInObject
                                if changes != 0 {
                                    objects ^= changes.prefixXOR
                                    isInObject = UInt64(bitPattern: Int64(bitPattern: objects) &>> 63)
                                }
                                unsafe marks[used].objects = objects
                                unsafe marks[used].objectOpenings = objectOpenings
                                unsafe marks[used].error |= error
                                startCount &+= starts.nonzeroBitCount
                                if unlikely(startCount > nodeLimit) { return nil }
                                used &+= 1
                                if rootEnd >= 0 { break blocks }
                            }

                            // MARK: What follows what

                            var wrong: UInt64 = 0
                            if blanksSeen == 0, !grammar.isInBlanks {
                                // Without any blanks: what programs send each other.
                                for index in 0..<used { wrong |= unsafe grammar.next(strings[index], marks[index], hasBlanks: false) }
                            } else {
                                for index in 0..<used { wrong |= unsafe grammar.next(strings[index], marks[index], hasBlanks: true) }
                            }
                            if rootEnd >= 0 {
                                // After the root only blanks (brackets there haven't been looked at). The next block's error may still be the root's: half of a surrogate pair that's missing.
                                wrong |= unsafe ~marks[used &- 1].blanks & ~counted
                                for index in used..<filled { wrong |= unsafe ~marks[index].blanks | marks[index].error }
                            }
                            if unlikely(wrong != 0) { return nil }
                        }
                        // (A surrogate's second half that's still missing would only be noticed in another block. The rest of the last chunk has been looked at.)
                        guard !escapes.isHalfMissing, rootEnd <= count, offset >= count || !text.extracting(offset..<count).containsByte(where: { !$0.jsonBlanks }) else { return nil }
                        return startCount
                    }
                }
            }
        }
    }
}

// MARK: - A block's masks

/// What's known of a block's strings and scalars (numbers and words).
struct JSONStringMasks: BitwiseCopyable {
    var offset: Int
    /// `inside`: the opening quote and what's in the string. `escapedEnds`: closing quotes of strings with escapes.
    var openingQuotes, closingQuotes, inside, escapedEnds: UInt64
    /// `scalarStarts`: all of the scalars' bytes until `JSONNumberStep` has seen them.
    var scalarStarts, scalarEnds: UInt64
    private var unused: UInt64 = 0

    @inline(__always)
    init(offset: Int, openingQuotes: UInt64, closingQuotes: UInt64, inside: UInt64, escapedEnds: UInt64, scalarStarts: UInt64, scalarEnds: UInt64) {
        self.offset = offset
        (self.openingQuotes, self.closingQuotes, self.inside, self.escapedEnds) = (openingQuotes, closingQuotes, inside, escapedEnds)
        (self.scalarStarts, self.scalarEnds) = (scalarStarts, scalarEnds)
    }
}

/// What's known of what is outside of strings.
struct JSONStructureMasks: BitwiseCopyable {
    var blanks, openings, closings, colons, commas: UInt64
    /// The places in an object, and the brackets that open one.
    var objects, objectOpenings: UInt64
    /// Where something's wrong.
    var error: UInt64
}

// MARK: - Escapes

/// Escapes, and what of them goes on in the next block.
struct JSONEscapeStep {
    private(set) var pending: UInt64 = 0
    private var isEscaped: UInt64 = 0, hexadecimalNext: UInt64 = 0, afterU = MarkShift(), afterD = MarkShift(), highSurrogates: UInt64 = 0

    /// Whether the last block had a first half of a surrogate pair whose second would come after it.
    var isHalfMissing: Bool { highSurrogates != 0 }

    /// Out of line: few blocks have any, and the others' loop needs the registers.
    @inline(never)
    mutating func next(_ block: InterleavedByteBlock, _ backslashes: UInt64) -> (escaped: UInt64, error: UInt64) {
        // A backslash that isn't escaped escapes the next byte. In a run of them, every other one does: told apart by a subtraction that carries through the run, against the odd bits (simdjson's
        // `json_escape_scanner`).
        let odd: UInt64 = 0xAAAA_AAAA_AAAA_AAAA
        let candidates = backslashes & ~isEscaped
        let codes = ((candidates &<< 1 | odd) &- candidates) ^ odd
        let escaped = codes ^ (backslashes | isEscaped)
        isEscaped = (codes & backslashes) &>> 63
        let bytes = JSONClasses(block.bitPlanes)
        let units = escaped & bytes.u
        var error = escaped & ~(units | bytes.escapes)
        if units | hexadecimalNext | highSurrogates != 0 {
            error |= (units &<< 1 | units &<< 2 | units &<< 3 | units &<< 4 | hexadecimalNext) & ~bytes.hexadecimalDigits
            hexadecimalNext = units &>> 63 | units &>> 62 | units &>> 61 | units &>> 60
            // D800 to DBFF, and six bytes on DC00 to DFFF, neither without the other.
            let seconds = afterD.next(afterU.next(units) & bytes.d)
            let highs = seconds & bytes.from8ToB, lows = seconds & ~bytes.from8ToB & ~bytes.from0To7
            error |= (highs &<< 6 | highSurrogates) ^ lows
            highSurrogates = highs &>> 58
        }
        pending = isEscaped | hexadecimalNext | highSurrogates
        return (escaped, error)
    }
}

// MARK: - Numbers and words

struct JSONNumberStep {
    /// Whether the last block ended in a scalar: if not, a block without any needn't come here.
    private(set) var pending: UInt64 = 0
    private var afterScalars = MarkShift(), afterDigits = MarkShift(), afterZero = MarkShift()
    /// Whether what follows is needed for a number that isn't integer digits alone, or a word, that goes on in the next block.
    private var isPartPending: UInt64 = 0, isNumberPending: UInt64 = 0
    private var wordNext: UInt64 = 0, wordEndNext: UInt64 = 0
    private var afterMinus = MarkShift(), afterDot = MarkShift(), overFraction = RunScan()
    private var isExponentPending = false, afterExponent = MarkShift(), afterSign = MarkShift(), overPower = RunScan()

    // Unsafe: the block loaded again, and 8 bytes from each word's start. Safe: every block goes on for 8 bytes at least (`run`).
    @unsafe @inline(__always)
    mutating func next(at place: UnsafeRawPointer, _ s: inout JSONStringMasks, _ m: inout JSONStructureMasks) {
        let block = unsafe InterleavedByteBlock(loadingFrom: place), scalars = s.scalarStarts
        let afterScalar = afterScalars.next(scalars), starts = scalars & ~afterScalar
        s.scalarStarts = starts
        s.scalarEnds = afterScalar & ~scalars
        pending = scalars &>> 63

        let digits = block.mask { $0.matching(in: 0x30...0x39) } & scalars, afterDigit = afterDigits.next(digits), others = scalars & ~digits
        var error: UInt64 = 0, firsts = starts
        if others | isPartPending != 0 {
            var rest = others
            let letters = others & block.bit(6)
            if letters | wordNext | wordEndNext != 0 { rest = unsafe words(rest, scalars, starts & letters, at: place, &error) }
            if rest | isNumberPending != 0 {
                let dots = block.mask { $0.matching(0x2E) } & rest, minuses = block.mask { $0.matching(0x2D) } & rest
                rest &= ~(dots | minuses)
                let signed = afterMinus.next(minuses & starts), fractions = afterDot.next(dots)
                firsts |= signed
                error |= (signed | fractions) & ~digits | dots & ~afterDigit | overFraction.end(from: fractions, over: digits) & dots
                let innerMinuses = minuses & ~starts
                if rest | innerMinuses != 0 || isExponentPending {
                    let bytes = JSONClasses(block.bitPlanes), exponents = rest & bytes.e, pluses = rest & bytes.pluses, signs = pluses | innerMinuses
                    let next = afterExponent.next(exponents), powers = next & ~signs | afterSign.next(next & signs)
                    error |= rest & ~(exponents | pluses) | exponents & ~afterDigit | signs & ~next | powers & ~digits
                    error |= overPower.end(from: powers, over: digits) & (dots | exponents)
                    isExponentPending = afterExponent.isPending || afterSign.isPending || overPower.isPending
                }
                isNumberPending = scalars &>> 63
            }
            isPartPending = isNumberPending | wordNext | wordEndNext
        }
        // No digit after a zero at the start.
        error |= afterZero.next(firsts & block.mask { $0.matching(0x30) }) & digits
        m.error |= error
    }

    /// Goes through words by their first letters.
    ///
    /// - Returns: `rest` without them.
    @unsafe @inline(__always)
    private mutating func words(_ rest: UInt64, _ scalars: UInt64, _ letters: UInt64, at place: UnsafeRawPointer, _ error: inout UInt64) -> UInt64 {
        var left = rest & letters, covered = wordNext
        error |= wordEndNext & scalars
        (wordNext, wordEndNext) = (0, 0)
        while left != 0 {
            let index = left.trailingZeroBitCount
            left &= left &- 1
            let bytes = unsafe UInt64(littleEndian: place.loadUnaligned(fromByteOffset: index, as: UInt64.self)), four = UInt32(truncatingIfNeeded: bytes)
            let isFalse = bytes &<< 24 == 0x65_736C_6166 << 24, isWord = isFalse || four == 0x6575_7274 || four == 0x6C6C_756E
            let end = UInt64(isFalse ? 1 << 5 : 1 << 4), run = end &- 1, shift = UInt64(truncatingIfNeeded: index)
            covered |= run &<< shift
            wordNext |= (run &>> 1) &>> (63 &- shift)
            wordEndNext |= (end &>> 1) &>> (63 &- shift)
            error |= isWord ? end &<< shift & scalars : 1 &<< shift
        }
        return rest & ~covered
    }
}

// MARK: - What follows what

struct JSONGrammarStep {
    private var afterValue = MarkShift(), valueGap = RunScan(), afterOpening = MarkShift(), openingGap = RunScan(), beforeName = MarkShift(), nameGap = RunScan()
    private var overName = RunScan(), afterName = MarkShift(), colonGap = RunScan()

    /// Whether the last block ended in blanks that something is looked for after.
    var isInBlanks: Bool { @inline(__always) get { valueGap.isPending || openingGap.isPending || nameGap.isPending || colonGap.isPending } }

    /// The places where something is wrong.
    ///
    /// - Parameter hasBlanks: `false` if the block has none and ``isInBlanks`` is `false`: what follows is the next byte then.
    @inline(__always)
    mutating func next(_ s: JSONStringMasks, _ m: JSONStructureMasks, hasBlanks: Bool) -> UInt64 {
        var followsValue = afterValue.next(s.closingQuotes | m.closings) | s.scalarEnds, followsOpening = afterOpening.next(m.openings)
        var names = beforeName.next(m.objectOpenings | m.commas & m.objects)
        if hasBlanks {
            followsValue = valueGap.end(from: followsValue, over: m.blanks)
            followsOpening = openingGap.end(from: followsOpening, over: m.blanks)
            names = nameGap.end(from: names, over: m.blanks)
        }
        var followsName = afterName.next(overName.end(from: names & s.openingQuotes, over: s.inside))
        if hasBlanks { followsName = colonGap.end(from: followsName, over: m.blanks) }

        // After a value a comma or a closing bracket, and those only there (or a bracket right after the opening one).
        var error = m.error | m.commas & ~followsValue | m.closings & ~(followsValue | followsOpening)
        error |= (s.openingQuotes | s.scalarStarts | m.openings) & followsValue
        error |= names & ~(s.openingQuotes | m.closings)
        // A colon after each name and nowhere else.
        error |= followsName ^ m.colons
        return error
    }
}
