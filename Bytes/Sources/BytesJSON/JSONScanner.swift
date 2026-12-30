public import Bytes

/// Reads a JSON text from its start to its end, once: each value is checked, converted, and gone past in one step.
///
/// This is what ``JSONReadable`` types read themselves from. A type's own `read(from:)` takes one value and leaves the scanner after it:
///
/// ```swift
/// extension Celsius: JSONReadable {
///     static func read(from scanner: inout JSONScanner) -> Celsius? {
///         Double.read(from: &scanner).map(Celsius.init)
///     }
/// }
/// ```
///
/// Everything here checks where it is, so no use of it, however wrong, reads outside the text. Once something has failed, everything after it fails as well.
@safe @frozen public struct JSONScanner: ~Escapable {
    // Where the next thing starts depends on how long this one is, and so on through the whole text: a chain of loads that depend on each other. So lengths become branches (`foreseen`),
    // and with those guessed right, as they are where values are alike, everything after them has started already.
    //
    // What keeps loads inside the text:
    // - `next` checks, and is 0 at the end, which is no part of any value. All public methods start with it.
    // - The text's last byte is a closing bracket. So a byte that has been found to be a blank, a quote, a digit, a comma, or a colon isn't the last: there's one after it.
    // - In a string it could be the last byte, so those only look for their end before it.
    // - A load of more than a byte has a check of its own, at its own place.

    /// The text up to its last closing bracket.
    @export(implementation) let bytes: UncheckedRawSpan
    /// Where the next thing starts; negative after a failure.
    @export(implementation) var position: Int
    /// What seldom changes, shared by all copies. (Apart, so that a scanner is four words: Swift gives functions up to four in registers, and a larger one in memory, which it then stays in for
    /// as long as the function that calls them runs. Numbers took a third longer with six.)
    @export(implementation) let state: UnsafeMutablePointer<State>

    /// What all copies of a scanner share.
    @usableFromInline struct State {
        /// What stopped the reading.
        @usableFromInline var failure: JSONReadingError?
        /// How many more arrays and objects may be inside each other here.
        @usableFromInline var remainingDepth = 0
        /// Below how many more it's deep already: arrays then don't put elements on the stack.
        @usableFromInline var deepAt = 0
        /// In the lowest bit whether the text is ASCII. Above it the tag of the enum whose value is read here: ten bits for how many more arrays and objects may be inside its object, and then its place
        /// in the text; 0 if there's none. (One word for both, so that each text has as few to set as without tags.)
        @usableFromInline var marks = 0

        @inlinable init() {}

        @inlinable var isASCII: Bool {
            @inline(always) get { marks & 1 != 0 }
            @inline(always) set { marks = marks & ~1 | (newValue ? 1 : 0) }
        }
    }

    /// - Precondition: Unsafe: `text` is UTF-8 and ends with a closing bracket, and `state` stays as long as the scanner and its copies.
    @unsafe @usableFromInline @_lifetime(copy text)
    init(_ text: RawSpan, state: UnsafeMutablePointer<State>) {
        bytes = UncheckedRawSpan(text)
        unsafe self.state = state
        position = 0
    }

    // Unsafe, both: the pointer to what's shared. Safe: it stays as long as the scanner (the initializer's precondition), and these are the only looks at it.

    @export(implementation)
    var remainingDepth: Int {
        @inline(always) get { unsafe state.pointee.remainingDepth }
        @inline(always) nonmutating set { unsafe state.pointee.remainingDepth = newValue }
    }

    /// Whether this is inside more than 32 arrays and objects.
    @export(implementation)
    var isDeep: Bool { @inline(always) get { unsafe state.pointee.remainingDepth < state.pointee.deepAt } }

    @export(implementation)
    var marks: Int {
        @inline(always) get { unsafe state.pointee.marks }
        @inline(always) nonmutating set { unsafe state.pointee.marks = newValue }
    }

    @export(implementation)
    var isASCII: Bool { @inline(always) get { unsafe state.pointee.isASCII } }

    // MARK: Loads

