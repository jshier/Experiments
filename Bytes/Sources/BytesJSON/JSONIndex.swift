internal import Bytes

/// Where a value or a member's name is in its text.
///
/// There's one for each value and each name, in the text's order: an array's or an object's are right after its own.
@frozen @usableFromInline struct JSONNode: BitwiseCopyable {
    /// The offset of its first byte: a quote, a bracket, a minus or digit, or a word's first letter, which tells what it is. With ``containerFlag`` for a bracket.
    @usableFromInline var start: UInt32

    /// A string's closing quote, with ``hasEscapes`` or without; the offset after a number or a word; for an array or an object, the index of the node after its last one.
    @usableFromInline var end: UInt32

    /// The bit of `end` that says that a string has escapes.
    @inlinable static var hasEscapes: UInt32 { 1 << 31 }

    /// The bit of `start` that says that it's an array or an object.
    @inlinable static var containerFlag: UInt32 { 1 << 31 }
}

/// Checks a whole text's grammar (RFC 8259) and finds its values, 64 bytes at a time.
///
/// Each block's bytes become masks of 64 bits: quotes, brackets, digits, and so on (Langdale and Lemire, "Parsing Gigabytes of JSON per Second", 2019). simdjson takes a list of
/// tokens from those and checks the grammar on that, with a branch for each token. Here the masks themselves are checked, all of a block's tokens at once:
///
/// - What's at a number's start or after its dot has to be a digit, and digits are followed to their end by an addition, whose carry runs through them (`RunScan`).
/// - In the same way each token's end is followed over the blanks to the next token's start. After a value that's a comma, a closing bracket, or the text's end; after a
///   member's name, a colon, and nowhere else.
/// - Escapes are checked by shifts: four hexadecimal digits after each `u`, and a surrogate's second half six bytes after its first.
///
/// So the time depends little on what the text says, and nothing is guessed at. Only brackets and words (`true`, `false`, `null`) are gone through one by one.
///
/// UTF-8 isn't checked here, and a text that's refused is so without a reason: `JSONScalarReader` finds that.
enum JSONIndexer {
    /// The nodes there has to be room for. Two values that come one after the other have a byte between them, or brackets, and what's wrong is found at the end of a block at the
    /// latest, so there are at most half as many as bytes, one for each array or object that's open, and a block's.
    static func capacity(forByteCount count: Int, maximumDepth: Int, maximumNodeCount: Int = .max) -> Int { min(count / 2 &+ min(maximumDepth, count), maximumNodeCount) &+ 72 }

    /// The longest text that nodes can point into.
    static var maximumByteCount: Int { Int(JSONNode.hasEscapes) - 1 }

    /// The levels of nesting that can be checked: 63 in each word of `savedStacks`.
    static var maximumDepth: Int { 1000 }

    /// Whether the text is an array or an object, and nothing after it but blanks.
    @inline(never)
    static func isValid(_ text: RawSpan, maximumDepth: Int) -> Bool {
        // Unsafe: a missing pointer. Safe: it isn't used without `makesNodes`.
        unsafe run(text, maximumDepth: maximumDepth, maximumNodeCount: .max, makesNodes: false, nodes: UnsafeMutablePointer(bitPattern: 8).unsafelyUnwrapped) != nil
    }

    /// The place after the array or object that `text` starts with, whatever comes then; `nil` if it isn't right, or has more levels than can be checked here.
    @inline(never)
    static func containerEnd(_ text: RawSpan, maximumDepth: Int) -> Int? {
        // Unsafe and safe as above.
        unsafe run(text, maximumDepth: min(maximumDepth, self.maximumDepth), maximumNodeCount: .max, isPrefix: true, makesNodes: false, nodes: UnsafeMutablePointer(bitPattern: 8).unsafelyUnwrapped)
    }

    /// The same, and the nodes of its values.
    ///
    /// - Returns: How many nodes there are; `nil` if the text isn't an array or an object.
    /// - Precondition: Unsafe: `nodes` has room for ``capacity(forByteCount:maximumDepth:)``, and the text isn't longer than ``maximumByteCount``.
    @unsafe @inline(__always)
    static func index(_ text: RawSpan, maximumDepth: Int, maximumNodeCount: Int, into nodes: UnsafeMutablePointer<JSONNode>) -> Int? {
        if JSONPasses.isFaster(for: text) { return unsafe JSONPasses.index(text, maximumDepth: maximumDepth, maximumNodeCount: maximumNodeCount, into: nodes) }
        return unsafe indexShort(text, maximumDepth: maximumDepth, maximumNodeCount: maximumNodeCount, into: nodes)
    }

