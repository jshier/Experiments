// Side experiments, not rungs: the character lookup written as control flow instead of a table, in two of the ladder's
// loops. Each loop is shared (`@inline(__always)`, taking the lookup as a closure that inlines away), so each public
// function differs from step 4a or 4c only in how one character becomes its 6-bit value.

// A `switch` over ranges, as most people write it.
@inline(__always)
func switchValue(_ c: UInt8) -> UInt8 {
    switch c {
    case UInt8(ascii: "A")...UInt8(ascii: "Z"): c &- 65
    case UInt8(ascii: "a")...UInt8(ascii: "z"): c &- 71
    case UInt8(ascii: "0")...UInt8(ascii: "9"): c &+ 4
    case UInt8(ascii: "+"): 62
    case UInt8(ascii: "/"): 63
    default: 0xFF
    }
}

// The same tests as an `if` chain.
@inline(__always)
func ifValue(_ c: UInt8) -> UInt8 {
    if c >= UInt8(ascii: "A"), c <= UInt8(ascii: "Z") {
        c &- 65
    } else if c >= UInt8(ascii: "a"), c <= UInt8(ascii: "z") {
        c &- 71
    } else if c >= UInt8(ascii: "0"), c <= UInt8(ascii: "9") {
        c &+ 4
    } else if c == UInt8(ascii: "+") {
        62
    } else if c == UInt8(ascii: "/") {
        63
    } else {
        0xFF
    }
}

// The big switch: every character its own case. LLVM turns it into a range check and an 80-entry table; the SIL
// inliner declines `@inline(__always)` for its size (a call per character), so it is forced.
@inline(always)
func bigSwitchValue(_ c: UInt8) -> UInt8 {
    switch c {
    case UInt8(ascii: "A"): 0
    case UInt8(ascii: "B"): 1
    case UInt8(ascii: "C"): 2
    case UInt8(ascii: "D"): 3
    case UInt8(ascii: "E"): 4
    case UInt8(ascii: "F"): 5
    case UInt8(ascii: "G"): 6
    case UInt8(ascii: "H"): 7
    case UInt8(ascii: "I"): 8
    case UInt8(ascii: "J"): 9
    case UInt8(ascii: "K"): 10
    case UInt8(ascii: "L"): 11
    case UInt8(ascii: "M"): 12
    case UInt8(ascii: "N"): 13
    case UInt8(ascii: "O"): 14
    case UInt8(ascii: "P"): 15
    case UInt8(ascii: "Q"): 16
    case UInt8(ascii: "R"): 17
    case UInt8(ascii: "S"): 18
    case UInt8(ascii: "T"): 19
    case UInt8(ascii: "U"): 20
    case UInt8(ascii: "V"): 21
    case UInt8(ascii: "W"): 22
    case UInt8(ascii: "X"): 23
    case UInt8(ascii: "Y"): 24
    case UInt8(ascii: "Z"): 25
    case UInt8(ascii: "a"): 26
    case UInt8(ascii: "b"): 27
    case UInt8(ascii: "c"): 28
    case UInt8(ascii: "d"): 29
    case UInt8(ascii: "e"): 30
    case UInt8(ascii: "f"): 31
    case UInt8(ascii: "g"): 32
    case UInt8(ascii: "h"): 33
    case UInt8(ascii: "i"): 34
    case UInt8(ascii: "j"): 35
    case UInt8(ascii: "k"): 36
    case UInt8(ascii: "l"): 37
    case UInt8(ascii: "m"): 38
    case UInt8(ascii: "n"): 39
    case UInt8(ascii: "o"): 40
    case UInt8(ascii: "p"): 41
    case UInt8(ascii: "q"): 42
    case UInt8(ascii: "r"): 43
    case UInt8(ascii: "s"): 44
    case UInt8(ascii: "t"): 45
    case UInt8(ascii: "u"): 46
    case UInt8(ascii: "v"): 47
    case UInt8(ascii: "w"): 48
    case UInt8(ascii: "x"): 49
    case UInt8(ascii: "y"): 50
    case UInt8(ascii: "z"): 51
    case UInt8(ascii: "0"): 52
    case UInt8(ascii: "1"): 53
    case UInt8(ascii: "2"): 54
    case UInt8(ascii: "3"): 55
    case UInt8(ascii: "4"): 56
    case UInt8(ascii: "5"): 57
    case UInt8(ascii: "6"): 58
    case UInt8(ascii: "7"): 59
    case UInt8(ascii: "8"): 60
    case UInt8(ascii: "9"): 61
    case UInt8(ascii: "+"): 62
    case UInt8(ascii: "/"): 63
    default: 0xFF
    }
}