    // Unsafe, the three of them: unchecked loads. Safe: the callers have checked the place, or know it by the rules above.

    @export(implementation) @inline(always)
    func byte(_ place: Int) -> UInt8 { unsafe bytes.byte(at: place) }

    @export(implementation) @inline(always)
    func word(_ place: Int) -> UInt64 { unsafe bytes.eightBytes(at: place) }

    @export(implementation) @inline(always)
    func lanes(_ place: Int) -> SIMD16<UInt8> { unsafe bytes.sixteenBytes(at: place) }

    /// How many bytes the text has.
    @export(implementation) @inline(always)
    var byteCount: Int { bytes.byteCount }

    @export(implementation)
    var text: RawSpan { @_lifetime(copy self) @inline(always) get { bytes.span } }

    @export(implementation) @inline(always)
    func has(_ count: Int, at place: Int) -> Bool { place &+ count <= byteCount }

    /// The next byte, which tells what's there; 0 at the end and after a failure.
    @export(implementation) @inline(always)
    var next: UInt8 { UInt(bitPattern: position) < UInt(bitPattern: byteCount) ? byte(position) : 0 }

    /// Whether something was wrong.
    @export(implementation) @inline(always)
    public var hasFailed: Bool { position < 0 }

    // MARK: Blanks

    /// The first place from `start` on that isn't a blank.
    ///
    /// - Precondition: `start` is in the text.
    @export(implementation) @inline(always)
    func afterBlanks(_ start: Int) -> Int {
        let first = byte(start)
        if first > 0x20 { return start }
        if first == 0x20, byte(start &+ 1) > 0x20 { return start &+ 1 }
        return afterManyBlanks(start)
    }

    @export(implementation) @inline(always)
    func afterManyBlanks(_ start: Int) -> Int {
        var place = start
        while has(16, at: place) {
            let index = lanes(place).jsonBlankCount
            if index < 16 { return place &+ foreseen(index) }
            place &+= 16
        }
        while byte(place).isBlank { place &+= 1 }
        return place
    }

    // MARK: Strings

    /// Where the string whose bytes start at `start` stops being plain: its closing quote, a backslash, a control character, or the text's last byte.
    ///
    /// - Precondition: `start` is in the text.
    @export(implementation) @inline(always)
    func plainEnd(_ start: Int, isName: Bool) -> Int {
        guard has(17, at: start) else { return shortEnd(start) }
        let index = lanes(start).jsonPlainCount
        // (Objects' names come again, in the same order, so their lengths can be foreseen. Other strings' can only by a CPU that has read the same text before.)
        return index < 16 ? start &+ (isName ? foreseen(index) : index) : longEnd(start &+ 16)
    }

    @usableFromInline @inline(never)
    func longEnd(_ start: Int) -> Int {
        var place = start
        while has(65, at: place) {
            let first = lanes(place).jsonPlainEnds .| lanes(place &+ 16).jsonPlainEnds, second = lanes(place &+ 32).jsonPlainEnds .| lanes(place &+ 48).jsonPlainEnds
            if ByteMatches(first .| second).any { break }
            place &+= 64
        }
        while has(33, at: place) {
            let first = lanes(place).jsonPlainEnds, second = lanes(place &+ 16).jsonPlainEnds
            if ByteMatches(first .| second).any {
                let index = first.firstLane
                return place &+ (index < 16 ? index : 16 &+ second.firstLane)
            }
            place &+= 32
        }
        return shortEnd(place)
    }

    @usableFromInline @inline(never)
    func shortEnd(_ start: Int) -> Int {
        var place = start
        while place < byteCount &- 1 {
            let byte = byte(place)
            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") || byte < 0x20 { break }
            place &+= 1
        }
        return place
    }

