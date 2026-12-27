internal import Bytes

/// Reads a value byte by byte, each rule of the grammar where it applies: what stands first in a text that is wrong decides the error, and ``offset`` is then
/// the first byte that can't be there, and ``path`` the way to the value it's in. `JSONScanner`, which reads whatever is right, leaves the rest to this one; the
/// tests compare the two.
struct JSONScalarReader: ~Copyable, ~Escapable {
    let text: RawSpan
    let invalidText: JSONValue.InvalidText
    /// Whether it makes what it reads, and not only checks it. (A value is freed by calls in each other: one that's deep enough can't be.)
    let keepsValues: Bool
    private var remainingValueCount: Int
    var offset = 0

    @_lifetime(copy text)
    init(text: RawSpan, maximumValueCount: Int, invalidText: JSONValue.InvalidText, keepsValues: Bool = true) {
        self.text = text
        self.keepsValues = keepsValues
        remainingValueCount = maximumValueCount
        self.invalidText = invalidText
    }

    private func next() throws(BytesError) -> UInt8 {
        guard offset < text.byteCount else { throw .insufficientData }
        return text.byte(at: offset)
    }

    /// Goes past `byte`, or throws in front of another.
    private mutating func take(_ byte: UInt8) throws(BytesError) {
        guard try next() == byte else { throw .invalidValue }
        offset &+= 1
    }

    mutating func skipBlanks() {
        while offset < text.byteCount {
            switch text.byte(at: offset) {
            case 0x20, 0x09, 0x0A, 0x0D: offset &+= 1
            default: return
            }
        }
    }

    /// An array or object that's being read.
    private struct Container {
        let isObject: Bool
        var elements: [JSONValue] = [], object = JSONObject()
        /// How many values of it have been read.
        var count = 0
        /// The name of the member that's being read.
        var name = ""
        /// Whether it's a value of it that's being read, and not what's around them.
        var isInValue = false
    }

    /// The ones around what's being read, the outermost first. (Not calls in each other: a text may be deeper than a thread's stack.)
    private var containers: [Container] = []

    /// The way to the value that's being read, and so to the one that's wrong.
    var path: [JSONPathComponent] {
        containers.lazy.filter(\.isInValue).map { $0.isObject ? .name($0.name) : .index($0.count) }
    }

    /// Reads a value with at most `depth` arrays and objects inside each other; any array or object is empty if values aren't kept.
    mutating func value(depth: Int) throws(BytesError) -> JSONValue {
        while true {
            guard var value = try scalarOrEmpty(depth: depth) else { continue }
            // What it's in may end with it, and so on outwards.
            while true {
                guard let last = containers.indices.last else { return value }
                let isObject = containers[last].isObject
                if keepsValues {
                    if isObject { containers[last].object.append(containers[last].name, value) } else { containers[last].elements.append(value) }
                }
                containers[last].count &+= 1
                containers[last].isInValue = false
                skipBlanks()
                if try next() != (isObject ? UInt8(ascii: "}") : UInt8(ascii: "]")) {
                    try take(UInt8(ascii: ","))
                    try beginValue()
                    break
                }
                offset &+= 1
                let container = containers.removeLast()
                value = isObject ? .object(container.object) : .array(container.elements)
            }
        }
    }

    /// Goes to the next value of the innermost container: past its name in an object.
    private mutating func beginValue() throws(BytesError) {
        let last = containers.count &- 1
        if containers[last].isObject {
            skipBlanks()
            containers[last].name = try string()
            skipBlanks()
            try take(UInt8(ascii: ":"))
        }
        containers[last].isInValue = true
    }

    /// Reads a value that has none in it; goes to the first one in any other, and returns `nil`.
    private mutating func scalarOrEmpty(depth: Int) throws(BytesError) -> JSONValue? {
        skipBlanks()
        let byte = try next()
        // (What can't begin one is wrong, and not one too many.)
        guard remainingValueCount > 0 || !Self.beginsValue(byte) else { throw .limitExceeded }
        remainingValueCount &-= 1
        switch byte {
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            guard containers.count < depth else { throw .limitExceeded }
            offset &+= 1
            skipBlanks()
            let isObject = byte == UInt8(ascii: "{")
            if try next() == (isObject ? UInt8(ascii: "}") : UInt8(ascii: "]")) {
                offset &+= 1
                return isObject ? .object(JSONObject()) : .array([])
            }
            containers.append(Container(isObject: isObject))
            try beginValue()
            return nil
        case UInt8(ascii: "\""): return try .string(string())
        case UInt8(ascii: "t"): return try word("true", .bool(true))
        case UInt8(ascii: "f"): return try word("false", .bool(false))
        case UInt8(ascii: "n"): return try word("null", .null)
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try number()
        default: throw .invalidValue
        }
    }

