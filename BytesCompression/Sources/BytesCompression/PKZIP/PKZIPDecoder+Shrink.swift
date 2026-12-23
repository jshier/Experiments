internal import Bytes

// Shrink (method 1): LZW with codes of 9 bits, which the stream widens itself, to 13 at most.
//
// Codes below 256 are bytes. 256 starts a control code, the next one, as wide: 1 widens the codes by a bit, 2 clears the table
// in part. The rest are strings: each code read after the first adds one, the string before with this one's first byte, at the
// lowest code not in use (from 257), until none is left.
//
// Clearing takes away each string that isn't another's prefix. The string before may be one: the next to be added then has a
// prefix that isn't in the table, and stands for nothing until something else is added there. It may even be added at its
// prefix's own code: it's never valid, and as it's a prefix (its own), never cleared.

/// Where a Shrink stream is in its table.
struct StringTable {
    /// The codes' width.
    var width = 9
    /// The last code read; -1 before the first.
    var previous = -1
    /// The next free code's place in the queue, whose codes before it are those added since the table was last cleared.
    var place = 0
    /// The first word of the free codes' bits not yet in the queue; past the last when all are.
    var freeWord = PKZIPDecoder.bitWords
    /// Whether the codes' bits and counts are those of the table as it was last cleared (``PKZIPDecoder/clearFew()``).
    var isIndexed = false
    /// Whether the table was cleared, which leaves strings at any code.
    var wasCleared = false
    /// Whether the table was ever written.
    var isMade = false
}

extension PKZIPDecoder {
    /// Every code a stream can write.
    static var codeCount: Int { 1 << 13 }
    static var controlCode: Int { 256 }
    static var firstStringCode: Int { 257 }
    /// The queue's end, for now or for good: a string's room past the codes, which none of them reaches.
    static var noCode: Int { codeCount }
    /// The longest string: a byte, and one more for each code.
    static var longestString: Int { codeCount - firstStringCode + 1 }

    // A string is 16 bytes: its last 1 to 8 bytes (those after a multiple of 8), then its length (bits 0–15; 0 when it stands
    // for nothing), the code of the string without those bytes (16–31), its prefix's code (32–47), and its first byte (48–55).
    // Written from its end, it's a store for each 8 bytes. The second word is 0 for a code not in use.

    static func lengthOf(_ string: UInt64) -> Int { Int(truncatingIfNeeded: string & 0xFFFF) }
    static func linkOf(_ string: UInt64) -> Int { Int(truncatingIfNeeded: string &>> 16 & 0xFFFF) }
    static func prefixOf(_ string: UInt64) -> Int { Int(truncatingIfNeeded: string &>> 32 & 0xFFFF) }

    /// The string of `prefix` (whose code it is, and whose words are `tail` and `string`) and `byte`.
    @inline(__always)
    static func extending(_ prefix: Int, _ tail: UInt64, _ string: UInt64, with byte: UInt64) -> (tail: UInt64, string: UInt64) {
        let startsTail = string & 7 == 0
        let link = startsTail ? UInt64(truncatingIfNeeded: prefix) &<< 16 : string & 0xFFFF_0000
        return (
            (startsTail ? 0 : tail) | byte &<< ((string & 7) &<< 3),
            string & 0x00FF_0000_0000_FFFF &+ 1 | link | UInt64(truncatingIfNeeded: prefix) &<< 32
        )
    }

    @unsafe
    private var words: UnsafeMutablePointer<UInt64> { unsafe workspace.pointer(Layout.strings, as: UInt64.self) }
    @unsafe
    private var queue: UnsafeMutablePointer<UInt16> { unsafe workspace.pointer(Layout.queue, as: UInt16.self) }
    /// How many strings have each code as their prefix, as of the last clear.
    @unsafe
    private var extensions: UnsafeMutablePointer<UInt16> { unsafe workspace.pointer(Layout.extensions, as: UInt16.self) }