    /// From a string's first backslash to its closing quote: where that is, and how many bytes shorter the string is without its escapes; `nil` if something's wrong.
    @usableFromInline @inline(never)
    func escapes(from start: Int) -> (end: Int, saved: Int)? {
        var place = start, saved = 0
        // 64 bytes at a time, however many escapes are in them: a jump for each would be foreseen wrongly, as they're anywhere. `place` is never within an escape.
        while has(65, at: place) {
            let block = ByteBlock(lanes(place), lanes(place &+ 16), lanes(place &+ 32), lanes(place &+ 48))
            let backslashes = block.mask { $0.matching(UInt8(ascii: "\\")) }
            // The bytes after the backslashes that start an escape, which every other one in a run of them does: those at a run's start and at even places from there. (`odd` makes the
            // subtraction's borrow stop at the right one.)
            let odd: UInt64 = 0xAAAA_AAAA_AAAA_AAAA, codes = (((backslashes &<< 1 | odd) &- backslashes) ^ odd) ^ backslashes
            let ends = block.mask { $0.matching(UInt8(ascii: "\"")) } & ~codes, isBefore = (ends &- 1) & ~ends
            guard block.mask({ ByteMatches($0.vector .< SIMD16(repeating: 0x20)) }) & isBefore == 0 else { return nil }
            let others = codes & isBefore & ~block.mask { $0.matching(.jsonEscapes) }
            if likely(others == 0) {
                saved &+= (codes & isBefore).nonzeroBitCount
                if ends != 0 { return (place &+ ends.trailingZeroBitCount, saved) }
                // (An escape that starts at the last byte is the next block's.)
                place &+= 64 &- Int(truncatingIfNeeded: (backslashes & ~codes) &>> 63)
                continue
            }
            // The first that isn't a letter alone, and those that follow it directly.
            let index = others.trailingZeroBitCount
            saved &+= (codes & ~(~0 &<< UInt64(index))).nonzeroBitCount
            place &+= index &- 1
            guard has(17, at: place) else { break }
            repeat {
                guard let escape = unicodeEscape(at: place) else { return nil }
                place &+= escape.count
                saved &+= escape.saved
            } while has(17, at: place) && byte(place) == UInt8(ascii: "\\") && byte(place &+ 1) == UInt8(ascii: "u")
        }
        while true {
            // (An escape has up to 12 bytes, and the closing quote is before the last byte.)
            guard has(17, at: place) else { return lastEscapes(from: place, saved: saved) }
            if byte(place) == UInt8(ascii: "\\") {
                if byte(place &+ 1).isJSONEscape {
                    place &+= 2
                    saved &+= 1
                    continue
                }
                guard let escape = unicodeEscape(at: place) else { return nil }
                place &+= escape.count
                saved &+= escape.saved
                continue
            }
            let index = lanes(place).jsonPlainCount
            place &+= index
            if index == 16 { continue }
            if byte(place) == UInt8(ascii: "\"") { return (place, saved) }
            if byte(place) != UInt8(ascii: "\\") { return nil }
        }
    }

    /// How long the `\u…` at `place` is, with the second of a pair, and how many bytes shorter the character is; `nil` if it isn't one.
    ///
    /// - Precondition: There are 12 bytes, and the first is a backslash.
    @inline(__always)
    private func unicodeEscape(at place: Int) -> (count: Int, saved: Int)? {
        let unit = codeUnit(at: place &+ 2)
        guard byte(place &+ 1) == UInt8(ascii: "u"), unit <= 0xFFFF else { return nil }
        guard unit & 0xF800 == 0xD800 else { return (6, unit < 0x80 ? 5 : unit < 0x800 ? 4 : 3) }
        // A high surrogate, and a low one as its own escape.
        guard unit < 0xDC00, byte(place &+ 6) == UInt8(ascii: "\\"), byte(place &+ 7) == UInt8(ascii: "u"), codeUnit(at: place &+ 8) & ~0x3FF == 0xDC00 else { return nil }
        return (12, 8)
    }