    private static func beginsValue(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "{"), UInt8(ascii: "["), UInt8(ascii: "\""), UInt8(ascii: "t"), UInt8(ascii: "f"), UInt8(ascii: "n"), UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): true
        default: false
        }
    }

    private mutating func word(_ word: StaticString, _ value: JSONValue) throws(BytesError) -> JSONValue {
        let count = word.utf8CodeUnitCount
        for index in 0..<count {
            // (Cut short, it's cut short; anything else isn't a word.)
            try take(word.bytes.byte(at: index))
        }
        return value
    }

    // MARK: Numbers

    private mutating func digits() throws(BytesError) {
        guard try next().isASCIIDigit else { throw .invalidValue }
        while offset < text.byteCount, text.byte(at: offset).isASCIIDigit { offset &+= 1 }
    }

    private func has(_ byte: UInt8, _ other: UInt8) -> Bool {
        offset < text.byteCount && (text.byte(at: offset) == byte || text.byte(at: offset) == other)
    }

    private mutating func number() throws(BytesError) -> JSONValue {
        let start = offset
        if has(UInt8(ascii: "-"), UInt8(ascii: "-")) { offset &+= 1 }
        if try next() == UInt8(ascii: "0") { offset &+= 1 } else { try digits() }
        guard offset == text.byteCount || !text.byte(at: offset).isASCIIDigit else { throw .invalidValue }
        if has(UInt8(ascii: "."), UInt8(ascii: ".")) {
            offset &+= 1
            try digits()
        }
        if has(UInt8(ascii: "e"), UInt8(ascii: "E")) {
            offset &+= 1
            if has(UInt8(ascii: "+"), UInt8(ascii: "-")) { offset &+= 1 }
            try digits()
        }
        // (The grammar has been checked.)
        return JSONNumber.value(of: text.extracting(start..<offset))
    }

    // MARK: Strings

    private mutating func string() throws(BytesError) -> String {
        try take(UInt8(ascii: "\""))
        var bytes: [UInt8] = [], start = offset
        while true {
            let byte = try next()
            guard byte >= 0x20 else { throw .invalidValue }
            guard byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") else {
                offset &+= 1
                continue
            }
            bytes.append(copying: text.extracting(start..<offset))
            offset &+= 1
            guard byte == UInt8(ascii: "\\") else { break }
            let escape = try next()
            if escape == UInt8(ascii: "u") {
                try UTF8.encode(scalar()) { bytes.append($0) }
            } else {
                switch escape {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): bytes.append(escape)
                case UInt8(ascii: "b"): bytes.append(0x08)
                case UInt8(ascii: "f"): bytes.append(0x0C)
                case UInt8(ascii: "n"): bytes.append(0x0A)
                case UInt8(ascii: "r"): bytes.append(0x0D)
                case UInt8(ascii: "t"): bytes.append(0x09)
                default: throw .invalidValue
                }
                offset &+= 1
            }
            start = offset
        }
        if let string = String(validating: bytes, as: UTF8.self) { return string }
        guard case .repaired = invalidText else { throw .invalidValue }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The scalar a `\u` escape names, with a high surrogate's low half from the escape after it.
    private mutating func scalar() throws(BytesError) -> Unicode.Scalar {
        let unit = try codeUnit(isLow: false)
        if let scalar = Unicode.Scalar(unit) { return scalar }
        // A high surrogate, and a low one as its own escape.
        try take(UInt8(ascii: "\\"))
        let low = try codeUnit(isLow: true)
        guard let scalar = Unicode.Scalar(0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)) else { throw .invalidValue }
        return scalar
    }

    /// Reads a `u` and its four digits: a low surrogate's, or any but one. The first two tell which it is.
    private mutating func codeUnit(isLow: Bool) throws(BytesError) -> UInt16 {
        try take(UInt8(ascii: "u"))
        var unit: UInt16 = 0
        for index in 0..<4 {
            guard let digit = try next().asciiHexDigitValue else { throw .invalidValue }
            unit = unit << 4 | UInt16(digit)
            let canBeLow = index == 0 ? unit == 0xD : unit >> (4 * (index - 1)) >= 0xDC && unit >> (4 * (index - 1)) <= 0xDF
            // (`D` begins others too.)
            guard isLow ? canBeLow : index == 0 || !canBeLow else { throw .invalidValue }
            offset &+= 1
        }
        return unit
    }
}