    @unsafe @inline(never)
    private static func indexShort(_ text: RawSpan, maximumDepth: Int, maximumNodeCount: Int, into nodes: UnsafeMutablePointer<JSONNode>) -> Int? {
        unsafe run(text, maximumDepth: maximumDepth, maximumNodeCount: maximumNodeCount, makesNodes: true, nodes: nodes)
    }

    // swiftformat:disable:next organizeDeclarations
    @unsafe @inline(__always)
    private static func run(_ text: RawSpan, maximumDepth: Int, maximumNodeCount: Int, isPrefix: Bool = false, makesNodes: Bool, nodes: UnsafeMutablePointer<JSONNode>) -> Int? {
        let count = text.byteCount, first = isPrefix ? 0 : text.firstByteOffset(where: { !$0.jsonBlanks }) ?? count
        guard first < count, text.byte(at: first) | 0x20 == UInt8(ascii: "{") else { return nil }

        return text.withUnsafeBytes { bytes -> Int? in
            // The last blocks are read from a copy with blanks after them: a block and the 8 bytes a word is read with have to be there.
            // Unsafe, all of this closure: loads through a pointer into the text, and stores through `nodes` and into memory of its own. Safe: blocks are read while 72 bytes are left, and then
            // from the copy, whose 136 bytes have room for the at most 71 that are left and a block of blanks after them; the nodes' room is the precondition. The last 136 bytes have
            // room for 17 stacks, and one is only saved for each 63 of the at most `maximumDepth` levels, and read after that.
            let base = unsafe bytes.baseAddress.unsafelyUnwrapped, tailStart = count < 72 ? 0 : (count &- 72) & ~63 &+ 64
            return withUnsafeTemporaryAllocation(byteCount: 272, alignment: 16) { memory -> Int? in
                let copy = unsafe memory.baseAddress.unsafelyUnwrapped, savedStacks = unsafe (copy + 136).bindMemory(to: UInt64.self, capacity: 17)
                var source = unsafe base, offset = 0, limit = tailStart

                // Strings.
                var isEscaped: UInt64 = 0, isInString: UInt64 = 0, escapesPending: UInt64 = 0
                var hexadecimalNext: UInt64 = 0, afterU = MarkShift(), afterD = MarkShift(), highSurrogates: UInt64 = 0, plainStrings = RunScan()
                // Numbers and words.
                var afterScalars = MarkShift(), afterMinus = MarkShift(), afterZero = MarkShift(), afterDigits = MarkShift(), afterDot = MarkShift(), overFraction = RunScan()
                var wordNext: UInt64 = 0, wordEndNext: UInt64 = 0, isExponentPending = false
                var afterExponent = MarkShift(), afterSign = MarkShift(), overPower = RunScan()
                // What follows what.
                var afterValue = MarkShift(), valueGap = RunScan(), afterOpening = MarkShift(), openingGap = RunScan(), beforeName = MarkShift(), nameGap = RunScan()
                var overName = RunScan(), afterName = MarkShift(), colonGap = RunScan()
                // Brackets: a bit for each open one, 1 for an object, the innermost lowest, below a 1 that marks the stack's end.
                var stack: UInt64 = 1, isInObject: UInt64 = ~0, depth = 0, savedCount = 0
                var startCount = 0, endCount = 0, container: UInt32 = 0
                var rootEnd = -1

                while rootEnd < 0 {
                    if unlikely(offset >= limit) {
                        guard limit != .max else { return nil }
                        for index in 0..<17 { unsafe copy.storeBytes(of: 0x2020_2020_2020_2020, toByteOffset: index &* 8, as: UInt64.self) }
                        unsafe copy.copyMemory(from: base + tailStart, byteCount: count &- tailStart)
                        unsafe (source, limit) = (UnsafeRawPointer(copy) - tailStart, .max)
                    }
                    if unlikely(offset > count) { return nil }
                    let place = unsafe source + offset
                    let bytes = unsafe JSONClasses(InterleavedByteBlock(loadingFrom: place).bitPlanes)
                    // Where something's wrong. (Before all of it, for what's missing: seen from the root's end, what comes after that doesn't count.)
                    var error: UInt64 = 0, highsAlone: UInt64 = 0

                    // MARK: Strings

                    let backslashes = bytes.backslashes
                    var escaped: UInt64 = 0
                    if backslashes | escapesPending != 0 {
                        // A backslash that isn't escaped escapes the next byte. In a run of them, every other one does: told apart by a subtraction that carries through the run,
                        // against the odd bits (simdjson's `json_escape_scanner`).
                        let odd: UInt64 = 0xAAAA_AAAA_AAAA_AAAA
                        let candidates = backslashes & ~isEscaped
                        let codes = ((candidates &<< 1 | odd) &- candidates) ^ odd
                        escaped = codes ^ (backslashes | isEscaped)
                        isEscaped = (codes & backslashes) &>> 63
                        let units = escaped & bytes.u
                        error |= escaped & ~(units | bytes.escapesCalled)
                        if units | hexadecimalNext | highSurrogates != 0 {
                            error |= (units &<< 1 | units &<< 2 | units &<< 3 | units &<< 4 | hexadecimalNext) & ~bytes.hexadecimalDigits
                            hexadecimalNext = units &>> 63 | units &>> 62 | units &>> 61 | units &>> 60
                            // D800 to DBFF, and six bytes on DC00 to DFFF, neither without the other.
                            let seconds = afterD.next(afterU.next(units) & bytes.d)
                            let highs = seconds & bytes.from8ToB, lows = seconds & ~bytes.from8ToB & ~bytes.from0To7
                            if isPrefix {
                                // A half that's missing would be after the string's end, maybe the root's too: noted where the first one is.
                                error |= highSurrogates & ~lows != 0 ? 1 : 0
                                error |= lows & ~(highs &<< 6 | highSurrogates)
                                highsAlone = highs & ~(lows &>> 6)
                            } else {
                                error |= (highs &<< 6 | highSurrogates) ^ lows
                            }
                            highSurrogates = highs &>> 58
                        }
                        escapesPending = isEscaped | hexadecimalNext | highSurrogates
                    }
                    let quotes = bytes.quotes & ~escaped
                    // From each opening quote up to its closing one.
                    let strings = quotes.prefixXOR ^ isInString, wasInString = isInString
                    isInString = UInt64(bitPattern: Int64(bitPattern: strings) &>> 63)
                    if strings & ~quotes == ~0 {
                        // All of it in a string that began before it: nothing else to see, and nothing else that's pending.
                        if isPrefix { error |= highsAlone & (1 &<< 58 &- 1) }
                        if unlikely((error | bytes.controls) != 0) { return nil }
                        if makesNodes { _ = plainStrings.end(from: 0, over: ~backslashes) }
                        offset &+= 64
                        continue
                    }
                    let openingQuotes = quotes & strings, closingQuotes = quotes & ~strings, outside = ~(quotes | strings)

                    // MARK: Structure

                    let blanks = bytes.blanks & outside
                    // Control characters are only right as blanks, and backslashes in strings.
                    error |= bytes.controls & ~blanks | backslashes & outside
                    let openings = bytes.openings & outside, closings = bytes.closings & outside, colons = bytes.colons & outside, commas = bytes.commas & outside
                    let brackets = openings | closings, braces = bytes.isBrace
                    // Numbers and words, and what isn't JSON.
                    let scalars = outside & ~(brackets | colons | commas | blanks)
                    let afterScalar = afterScalars.next(scalars), scalarStarts = scalars & ~afterScalar, scalarEnds = afterScalar & ~scalars

                    // MARK: Numbers

                    let digits = bytes.digits & scalars, dots = bytes.dots & scalars, minuses = bytes.minuses & scalars
                    let signed = afterMinus.next(minuses & scalarStarts), wholes = digits & scalarStarts | signed
                    let afterDigit = afterDigits.next(digits), fractions = afterDot.next(dots)
                    // A digit after a minus at the start and after a dot, and before a dot; none after a zero that starts a number; no second dot.
                    error |= signed & ~digits | fractions & ~digits | dots & ~afterDigit | afterZero.next(wholes & bytes.zeros) & digits | overFraction.end(from: fractions, over: digits) & dots

                    var rest = scalars & ~(digits | dots | minuses)
                    if rest | wordNext | wordEndNext != 0 {
                        // (By masks of their letters all of a block's would be checked at once, but those masks need registers that the rest then hasn't: slower.)
                        var words = rest & scalarStarts, covered = wordNext
                        error |= wordEndNext & scalars
                        (wordNext, wordEndNext) = (0, 0)
                        while words != 0 {
                            let index = words.trailingZeroBitCount
                            words &= words &- 1
                            let bytes = unsafe UInt64(littleEndian: place.loadUnaligned(fromByteOffset: index, as: UInt64.self)), four = UInt32(truncatingIfNeeded: bytes)
                            let isFalse = bytes &<< 24 == 0x65_736C_6166 << 24, isWord = isFalse || four == 0x6575_7274 || four == 0x6C6C_756E
                            // Its bytes, and the one after them, which may not go on.
                            let end = UInt64(isFalse ? 1 << 5 : 1 << 4), run = end &- 1, shift = UInt64(truncatingIfNeeded: index)
                            covered |= run &<< shift
                            wordNext |= (run &>> 1) &>> (63 &- shift)
                            wordEndNext |= (end &>> 1) &>> (63 &- shift)
                            error |= isWord ? end &<< shift & scalars : 1 &<< shift
                        }
                        rest &= ~covered
                    }
                    let innerMinuses = minuses & ~scalarStarts
                    if rest | innerMinuses != 0 || isExponentPending {
                        let exponents = rest & bytes.e
                        let pluses = rest & bytes.pluses, signs = pluses | innerMinuses
                        let next = afterExponent.next(exponents), powers = next & ~signs | afterSign.next(next & signs)
                        error |= rest & ~(exponents | pluses) | exponents & ~afterDigit | signs & ~next | powers & ~digits
                        error |= overPower.end(from: powers, over: digits) & (dots | exponents)
                        isExponentPending = afterExponent.isPending || afterSign.isPending || overPower.isPending
                    }

                    // MARK: Nodes

                    let starts = openingQuotes | scalarStarts | openings
                    if makesNodes {
                        // (An opening bracket's end isn't known yet, but has its place among the others'.)
                        let ends = closingQuotes | scalarEnds | openings
                        unsafe JSONNode.write(starts, to: UnsafeMutableRawPointer(nodes + startCount), ends, to: UnsafeMutableRawPointer(nodes + endCount) + 4, at: offset)
                        if backslashes | wasInString | isInString != 0 {
                            // Quotes that are reached from the opening one without a backslash on the way; the others' strings have escapes.
                            var others = closingQuotes & ~plainStrings.end(from: openingQuotes, over: strings & ~backslashes)
                            while others != 0 {
                                let bit = others & (0 &- others)
                                others ^= bit
                                unsafe nodes[endCount &+ (ends & (bit &- 1)).nonzeroBitCount].end |= JSONNode.hasEscapes
                            }
                        }
                        endCount &+= ends.nonzeroBitCount
                    }

                    // MARK: Brackets

                    var left = brackets, changes: UInt64 = 0, counted: UInt64 = ~0
                    while left != 0 {
                        let index = left.trailingZeroBitCount, bit = left & (0 &- left), isObject = braces &>> UInt64(truncatingIfNeeded: index) & 1
                        left ^= bit
                        let before = stack
                        let node = makesNodes ? UInt32(truncatingIfNeeded: startCount &+ (starts & (bit &- 1)).nonzeroBitCount) : 0
                        if openings & bit != 0 {
                            guard depth < maximumDepth else { return nil }
                            depth &+= 1
                            if unlikely(stack &>> 63 != 0) {
                                unsafe savedStacks[savedCount] = stack
                                savedCount &+= 1
                                stack = 1
                            }
                            stack = stack &<< 1 | isObject
                            // (Until it's closed, its node keeps the one it's in.)
                            if makesNodes {
                                unsafe nodes[Int(node)].end = container
                                unsafe nodes[Int(node)].start |= JSONNode.containerFlag
                                container = node
                            }
                        } else {
                            error |= (stack ^ isObject) & 1
                            stack &>>= 1
                            depth &-= 1
                            if makesNodes {
                                let outer = unsafe nodes[Int(container)].end
                                unsafe nodes[Int(container)].end = node
                                container = outer
                            }
                            if unlikely(stack <= 1) {
                                if savedCount > 0 {
                                    savedCount &-= 1
                                    stack = unsafe savedStacks[savedCount]
                                } else {
                                    // The root's end. (Or a bracket that closes nothing, before any other: found below.)
                                    rootEnd = offset &+ index &+ 1
                                    if isPrefix { counted = bit | (bit &- 1) }
                                    break
                                }
                            }
                        }
                        changes |= ((before ^ stack) & 1) &<< UInt64(truncatingIfNeeded: index)
                    }
                    // What's directly in an object.
                    let objects = changes.prefixXOR ^ isInObject
                    isInObject = UInt64(bitPattern: Int64(bitPattern: objects) &>> 63)

                    // MARK: What follows what

                    let followsValue = valueGap.end(from: afterValue.next(closingQuotes | closings) | scalarEnds, over: blanks)
                    let followsOpening = openingGap.end(from: afterOpening.next(openings), over: blanks)
                    // Names are what follows an object's bracket or comma: a quote, or a bracket that closes it. After each comes a colon, and nowhere else.
                    let names = nameGap.end(from: beforeName.next(openings & braces | commas & objects), over: blanks)
                    let nameEnds = overName.end(from: names & openingQuotes, over: strings)
                    let followsName = colonGap.end(from: afterName.next(nameEnds), over: blanks)
                    error |= commas & ~followsValue | closings & ~(followsValue | followsOpening) | starts & followsValue
                    // (Apart: `|` and `^` have one precedence in Swift, and a missing name would cancel its colon.)
                    error |= names & ~(openingQuotes | closings)
                    error |= followsName ^ colons
                    startCount &+= starts.nonzeroBitCount
                    if isPrefix {
                        // (A second half in the next block is right, unless the root ends in this one.)
                        error = error & counted | (rootEnd < 0 ? highsAlone & (1 &<< 58 &- 1) : highsAlone & counted)
                    }
                    if unlikely(error != 0 || startCount > maximumNodeCount) { return nil }
                    offset &+= 64
                }
                if isPrefix { return rootEnd <= count ? rootEnd : nil }
                // (A surrogate's second half that's still missing would only be noticed in another block.)
                guard highSurrogates == 0, rootEnd <= count, text.extracting(rootEnd..<count).containsByte(where: { !$0.jsonBlanks }) == false else { return nil }
                return startCount
            }
        }
    }
}