    /// The same for a string's last bytes, one at a time.
    @inline(never)
    private func lastEscapes(from start: Int, saved: Int) -> (end: Int, saved: Int)? {
        var place = start, saved = saved
        let last = byteCount &- 1
        while place < last {
            let byte = byte(place)
            if byte == UInt8(ascii: "\"") { return (place, saved) }
            guard byte >= 0x20 else { return nil }
            place &+= 1
            guard byte == UInt8(ascii: "\\") else { continue }
            guard place < last else { return nil }
            let code = self.byte(place)
            place &+= 1
            guard code == UInt8(ascii: "u") else {
                guard code.isJSONEscape else { return nil }
                saved &+= 1
                continue
            }
            guard has(5, at: place) else { return nil }
            let unit = codeUnit(at: place)
            guard unit <= 0xFFFF else { return nil }
            place &+= 4
            guard unit & 0xF800 == 0xD800 else {
                saved &+= unit < 0x80 ? 5 : unit < 0x800 ? 4 : 3
                continue
            }
            guard unit < 0xDC00, has(7, at: place), self.byte(place) == UInt8(ascii: "\\"), self.byte(place &+ 1) == UInt8(ascii: "u"),
                  codeUnit(at: place &+ 2) & ~0x3FF == 0xDC00 else { return nil }
            place &+= 6
            saved &+= 8
        }
        return nil
    }

    /// Four hexadecimal digits; all bits set if they aren't.
    @inline(__always)
    private func codeUnit(at place: Int) -> UInt32 {
        // Unsafe: an unchecked load. Safe: the callers have checked for the four.
        let digits = unsafe bytes.fourBytes(at: place).byteSwapped, low = digits & 0x7F7F_7F7F
        // `0` to `9` and `A` to `F` in either case, each byte's answer in its high bit. (No carries between bytes: they're below 0x80.)
        let isDigit = (low &+ 0x5050_5050) & ~(low &+ 0x4646_4646), letters = low | 0x2020_2020
        let isLetter = (letters &+ 0x1F1F_1F1F) & ~(letters &+ 0x1919_1919)
        guard (isDigit | isLetter) & ~digits & 0x8080_8080 == 0x8080_8080 else { return .max }
        let values = (digits & 0x0F0F_0F0F) &+ (digits &>> 6 & 0x0101_0101) &* 9, pairs = values | values &>> 4
        return pairs & 0xFF | pairs &>> 8 & 0xFF00
    }

    /// The string that starts at `quote`: where its bytes end, and how many fewer they are without escapes; a negative end if it isn't one.
    ///
    /// - Precondition: There's a quote at `quote`.
    @export(implementation) @inline(always)
    func string(at quote: Int, isName: Bool = false) -> (end: Int, saved: Int) {
        let end = plainEnd(quote &+ 1, isName: isName)
        if byte(end) == UInt8(ascii: "\"") { return (end, 0) }
        guard byte(end) == UInt8(ascii: "\\") else { return (-1, 0) }
        return escapes(from: end) ?? (-1, 0)
    }

    // MARK: Numbers

    /// A number's digits, and what follows from them.
    @usableFromInline @frozen struct Number {
        /// The value of its digits, all of them, if it has no more than 19.
        @usableFromInline var digits: UInt64
        /// What they have to be multiplied by, as a power of ten.
        @usableFromInline var exponent: Int
        @usableFromInline var isNegative: Bool
        /// Whether it has neither a fraction nor an exponent.
        @usableFromInline var isInteger: Bool
        /// Whether it has more digits than that, so that only its text tells its value.
        @usableFromInline var isLong: Bool
        /// The place after it; negative if it isn't one.
        @usableFromInline var end: Int

        @inlinable @inline(always)
        init(digits: UInt64 = 0, exponent: Int = 0, isNegative: Bool = false, isInteger: Bool = false, isLong: Bool = false, end: Int) {
            self.digits = digits
            self.exponent = exponent
            self.isNegative = isNegative
            self.isInteger = isInteger
            self.isLong = isLong
            self.end = end
        }
    }