// Step 4a's loop: one character at a time, checked subscripts, `append`.
@inline(__always)
func decodeByCharacter(_ input: Span<UInt8>, _ value: (UInt8) -> UInt8) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    var padding = 0
    if count > 0, input[count - 1] == UInt8(ascii: "=") { padding += 1 }
    if count > 1, input[count - 2] == UInt8(ascii: "=") { padding += 1 }
    let characterCount = count - padding
    return try? [UInt8](capacity: characterCount * 6 / 8) { (output: inout OutputSpan<UInt8>) throws(InvalidBase64) in
        var bits: UInt32 = 0
        var bitCount = 0
        for index in 0..<characterCount {
            let value = value(input[index])
            guard value != 0xFF else { throw InvalidBase64() }
            bits = bits << 6 | UInt32(value)
            bitCount += 6
            if bitCount >= 8 {
                bitCount -= 8
                output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
            }
        }
        guard bits & ((1 << UInt32(bitCount)) - 1) == 0 else { throw InvalidBase64() }
    }
}

// Step 4c's loop: groups of 4, one check before the loop, unchecked access.
@inline(__always)
func decodeByGroup(_ input: Span<UInt8>, _ value: (UInt8) -> UInt8) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    guard count > 0 else { return [] }
    let padding = (input[count - 1] == UInt8(ascii: "=") ? 1 : 0) + (input[count - 2] == UInt8(ascii: "=") ? 1 : 0)
    var bytes = [UInt8](repeating: 0, count: count / 4 * 3 - padding)
    var output = bytes.mutableSpan
    let groups = count / 4 - 1
    // As in step 4c: the one check that makes every index below safe (input up to groups * 4 - 1, output up to
    // groups * 3 - 1).
    precondition(groups * 4 <= input.count && groups * 3 <= output.count)
    for group in 0..<groups {
        // Safe: group < groups, and the precondition above covers every unchecked index in this loop.
        let a = unsafe value(input[unchecked: group * 4]), b = unsafe value(input[unchecked: group * 4 + 1])
        let c = unsafe value(input[unchecked: group * 4 + 2]), d = unsafe value(input[unchecked: group * 4 + 3])
        guard (a | b | c | d) < 64 else { return nil }
        unsafe output[unchecked: group * 3] = a << 2 | b >> 4
        unsafe output[unchecked: group * 3 + 1] = b << 4 | c >> 2
        unsafe output[unchecked: group * 3 + 2] = c << 6 | d
    }
    return finishLastGroup(input, padding: padding, &output) ? bytes : nil
}

@inline(never)
public func decodeStep4aSwitch(_ input: Span<UInt8>) -> [UInt8]? { decodeByCharacter(input, switchValue) }

@inline(never)
public func decodeStep4aIf(_ input: Span<UInt8>) -> [UInt8]? { decodeByCharacter(input, ifValue) }

@inline(never)
public func decodeStep4aBigSwitch(_ input: Span<UInt8>) -> [UInt8]? { decodeByCharacter(input, bigSwitchValue) }

@inline(never)
public func decodeStep4cSwitch(_ input: Span<UInt8>) -> [UInt8]? { decodeByGroup(input, switchValue) }

@inline(never)
public func decodeStep4cIf(_ input: Span<UInt8>) -> [UInt8]? { decodeByGroup(input, ifValue) }

@inline(never)
public func decodeStep4cBigSwitch(_ input: Span<UInt8>) -> [UInt8]? { decodeByGroup(input, bigSwitchValue) }

// The early steps' versions: step 0's loop (Characters, `append`) and step 1's loop (`utf8` bytes, `append`), each
// with the lookup written as control flow in place of the dictionary or the table.

// A `switch` over Character ranges. A range admits more than ASCII ("A"..."Z" holds U+212A KELVIN SIGN, canonically
// "K", and a letter with a combining mark), so the value comes from `asciiValue`, which is nil for those (a `!` would
// trap on them).
@inline(__always)
func characterSwitchValue(_ c: Character) -> UInt8 {
    switch c {
    case "A"..."Z": c.asciiValue.map { $0 &- 65 } ?? 0xFF
    case "a"..."z": c.asciiValue.map { $0 &- 71 } ?? 0xFF
    case "0"..."9": c.asciiValue.map { $0 &+ 4 } ?? 0xFF
    case "+": 62
    case "/": 63
    default: 0xFF
    }
}