extension JSONNode {
    /// Writes the offsets of two masks' bits, one every 8 bytes; up to seven more places are written over. The masks have as many bits as each other or nearly, so one loop's end
    /// is guessed wrong and not two.
    @unsafe @inline(__always)
    static func write(_ starts: UInt64, to startPlaces: UnsafeMutableRawPointer, _ ends: UInt64, to endPlaces: UnsafeMutableRawPointer, at offset: Int) {
        // Reversed, so that the lowest bit is the highest: a leading one is found and cleared without reversing the mask for each.
        var starts = starts.bitReversed, ends = ends.bitReversed, startPlace = unsafe startPlaces, endPlace = unsafe endPlaces
        let base = UInt32(truncatingIfNeeded: offset), top: UInt64 = 1 &<< 63
        // Four at a time, whether there are as many or not.
        repeat {
            for index in 0..<4 {
                let start = starts.leadingZeroBitCount, end = ends.leadingZeroBitCount
                unsafe startPlace.storeBytes(of: base &+ UInt32(truncatingIfNeeded: start), toByteOffset: index &* 8, as: UInt32.self)
                unsafe endPlace.storeBytes(of: base &+ UInt32(truncatingIfNeeded: end), toByteOffset: index &* 8, as: UInt32.self)
                starts &= ~(top &>> UInt64(truncatingIfNeeded: start))
                ends &= ~(top &>> UInt64(truncatingIfNeeded: end))
            }
            unsafe startPlace += 32
            unsafe endPlace += 32
        } while starts | ends != 0
    }
}