    /// Up to 23 digits from `start` on, after others: the value of all, and how many these are; more than 23 if there are.
    ///
    /// By branches on how many eights there are, and in the last on how many digits.
    ///
    /// - Precondition: 24 bytes from `start` on are in the text.
    @export(implementation) @inline(always)
    func digits(at start: Int, after leading: UInt64) -> (value: UInt64, count: Int) {
        let first = word(start) ^ 0x3030_3030_3030_3030, firstEnds = first.digitEnds
        if firstEnds != 0 {
            let count = firstEnds.trailingZeroBitCount &>> 3
            return (first.appended(count, to: leading), foreseen(below8: count))
        }
        let value = leading &* 100_000_000 &+ first.eightDigits, second = word(start &+ 8) ^ 0x3030_3030_3030_3030, secondEnds = second.digitEnds
        if secondEnds != 0 {
            let count = secondEnds.trailingZeroBitCount &>> 3
            return (second.appended(count, to: value), 8 &+ foreseen(below8: count))
        }
        let third = word(start &+ 16) ^ 0x3030_3030_3030_3030, thirdEnds = third.digitEnds, count = thirdEnds.trailingZeroBitCount &>> 3
        guard thirdEnds != 0 else { return (0, 24) }
        return (third.appended(count, to: value &* 100_000_000 &+ second.eightDigits), 16 &+ count)
    }

    /// The number that starts at `start`, whose byte is a minus or a digit, or something else that comes before `:`.
    ///
    /// - Precondition: `start` is in the text.
    @export(implementation) @inline(always)
    func number(at start: Int) -> Number {
        // A minus, 2 digits, up to 17 more, a point, up to 18 more, `e`, a sign, and 3 digits, and what's looked at after them: 24 bytes from the 22nd on is the farthest.
        guard has(64, at: start) else { return lastNumber(at: start) }
        let isNegative = byte(start) == UInt8(ascii: "-")
        var place = start &+ (isNegative ? 1 : 0)
        // The whole part mostly has a digit or a few.
        var value = UInt64(byte(place) ^ 0x30), digitCount = 1, exponent = 0
        guard value <= 9 else { return Number(end: -1) }
        place &+= 1
        let second = UInt64(byte(place) ^ 0x30)
        if second <= 9 {
            // (No zeros before a number.)
            guard value != 0 else { return Number(end: -1) }
            value = value &* 10 &+ second
            digitCount = 2
            place &+= 1
            if byte(place) ^ 0x30 <= 9 {
                let others = digits(at: place, after: value)
                value = others.value
                digitCount &+= others.count
                place &+= others.count
                guard digitCount <= 19 else { return longNumber(at: start) }
            }
        }
        let point = byte(place)
        if point == UInt8(ascii: ".") {
            let fraction = digits(at: place &+ 1, after: value)
            guard fraction.count > 0 else { return Number(end: -1) }
            guard digitCount &+ fraction.count <= 19 else { return longNumber(at: start) }
            value = fraction.value
            exponent = 0 &- fraction.count
            place &+= 1 &+ fraction.count
            guard byte(place) | 0x20 == UInt8(ascii: "e") else { return Number(digits: value, exponent: exponent, isNegative: isNegative, end: place) }
        } else if point | 0x20 != UInt8(ascii: "e") {
            return Number(digits: value, isNegative: isNegative, isInteger: true, end: place)
        }
        let sign = byte(place &+ 1), isBelow = sign == UInt8(ascii: "-")
        place &+= isBelow || sign == UInt8(ascii: "+") ? 2 : 1
        var power = Int(byte(place) ^ 0x30)
        guard power <= 9 else { return Number(end: -1) }
        place &+= 1
        if byte(place) ^ 0x30 <= 9 {
            power = power &* 10 &+ Int(byte(place) ^ 0x30)
            place &+= 1
            guard byte(place) ^ 0x30 > 9 else { return longNumber(at: start) }
        }
        return Number(digits: value, exponent: exponent &+ (isBelow ? 0 &- power : power), isNegative: isNegative, end: place)
    }