    /// A bit for each code.
    static var bitWords: Int { codeCount / 64 }
    /// As of the last clear: the codes strings are at, those that are a prefix (of a string, though nothing may be at them), and
    /// those it left free; and, while it runs, those it takes away.
    private enum CodeBits: Int { case used, prefix, free, gone }
    @unsafe
    private func bits(_ set: CodeBits) -> UnsafeMutablePointer<UInt64> {
        // Unsafe: a region of the layout. Safe: it holds the four.
        unsafe workspace.pointer(Layout.codeBits + 8 * Self.bitWords * set.rawValue, as: UInt64.self)
    }

    /// Empties the table for a new stream: of the strings the last one added, or all.
    mutating func resetStrings() {
        // Unsafe: stores to the strings and the queue. Safe: `noCode + 1` of each, as laid out.
        let words = unsafe words, queue = unsafe queue
        if !strings.isMade {
            for byte in 0..<256 {
                unsafe words[2 &* byte] = UInt64(byte).littleEndian
                unsafe words[2 &* byte &+ 1] = 1 | UInt64(byte) &<< 48
            }
            unsafe words[2 &* Self.controlCode &+ 1] = 0
        }
        if !strings.isMade || strings.wasCleared {
            unsafe (words + 2 &* Self.firstStringCode).update(repeating: 0, count: 2 &* (Self.noCode &+ 1 &- Self.firstStringCode))
            for code in Self.firstStringCode...Self.noCode {
                unsafe queue[code &- Self.firstStringCode] = UInt16(truncatingIfNeeded: code)
            }
        } else {
            // In order, up to the next to be added.
            unsafe (words + 2 &* Self.firstStringCode).update(repeating: 0, count: 2 &* (strings.place &+ 1))
        }
        strings = StringTable()
        strings.isMade = true
    }

    /// At the queue's end, adds free codes to it, 128 or more if there are: a clear then costs no more than what it takes away and
    /// what's added after it.
    private mutating func fillQueue() {
        // Unsafe: loads of the codes' bits, stores to the queue. Safe: each code is in the queue once, and it holds all and its end.
        let queue = unsafe queue, free = unsafe bits(.free)
        guard unsafe Int(queue[strings.place]) == Self.noCode else { return }
        var end = strings.place
        while strings.freeWord < Self.bitWords, end &- strings.place < 128 {
            var word = unsafe free[strings.freeWord]
            while word != 0 {
                unsafe queue[end] = UInt16(truncatingIfNeeded: strings.freeWord &<< 6 | word.trailingZeroBitCount)
                word &= word &- 1
                end &+= 1
            }
            strings.freeWord &+= 1
        }
        unsafe queue[end] = UInt16(truncatingIfNeeded: Self.noCode)
    }

    /// Writes the string the next code will add as far as it's known: the string before, with its own first byte. (If the string
    /// before was taken away, only that it's the prefix.)
    private mutating func writeNext() {
        guard strings.previous >= 0 else { return }
        // Unsafe: loads and a store of strings. Safe: codes in the table, and the queue's, at most `noCode`.
        let words = unsafe words, next = Int(unsafe queue[strings.place])
        let string = unsafe words[2 &* strings.previous &+ 1]
        if Self.lengthOf(string) == 0 {
            unsafe words[2 &* next &+ 1] = UInt64(truncatingIfNeeded: strings.previous) &<< 32
        } else {
            let extended = Self.extending(strings.previous, unsafe words[2 &* strings.previous].littleEndian, string, with: string &>> 48)
            unsafe words[2 &* next] = extended.tail.littleEndian
            unsafe words[2 &* next &+ 1] = extended.string
        }
    }

