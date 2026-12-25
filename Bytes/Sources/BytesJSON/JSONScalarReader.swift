internal import Bytes

/// Reads a value byte by byte, each rule of the grammar where it applies: what stands first in a text that is wrong decides the error. `JSONIndexReader`, which
/// reads whatever is right, leaves the rest to this one; the tests compare the two.
struct JSONScalarReader: ~Copyable, ~Escapable {
    let text: RawSpan
    let invalidText: JSONValue.InvalidText
    private var remainingValueCount: Int
    var offset = 0

    @_lifetime(copy text)
    init(text: RawSpan, maximumValueCount: Int, invalidText: JSONValue.InvalidText) {
        self.text = text
        remainingValueCount = maximumValueCount
        self.invalidText = invalidText
    }

    private func next() throws(BytesError) -> UInt8 {
        guard offset < text.byteCount else { throw .insufficientData }
        return text.byte(at: offset)
    }

    private mutating func take() throws(BytesError) -> UInt8 {
        let byte = try next()
        offset &+= 1
        return byte
    }

    mutating func skipBlanks() {
        while offset < text.byteCount {
            switch text.byte(at: offset) {
            case 0x20, 0x09, 0x0A, 0x0D: offset &+= 1
            default: return
            }
        }
    }

    mutating func value(depth: Int) throws(BytesError) -> JSONValue {
        skipBlanks()
        let byte = try next()
        guard remainingValueCount > 0 else { throw .limitExceeded }
        remainingValueCount &-= 1
        switch byte {
        case UInt8(ascii: "{"): return try .object(object(depth: depth))
        case UInt8(ascii: "["): return try .array(array(depth: depth))
        case UInt8(ascii: "\""): return try .string(string())
        case UInt8(ascii: "t"): return try word("true", .bool(true))
        case UInt8(ascii: "f"): return try word("false", .bool(false))
        case UInt8(ascii: "n"): return try word("null", .null)
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try number()
        default: throw .invalidValue
        }
    }

    private mutating func object(depth: Int) throws(BytesError) -> JSONObject {
        guard depth > 0 else { throw .limitExceeded }
        offset &+= 1
        var object = JSONObject()
        skipBlanks()
        if try next() == UInt8(ascii: "}") {
            offset &+= 1
            return object
        }
        while true {
            skipBlanks()
            let name = try string()
            skipBlanks()
            guard try take() == UInt8(ascii: ":") else { throw .invalidValue }
            try object.append(name, value(depth: depth &- 1))
            guard try hasMore(before: UInt8(ascii: "}")) else { return object }
        }
    }

    private mutating func array(depth: Int) throws(BytesError) -> [JSONValue] {
        guard depth > 0 else { throw .limitExceeded }
        offset &+= 1
        var array: [JSONValue] = []
        skipBlanks()
        if try next() == UInt8(ascii: "]") {
            offset &+= 1
            return array
        }
        while true {
            try array.append(value(depth: depth &- 1))
            guard try hasMore(before: UInt8(ascii: "]")) else { return array }
        }
    }

    /// Reads what's after a member or an element: a comma, or the end.
    private mutating func hasMore(before end: UInt8) throws(BytesError) -> Bool {
        skipBlanks()
        let byte = try take()
        guard byte != end else { return false }
        guard byte == UInt8(ascii: ",") else { throw .invalidValue }
        return true
    }

    private mutating func word(_ word: StaticString, _ value: JSONValue) throws(BytesError) -> JSONValue {
        let count = word.utf8CodeUnitCount
        for index in 0..<count {
            // (Cut short, it's cut short; anything else isn't a word.)
            guard try take() == word.bytes.byte(at: index) else { throw .invalidValue }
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
        var isInteger = true
        if has(UInt8(ascii: "."), UInt8(ascii: ".")) {
            offset &+= 1
            try digits()
            isInteger = false
        }
        if has(UInt8(ascii: "e"), UInt8(ascii: "E")) {
            offset &+= 1
            if has(UInt8(ascii: "+"), UInt8(ascii: "-")) { offset &+= 1 }
            try digits()
            isInteger = false
        }
        // (The grammar has been checked.)
        guard let value = JSONNumber.value(of: text.extracting(start..<offset), isInteger: isInteger) else { throw .invalidValue }
        return value
    }

    // MARK: Strings

    private mutating func string() throws(BytesError) -> String {
        guard try take() == UInt8(ascii: "\"") else { throw .invalidValue }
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
            switch try take() {
            case UInt8(ascii: "\""): bytes.append(UInt8(ascii: "\""))
            case UInt8(ascii: "\\"): bytes.append(UInt8(ascii: "\\"))
            case UInt8(ascii: "/"): bytes.append(UInt8(ascii: "/"))
            case UInt8(ascii: "b"): bytes.append(0x08)
            case UInt8(ascii: "f"): bytes.append(0x0C)
            case UInt8(ascii: "n"): bytes.append(0x0A)
            case UInt8(ascii: "r"): bytes.append(0x0D)
            case UInt8(ascii: "t"): bytes.append(0x09)
            case UInt8(ascii: "u"): try UTF8.encode(scalar()) { bytes.append($0) }
            default: throw .invalidValue
            }
            start = offset
        }
        if let string = String(validating: bytes, as: UTF8.self) { return string }
        guard case .repaired = invalidText else { throw .invalidValue }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The scalar a `\u` escape names, with a high surrogate's low half from the escape after it.
    private mutating func scalar() throws(BytesError) -> Unicode.Scalar {
        let unit = try codeUnit()
        if let scalar = Unicode.Scalar(unit) { return scalar }
        // A high surrogate, and a low one as its own escape.
        guard unit < 0xDC00, try take() == UInt8(ascii: "\\"), try take() == UInt8(ascii: "u") else { throw .invalidValue }
        let low = try codeUnit()
        guard (0xDC00..<0xE000).contains(low),
              let scalar = Unicode.Scalar(0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)) else { throw .invalidValue }
        return scalar
    }

    private mutating func codeUnit() throws(BytesError) -> UInt16 {
        var unit: UInt16 = 0
        for _ in 0..<4 {
            guard let digit = try take().asciiHexDigitValue else { throw .invalidValue }
            unit = unit << 4 | UInt16(digit)
        }
        return unit
    }
}