// MARK: - What bytes are

/// What each of 64 bytes is, from the bits of all of them: about 40 operations for what every block is asked.
struct JSONClasses {
    private let bits: BitPlanes
    /// By their upper halves: below 0x20, 0x20 to 0x2F, 0x30 to 0x3F, and 0x50 to 0x5F or 0x70 to 0x7F.
    let controls: UInt64
    private let twos, threes, lateLetters: UInt64
    /// By their lower halves.
    private let low0, low2, lowA, lowB, lowC, lowD, lowE, low9: UInt64

    @inline(__always)
    init(_ bits: BitPlanes) {
        self.bits = bits
        let upper = bits.bit7 | bits.bit6, signs = bits.bit5 & ~upper
        controls = ~(upper | bits.bit5)
        twos = signs & ~bits.bit4
        threes = signs & bits.bit4
        lateLetters = bits.bit6 & bits.bit4 & ~bits.bit7
        let is1 = bits.bit0 & ~bits.bit1, is2 = bits.bit1 & ~bits.bit0, is0 = ~(bits.bit0 | bits.bit1), is3 = bits.bit0 & bits.bit1
        let is0To3 = ~(bits.bit3 | bits.bit2), is8ToB = bits.bit3 & ~bits.bit2, isCToF = bits.bit3 & bits.bit2
        (low0, low2) = (is0To3 & is0, is0To3 & is2)
        (low9, lowA, lowB) = (is8ToB & is1, is8ToB & is2, is8ToB & is3)
        (lowC, lowD, lowE) = (isCToF & is0, isCToF & is1, isCToF & is2)
    }