    /// Decodes from `start` until the cursor reaches `limit` or the input ends.
    @unsafe
    mutating func unshrink(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int
    ) throws(BytesError) -> Run {
        // Unsafe: the input's and the window's memory, and the table's. Safe: passed on with the bounds given.
        var run = start, lastOutput = start
        while true {
            let codes = unsafe Self.unshrinkFast(
                input, count, from: run, window, limit: limit, words, queue, width: strings.width, previous: strings.previous, place: strings.place,
                isFull: strings.freeWord == Self.bitWords
            )
            (run, strings.previous, strings.place) = (codes.run, codes.previous, codes.place)
            if unsafe Int(queue[strings.place]) == Self.noCode, strings.freeWord < Self.bitWords {
                fillQueue()
                writeNext()
            }
            guard run.cursor < limit, try unsafe readCode(input, count, at: &run, window) else { return run }
            // Control codes decode to nothing: the caller gets a turn now and then.
            if run.cursor != lastOutput.cursor {
                lastOutput = run
            } else if run.position &- lastOutput.position > silentInput &<< 3 {
                return run
            }
        }
    }

    struct Codes {
        var run: Run
        var previous: Int
        var place: Int
    }

    /// The code loop, while strings are in the table, there's a code for the next (or none is left: `isFull`), and the input isn't
    /// near its end.
    ///
    /// The next string to be added is there already, as if the next code's string started as the last one does: right if that
    /// code is its own (which then does), else its last byte is stored again.
    @unsafe @inline(never)
    private static func unshrinkFast(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int,
        _ words: UnsafeMutablePointer<UInt64>, _ queue: UnsafePointer<UInt16>, width: Int, previous: Int, place: Int,
        isFull: Bool
    ) -> Codes {
        // Unsafe: loads of the input, the strings and the queue, stores to the window and the strings. Safe: a refill has
        // `fastInput` bytes after the next to load; codes are below `codeCount`, and the queue's below or at `noCode`; the place
        // stops at the queue's end; the cursor starts below `limit`, which leaves the longest string and 8 bytes.
        let lastInput = count &- fastInput
        var next = Int(unsafe queue[place])
        var added = lengthOf(unsafe words[2 &* next &+ 1])
        guard start.position &>> 3 <= lastInput, previous >= 0, added > 0, next != noCode || isFull else { return Codes(run: start, previous: previous, place: place) }
        let mask = UInt64(1) &<< UInt64(truncatingIfNeeded: width) &- 1
        var bits = BitRegister<LeastSignificantFirst>(byteOffset: start.position &>> 3)
        unsafe bits.refill(from: input)
        bits.consume(bitCount: start.position & 7)
        var cursor = start.cursor, previous = previous, place = place
        // At the end for good, the place is one before it, which the next step makes up.
        if next == noCode { place &-= 1 }
        while cursor < limit, bits.nextByte <= lastInput {
            if bits.bitCount < width { unsafe bits.refill(from: input) }
            let code = Int(truncatingIfNeeded: bits.bits & mask)
            let tail = unsafe words[2 &* code], string = unsafe words[2 &* code &+ 1]
            let length = lengthOf(string)
            // A control code, or a string that isn't there.
            if unlikely(length == 0) { break }
            bits.consume(bitCount: width)
            unsafe UnsafeMutableRawPointer(words + 2 &* next).storeBytes(of: UInt8(truncatingIfNeeded: string &>> 48), toByteOffset: (added &- 1) & 7, as: UInt8.self)

            var end = (length &- 1) & ~7
            unsafe (window + cursor).storeBytes(of: tail.littleEndian, toByteOffset: end, as: UInt64.self)
            var link = string
            while end > 0 {
                end &-= 8
                let code = linkOf(link)
                unsafe (window + cursor).storeBytes(of: words[2 &* code].littleEndian, toByteOffset: end, as: UInt64.self)
                link = unsafe words[2 &* code &+ 1]
            }
            cursor &+= length

            place &+= 1
            next = Int(unsafe queue[place])
            let extended = extending(code, tail, string, with: string &>> 48)
            unsafe words[2 &* next] = extended.tail.littleEndian
            unsafe words[2 &* next &+ 1] = extended.string
            added = length &+ 1
            previous = code
            if unlikely(next == noCode) {
                place &-= 1
                if !isFull { break }
            }
        }
        if next == noCode { place &+= 1 }
        return Codes(run: Run(position: bits.bitPosition, cursor: cursor), previous: previous, place: place)
    }