    /// The same in the text's last bytes: in a copy, with zeros after them.
    @usableFromInline @inline(never)
    func lastNumber(at start: Int) -> Number {
        var room = InlineArray<16, UInt64>(repeating: 0)
        let count = byteCount &- start
        // Unsafe: a span over the copy. Safe: it's gone before the copy is.
        return withUnsafeMutableBytes(of: &room) { room in
            for index in 0..<count { unsafe room[index] = byte(start &+ index) }
            var number = unsafe JSONScanner(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(room)), state: state).number(at: 0)
            // (Zeros aren't part of a number, so it ends in the text.)
            if number.end >= 0 { number.end &+= start }
            return number
        }
    }

    /// The same for one with more digits: where it ends.
    @usableFromInline @inline(never)
    func longNumber(at start: Int) -> Number {
        // (The text's last byte isn't a digit, a sign, a point, or an `e`, so what's after one of those is in the text.)
        var place = start
        func digits() -> Bool {
            let first = place
            while byte(place).isASCIIDigit { place &+= 1 }
            return place > first
        }
        var number = Number(isInteger: true, isLong: true, end: -1)
        if byte(place) == UInt8(ascii: "-") {
            number.isNegative = true
            place &+= 1
        }
        guard byte(place) != UInt8(ascii: "0") || !byte(place &+ 1).isASCIIDigit, digits() else { return number }
        if byte(place) == UInt8(ascii: ".") {
            number.isInteger = false
            place &+= 1
            guard digits() else { return number }
        }
        if byte(place) | 0x20 == UInt8(ascii: "e") {
            number.isInteger = false
            place &+= 1
            if byte(place) == UInt8(ascii: "-") || byte(place) == UInt8(ascii: "+") { place &+= 1 }
            guard digits() else { return number }
        }
        number.end = place
        return number
    }

    /// Where the word at `start` ends; negative if it isn't one.
    ///
    /// - Precondition: `start` is in the text.
    @export(implementation) @inline(always)
    func wordEnd(at start: Int) -> Int {
        guard has(5, at: start) else { return -1 }
        // Unsafe: an unchecked load. Safe: just checked.
        let four = unsafe bytes.fourBytes(at: start)
        if four == 0x6575_7274 || four == 0x6C6C_756E { return start &+ 4 }
        return four == 0x736C_6166 && byte(start &+ 4) == UInt8(ascii: "e") ? start &+ 5 : -1
    }

    /// The place after a colon and the blanks around it; negative if there's none.
    ///
    /// - Precondition: `start` is in the text.
    @export(implementation) @inline(always)
    func afterColon(_ start: Int) -> Int {
        var place = start
        if byte(place) != UInt8(ascii: ":") {
            place = afterBlanks(place)
            guard byte(place) == UInt8(ascii: ":") else { return -1 }
        }
        return afterBlanks(place &+ 1)
    }
}

// MARK: - Lengths by foresight

/// `count`, by a branch for each of its values from 0 to 15: what's computed from it doesn't wait for it, as long as the branch is guessed right.
@inlinable @inline(always)
func foreseen(_ count: Int) -> Int {
    // (Without the barriers, LLVM makes the whole of it `count` again.)
    switch count {
    case 0: optimizerBarrier(0)
    case 1: optimizerBarrier(1)
    case 2: optimizerBarrier(2)
    case 3: optimizerBarrier(3)
    case 4: optimizerBarrier(4)
    case 5: optimizerBarrier(5)
    case 6: optimizerBarrier(6)
    case 7: optimizerBarrier(7)
    case 8: optimizerBarrier(8)
    case 9: optimizerBarrier(9)
    case 10: optimizerBarrier(10)
    case 11: optimizerBarrier(11)
    case 12: optimizerBarrier(12)
    case 13: optimizerBarrier(13)
    case 14: optimizerBarrier(14)
    default: optimizerBarrier(15)
    }
}

/// The same for 0 to 7.
@inlinable @inline(always)
func foreseen(below8 count: Int) -> Int {
    switch count {
    case 0: optimizerBarrier(0)
    case 1: optimizerBarrier(1)
    case 2: optimizerBarrier(2)
    case 3: optimizerBarrier(3)
    case 4: optimizerBarrier(4)
    case 5: optimizerBarrier(5)
    case 6: optimizerBarrier(6)
    default: optimizerBarrier(7)
    }
}

// MARK: - Bytes