    /// `"` 0x22.
    var quotes: UInt64 { twos & low2 }

    /// `\` 0x5C.
    var backslashes: UInt64 { lateLetters & ~bits.bit5 & lowC }

    /// Space, tab 0x09, line feed 0x0A, carriage return 0x0D.
    var blanks: UInt64 { twos & low0 | controls & ~bits.bit4 & (low9 | lowA | lowD) }

    /// `[` 0x5B, `{` 0x7B.
    var openings: UInt64 { lateLetters & lowB }

    /// `]` 0x5D, `}` 0x7D.
    var closings: UInt64 { lateLetters & lowD }

    /// Which of the brackets are an object's.
    var isBrace: UInt64 { bits.bit5 }

    /// `:` 0x3A.
    var colons: UInt64 { threes & lowA }

    /// `,` 0x2C.
    var commas: UInt64 { twos & lowC }

    var digits: UInt64 { threes & ~(bits.bit3 & (bits.bit2 | bits.bit1)) }
    var zeros: UInt64 { threes & low0 }

    /// `-` 0x2D.
    var minuses: UInt64 { twos & lowD }

    /// `.` 0x2E.
    var dots: UInt64 { twos & lowE }

    // What few blocks are asked.

    /// `+` 0x2B.
    var pluses: UInt64 { twos & lowB }