    /// Reads one code, whatever it is: `false`, nothing changed, if the input ends in it.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a string that isn't in the table, a first code that isn't a byte, a control code
    ///   other than 1 and 2, or codes wider than 13 bits.
    @unsafe
    private mutating func readCode(
        _ input: UnsafeRawPointer, _ count: Int, at run: inout Run, _ window: UnsafeMutableRawPointer
    ) throws(BytesError) -> Bool {
        // Unsafe and safe as the code loop, but for the refill, which is bounded.
        var bits = BitRegister<LeastSignificantFirst>(byteOffset: run.position &>> 3)
        unsafe bits.refill(from: input, byteCount: count)
        bits.consume(bitCount: run.position & 7)
        let words = unsafe words, queue = unsafe queue
        let code = Int(truncatingIfNeeded: bits.read(bitCount: strings.width))
        let control = code == Self.controlCode ? Int(truncatingIfNeeded: bits.read(bitCount: strings.width)) : 0
        guard bits.bitPosition <= count &<< 3 else { return false }
        run.position = bits.bitPosition
        if code == Self.controlCode {
            switch control {
            case 1 where strings.width < 13: strings.width &+= 1
            case 2: clearStrings()
            default: throw .invalidValue
            }
            return true
        }
        guard strings.previous >= 0 || code < 256 else { throw .invalidValue }
        if Self.lengthOf(unsafe words[2 &* code &+ 1]) == 0 {
            // Not in the table, or added when its prefix wasn't: is it now?
            let prefix = Self.prefixOf(unsafe words[2 &* code &+ 1])
            guard prefix != 0, prefix != code, Self.lengthOf(unsafe words[2 &* prefix &+ 1]) > 0 else { throw .invalidValue }
            let byte = unsafe words[2 &* code].littleEndian & 0xFF
            let extended = Self.extending(prefix, unsafe words[2 &* prefix].littleEndian, unsafe words[2 &* prefix &+ 1], with: byte)
            unsafe words[2 &* code] = extended.tail.littleEndian
            unsafe words[2 &* code &+ 1] = extended.string
        }
        let string = unsafe words[2 &* code &+ 1]
        let first = UInt8(truncatingIfNeeded: string &>> 48)
        if strings.previous >= 0 {
            // The string before is added, its last byte now known.
            let next = Int(unsafe queue[strings.place])
            let added = Self.lengthOf(unsafe words[2 &* next &+ 1])
            unsafe UnsafeMutableRawPointer(words + 2 &* next).storeBytes(of: first, toByteOffset: max(added &- 1, 0) & 7, as: UInt8.self)
            if next != Self.noCode { strings.place &+= 1 }
        }
        var end = Self.lengthOf(string), link = code
        while end > 0 {
            let start = (end &- 1) & ~7
            unsafe (window + run.cursor).storeBytes(of: words[2 &* link], toByteOffset: start, as: UInt64.self)
            link = Self.linkOf(unsafe words[2 &* link &+ 1])
            end = start
        }
        run.cursor &+= Self.lengthOf(string)
        strings.previous = code
        writeNext()
        return true
    }

    /// Takes away the strings that aren't a prefix, and queues their codes in order.
    ///
    /// Two ways, so that a stream of nothing but clears costs what they change, not 8,192 codes each, and one that fills the table
    /// first, as every encoder does, pays nothing for that.
    private mutating func clearStrings() {
        // Unsafe: the word of the string the next code would add, which isn't there yet. Safe: the queue's are at most `noCode`.
        unsafe words[2 &* Int(queue[strings.place]) &+ 1] = 0
        if strings.place >= 512 { clearMany() } else { clearFew() }
        strings.place = 0
        strings.wasCleared = true
        writeNext()
    }