extension SIMD16<UInt8> {
    /// How many blanks there are before the first other byte.
    @inlinable @inline(always)
    var jsonBlankCount: Int {
        if ByteLanes.isLookupVectorized {
            // Each blank is the only one with its low four bits: the blank with a byte's four, or 0 (which no byte with those is), and whether that's the byte.
            let blanks = bitCast(SIMD2<UInt64>(0x20, 0x0000_0D00_000A_0900), to: SIMD16<UInt8>.self)
            return (ByteLanes(self & SIMD16(repeating: 0x0F)).lookup(in: blanks) .!= self).firstLane
        }
        return (.!(self .== SIMD16(repeating: 0x20) .| self .== SIMD16(repeating: 0x0A) .| self .== SIMD16(repeating: 0x0D) .| self .== SIMD16(repeating: 0x09))).firstLane
    }

    /// Quotes, backslashes, and control characters.
    @inlinable @inline(always)
    var jsonPlainEnds: SIMDMask<SIMD16<Int8>> {
        self .== SIMD16(repeating: UInt8(ascii: "\"")) .| self .== SIMD16(repeating: UInt8(ascii: "\\")) .| self .< SIMD16(repeating: 0x20)
    }

    /// How many bytes there are before the first of them.
    @inlinable @inline(always)
    var jsonPlainCount: Int { jsonPlainEnds.firstLane }
}

extension ASCIISet {
    /// What may come after a backslash, but `u`: `"`, `/`, `\`, `b`, `f`, `n`, `r`, `t`.
    static var jsonEscapes: ASCIISet { ASCIISet(columns: 0x0000_C400_8000_4000_0000_0000_2000_4004) }
}

extension UInt8 {
    @inlinable @inline(always)
    var isBlank: Bool { self == 0x20 || self == 0x0A || self == 0x0D || self == 0x09 }

    /// Whether it may come after a backslash, but `u`.
    @inline(__always)
    var isJSONEscape: Bool {
        // `"` 0x22, `/` 0x2F, `\` 0x5C, `b` 0x62, `f` 0x66, `n` 0x6E, `r` 0x72, `t` 0x74.
        let low: UInt64 = 1 << 0x22 | 1 << 0x2F, high: UInt64 = 1 << 0x1C | 1 << 0x22 | 1 << 0x26 | 1 << 0x2E | 1 << 0x32 | 1 << 0x34
        return self < 0x80 && (self < 0x40 ? low : high) &>> UInt64(self & 0x3F) & 1 != 0
    }
}

/// Eight bytes, the first one lowest, from which `0` has been taken by `^`: digits are 0 to 9.
extension UInt64 {
    /// The high bit of each byte that isn't a digit. (A carry out of one only reaches bytes after it: the first is right.)
    @inlinable @inline(always)
    var digitEnds: UInt64 { ((self &+ 0x7676_7676_7676_7676) | self) & 0x8080_8080_8080_8080 }

    @inlinable @inline(always)
    var eightDigits: UInt64 {
        let pairs = (self &* (10 << 8 + 1)) &>> 8 & 0x00FF_00FF_00FF_00FF, fours = (pairs &* (100 << 16 + 1)) &>> 16 & 0x0000_FFFF_0000_FFFF
        return (fours &* (10000 << 32 + 1)) &>> 32
    }

    /// The value of `leading`'s digits and the first `count` of these, 0 to 7.
    @inlinable @inline(always)
    func appended(_ count: Int, to leading: UInt64) -> UInt64 {
        // (By 64 less 8 for each, in two steps: a shift by 64 would be one by 0.)
        leading &* powerOfTen(count) &+ ((self &<< 8) &<< UInt64(truncatingIfNeeded: 56 &- 8 &* count)).eightDigits
    }
}

/// 10^`exponent`, for 0 to 7.
@inlinable @inline(always)
func powerOfTen(_ exponent: Int) -> UInt64 {
    // (LLVM makes this a table among the constants. An array in a function is put on the stack again for each use, and a global one is found by a call from another module.)
    switch exponent & 7 {
    case 0: 1
    case 1: 10
    case 2: 100
    case 3: 1000
    case 4: 10000
    case 5: 100_000
    case 6: 1_000_000
    default: 10_000_000
    }
}