    /// 0x60 to 0x6F, and with 0x40 to 0x4F.
    private var early: UInt64 { bits.bit6 & ~(bits.bit7 | bits.bit4) }
    private var is4To7: UInt64 { bits.bit2 & ~bits.bit3 }

    /// `E` 0x45, `e` 0x65.
    var e: UInt64 { early & is4To7 & bits.bit0 & ~bits.bit1 }

    /// `D` 0x44, `d` 0x64.
    var d: UInt64 { early & is4To7 & ~(bits.bit0 | bits.bit1) }

    /// `u` 0x75.
    var u: UInt64 { lateLetters & bits.bit5 & is4To7 & bits.bit0 & ~bits.bit1 }

    /// What may come after a backslash, but `u`: `"`, `/` 0x2F, `\`, `b` 0x62, `f` 0x66, `n` 0x6E, `r` 0x72, `t` 0x74.
    @inline(__always)
    var escapes: UInt64 {
        let small = early & bits.bit5 & bits.bit1 & ~bits.bit0, isFEven = ~(bits.bit3 & ~bits.bit2)
        return quotes | backslashes | twos & bits.bit3 & bits.bit2 & bits.bit1 & bits.bit0 | small & isFEven | lateLetters & bits.bit5 & (low2 | is4To7 & ~(bits.bit0 | bits.bit1))
    }

    /// The same, called: the loop that has everything in it hasn't the registers. (A getter of its own, or LLVM gives both callers the worse of two ways to pass its masks: 4% of a value gone past.)
    var escapesCalled: UInt64 { escapes }

    /// `0` to `9`, `A` to `F`, `a` to `f`.
    var hexadecimalDigits: UInt64 { digits | early & ~bits.bit3 & (bits.bit2 | bits.bit1 | bits.bit0) & ~(bits.bit2 & bits.bit1 & bits.bit0) }

    /// Hexadecimal digits of the values 8 to B.
    var from8ToB: UInt64 { threes & bits.bit3 & ~(bits.bit2 | bits.bit1) | early & ~(bits.bit3 | bits.bit2) & (bits.bit1 ^ bits.bit0) }
    var from0To7: UInt64 { threes & ~bits.bit3 }
}

extension ByteLanes {
    /// Space, tab, line feed, carriage return.
    @inline(__always)
    var jsonBlanks: ByteMatches { matching(0x20) | matching(0x0A) | matching(0x0D) | matching(0x09) }
}

@inline(__always)
prefix func !(matches: ByteMatches) -> ByteMatches { ByteMatches(highBits: ~matches.highBits) }