    /// ``clearStrings()`` over every code.
    private mutating func clearMany() {
        // Unsafe: loads and stores of the strings, the queue, and a flag for each code (where the counts are). Safe: prefixes are
        // codes a stream wrote, below `codeCount`, and the queue holds a place for each and its end.
        let words = unsafe words, queue = unsafe queue
        let isPrefix = unsafe workspace.pointer(Layout.extensions, as: UInt8.self)
        unsafe isPrefix.initialize(repeating: 0, count: Self.codeCount)
        for code in Self.firstStringCode..<Self.codeCount {
            unsafe isPrefix[Self.prefixOf(words[2 &* code &+ 1])] = 1
        }
        // Without a branch: which strings go is as good as random, and guessing took most of Shrink's time.
        var free = 0
        for code in Self.firstStringCode..<Self.codeCount {
            let stays = unsafe isPrefix[code]
            unsafe words[2 &* code &+ 1] &= 0 &- UInt64(stays)
            unsafe queue[free] = UInt16(truncatingIfNeeded: code)
            free &+= 1 &- Int(stays)
        }
        unsafe queue[free] = UInt16(truncatingIfNeeded: Self.noCode)
        strings.freeWord = Self.bitWords
        strings.isIndexed = false
    }

    /// ``clearStrings()`` by the codes' bits: 128 words of them, and a little for each string added since the last time and each
    /// taken away. After a ``clearMany()``, all are counted first, which the many strings before that one paid for.
    private mutating func clearFew() {
        // Unsafe: loads and stores of the strings, the queue, and the codes' bits and counts. Safe: codes, prefixes included, are
        // below `codeCount`, and the queue's before `place` are never its end.
        let words = unsafe words, queue = unsafe queue, extensions = unsafe extensions
        let used = unsafe bits(.used), prefixes = unsafe bits(.prefix), free = unsafe bits(.free), gone = unsafe bits(.gone)
        func count(_ code: Int) {
            let string = unsafe words[2 &* code &+ 1], prefix = Self.prefixOf(string)
            guard string != 0 else { return }
            unsafe used[code &>> 6] |= 1 &<< UInt64(truncatingIfNeeded: code)
            unsafe prefixes[prefix &>> 6] |= 1 &<< UInt64(truncatingIfNeeded: prefix)
            unsafe extensions[prefix] &+= 1
        }
        if strings.isIndexed {
            for place in 0..<strings.place { count(Int(unsafe queue[place])) }
        } else {
            unsafe used.update(repeating: 0, count: Self.bitWords)
            unsafe prefixes.update(repeating: 0, count: Self.bitWords)
            unsafe extensions.update(repeating: 0, count: Self.codeCount)
            for code in Self.firstStringCode..<Self.codeCount { count(code) }
            strings.isIndexed = true
        }
        for word in 0..<Self.bitWords {
            let prefix = unsafe prefixes[word]
            unsafe gone[word] = used[word] & ~prefix
            unsafe free[word] = ~prefix
            unsafe used[word] &= prefix
        }
        unsafe free[Self.firstStringCode / 64] &= .max &<< UInt64(Self.firstStringCode % 64)
        for word in 0..<Self.bitWords {
            var codes = unsafe gone[word]
            while codes != 0 {
                let code = word &<< 6 | codes.trailingZeroBitCount
                codes &= codes &- 1
                let prefix = Self.prefixOf(unsafe words[2 &* code &+ 1])
                unsafe words[2 &* code &+ 1] = 0
                // A prefix no string has any more goes the next time.
                let left = unsafe extensions[prefix] &- 1
                unsafe extensions[prefix] = left
                if left == 0 { unsafe prefixes[prefix &>> 6] &= ~(1 &<< UInt64(truncatingIfNeeded: prefix)) }
            }
        }
        strings.place = 0
        strings.freeWord = Self.firstStringCode / 64
        unsafe queue[0] = UInt16(truncatingIfNeeded: Self.noCode)
        fillQueue()
    }
}