// The same tests as an `if` chain.
@inline(__always)
func characterIfValue(_ c: Character) -> UInt8 {
    if c >= "A", c <= "Z" {
        c.asciiValue.map { $0 &- 65 } ?? 0xFF
    } else if c >= "a", c <= "z" {
        c.asciiValue.map { $0 &- 71 } ?? 0xFF
    } else if c >= "0", c <= "9" {
        c.asciiValue.map { $0 &+ 4 } ?? 0xFF
    } else if c == "+" {
        62
    } else if c == "/" {
        63
    } else {
        0xFF
    }
}

// The big switch over Characters: every character its own case. Equality is canonical equivalence, so U+212A KELVIN
// SIGN matches "K", as it does as step 0's dictionary key.
@inline(always)
func characterBigSwitchValue(_ c: Character) -> UInt8 {
    switch c {
    case "A": 0
    case "B": 1
    case "C": 2
    case "D": 3
    case "E": 4
    case "F": 5
    case "G": 6
    case "H": 7
    case "I": 8
    case "J": 9
    case "K": 10
    case "L": 11
    case "M": 12
    case "N": 13
    case "O": 14
    case "P": 15
    case "Q": 16
    case "R": 17
    case "S": 18
    case "T": 19
    case "U": 20
    case "V": 21
    case "W": 22
    case "X": 23
    case "Y": 24
    case "Z": 25
    case "a": 26
    case "b": 27
    case "c": 28
    case "d": 29
    case "e": 30
    case "f": 31
    case "g": 32
    case "h": 33
    case "i": 34
    case "j": 35
    case "k": 36
    case "l": 37
    case "m": 38
    case "n": 39
    case "o": 40
    case "p": 41
    case "q": 42
    case "r": 43
    case "s": 44
    case "t": 45
    case "u": 46
    case "v": 47
    case "w": 48
    case "x": 49
    case "y": 50
    case "z": 51
    case "0": 52
    case "1": 53
    case "2": 54
    case "3": 55
    case "4": 56
    case "5": 57
    case "6": 58
    case "7": 59
    case "8": 60
    case "9": 61
    case "+": 62
    case "/": 63
    default: 0xFF
    }
}

// Step 0's loop: Characters, `append`.
@inline(__always)
func decodeCharacters(_ string: String, _ value: (Character) -> UInt8) -> [UInt8]? {
    guard string.count % 4 == 0 else { return nil }
    var output: [UInt8] = []
    var bits: UInt32 = 0
    var bitCount = 0
    var padding = 0
    for character in string {
        if character == "=" {
            padding += 1
            continue
        }
        let value = value(character)
        guard padding == 0, value != 0xFF else { return nil }
        bits = bits << 6 | UInt32(value)
        bitCount += 6
        if bitCount >= 8 {
            bitCount -= 8
            output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
        }
    }
    return padding <= 2 && bits & ((1 << UInt32(bitCount)) - 1) == 0 ? output : nil
}

// Step 1's loop: `utf8` bytes, `append`.
@inline(__always)
func decodeUTF8(_ string: String, _ value: (UInt8) -> UInt8) -> [UInt8]? {
    guard string.utf8.count % 4 == 0 else { return nil }
    var output: [UInt8] = []
    var bits: UInt32 = 0
    var bitCount = 0
    var padding = 0
    for byte in string.utf8 {
        if byte == UInt8(ascii: "=") {
            padding += 1
            continue
        }
        let value = value(byte)
        guard padding == 0, value != 0xFF else { return nil }
        bits = bits << 6 | UInt32(value)
        bitCount += 6
        if bitCount >= 8 {
            bitCount -= 8
            output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
        }
    }
    return padding <= 2 && bits & ((1 << UInt32(bitCount)) - 1) == 0 ? output : nil
}

@inline(never)
public func decodeStep0Switch(_ string: String) -> [UInt8]? { decodeCharacters(string, characterSwitchValue) }

@inline(never)
public func decodeStep0If(_ string: String) -> [UInt8]? { decodeCharacters(string, characterIfValue) }

@inline(never)
public func decodeStep0BigSwitch(_ string: String) -> [UInt8]? { decodeCharacters(string, characterBigSwitchValue) }

@inline(never)
public func decodeStep1Switch(_ string: String) -> [UInt8]? { decodeUTF8(string, switchValue) }

@inline(never)
public func decodeStep1If(_ string: String) -> [UInt8]? { decodeUTF8(string, ifValue) }

@inline(never)
public func decodeStep1BigSwitch(_ string: String) -> [UInt8]? { decodeUTF8(string, bigSwitchValue) }
