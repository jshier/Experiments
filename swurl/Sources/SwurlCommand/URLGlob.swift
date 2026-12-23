internal import Darwin
public import SwurlCore

/// A globbing error, in curl's words.
public struct URLGlobError: Error, Sendable, Equatable {
    public var code: TransferErrorCode
    public var reason: StaticString
    /// The column the reason points at, 1 for the first; 0 for none.
    public var position: Int
    public var url: [UInt8]

    /// The sentence with the URL and its column marker.
    public var message: String {
        var text: [UInt8] = []
        text.append(reason)
        if position != 0 {
            text.append(" in position ")
            text.appendDecimal(position)
            text.append(":\n")
            text += url
            text.append("\n")
            for _ in 0..<max(position - 1, 1) { text.append(0x20) }
            text.append("^")
        }
        return String(decoding: text, as: UTF8.self)
    }

    public static func ==(a: Self, b: Self) -> Bool { a.code == b.code && a.message == b.message }
}

/// curl's URL globbing: `{a,b}` sets and `[1-10:2]`, `[001-100]`, `[a-z]` ranges, one URL at a time.
public struct URLGlob: Sendable {
    private enum Kind: Sendable {
        case literal([UInt8])
        case set([[UInt8]])
        case letters(first: Int, last: Int, step: Int)
        case numbers(first: Int, last: Int, step: Int, width: Int)
    }

    private struct Part: Sendable {
        var kind: Kind
        /// Which glob it is (literals aren't counted), or -1: what `#1` names.
        var number = -1
        var name: [UInt8] = []
        /// The set's index, or the range's current value.
        var current = 0

        func append(to out: inout [UInt8]) {
            switch kind {
            case let .literal(text): out += text
            case let .set(elements): out += elements[current]
            case .letters: out.append(UInt8(truncatingIfNeeded: current))
            case let .numbers(_, _, _, width): out.appendDecimal(current, width: width)
            }
        }

        /// Steps once; `true` when it wrapped around.
        mutating func advance() -> Bool {
            switch kind {
            case .literal: return true
            case let .set(elements):
                current += 1
                if current < elements.count { return false }
                current = 0
            case let .letters(first, last, step), let .numbers(first, last, step, _):
                // Parsing refused ranges whose end plus step overflows.
                current += step
                if current <= last { return false }
                current = first
            }
            return true
        }
    }

    private var parts: [Part] = []
    private var started = false
    private var finished = false
    /// How many URLs it gives.
    public private(set) var count = 1

    /// - Throws: ``URLGlobError`` with curl's sentence.
    public init(_ url: [UInt8]) throws(URLGlobError) {
        guard url.contains(where: { $0 == 0x7B || $0 == 0x7D || $0 == 0x5B || $0 == 0x5D }) else {
            parts = [Part(kind: .literal(url))]
            return
        }
        var parser = Parser(url: url)
        try parser.parse()
        parts = parser.parts
        count = parser.amount
    }

    /// The next URL, or `nil` after the last.
    public mutating func next() -> [UInt8]? {
        if finished { return nil }
        if started {
            var index = parts.count - 1
            while index >= 0, parts[index].advance() { index -= 1 }
            if index < 0 {
                finished = true
                return nil
            }
        }
        started = true
        var url: [UInt8] = []
        for part in parts { part.append(to: &url) }
        return url
    }

    /// `-o`'s name with `#1` and `#<name>` replaced by what the last URL took there.
    ///
    /// - Parameter other: a second glob (`-T`'s) whose names are also looked up.
    /// - Throws: ``URLGlobError`` for a `#<name>` no glob has.
    public func substituting(into fileName: [UInt8], other: URLGlob? = nil) throws(URLGlobError) -> [UInt8] {
        var out: [UInt8] = []
        var i = 0
        let end = fileName.count
        while i < end {
            if fileName[i] == 0x23, i + 1 < end {
                if fileName[i + 1] &- 0x30 < 10 {
                    var j = i + 1
                    var number = 0
                    while j < end, fileName[j] &- 0x30 < 10, number <= parts.count {
                        number = number * 10 + Int(fileName[j] - 0x30)
                        j += 1
                    }
                    if number > 0, number <= parts.count, let part = parts.first(where: { $0.number == number - 1 }) {
                        part.append(to: &out)
                        i = j
                        continue
                    }
                } else if fileName[i + 1] == 0x3C, let close = fileName[(i + 2)...].firstIndex(of: 0x3E),
                          close > i + 2, close - (i + 2) <= 64 {
                    let name = fileName[(i + 2)..<close]
                    let found = parts.first { $0.name.elementsEqual(name) } ?? other?.parts.first { $0.name.elementsEqual(name) }
                    guard let found else {
                        throw URLGlobError(code: .badArgument, reason: "no glob exists with this name", position: close + 1, url: fileName)
                    }
                    found.append(to: &out)
                    i = close + 1
                    continue
                }
            }
            out.append(fileName[i])
            i += 1
        }
        return out
    }

    private struct Parser {
        let url: [UInt8]
        var index = 0
        /// curl's column, which doesn't count a set's closing brace.
        var position = 1
        var parts: [Part] = []
        var amount = 1
        var globCount = 0

        func failure(_ reason: StaticString, at position: Int? = nil) -> URLGlobError {
            URLGlobError(code: .malformedURL, reason: reason, position: position ?? self.position, url: url)
        }

        func byte(_ offset: Int = 0) -> UInt8 { index + offset < url.count ? url[index + offset] : 0 }

        mutating func multiply(_ factor: Int, at position: Int) throws(URLGlobError) {
            let (product, overflow) = amount.multipliedReportingOverflow(by: factor)
            if overflow { throw failure("range overflow", at: position) }
            amount = product
        }

        mutating func add(_ part: Part) throws(URLGlobError) {
            parts.append(part)
            if parts.count >= 256 { throw failure("too many {} sets") }
        }

        mutating func parse() throws(URLGlobError) {
            var literal: [UInt8] = []
            while index < url.count {
                while index < url.count, url[index] != 0x7B {
                    let c = url[index]
                    if c == 0x5B {
                        var skip = ipv6LiteralLength()
                        if skip == 0, byte(1) == 0x5D { skip = 2 }
                        if skip == 0 { break }
                        literal += url[index..<(index + skip)]
                        index += skip
                        continue
                    }
                    if c == 0x7D || c == 0x5D { throw failure("unmatched close brace/bracket") }
                    if c == 0x5C, byte(1) == 0x7B || byte(1) == 0x5B || byte(1) == 0x7D || byte(1) == 0x5D {
                        index += 1
                        position += 1
                    }
                    literal.append(url[index])
                    index += 1
                    position += 1
                }
                if !literal.isEmpty {
                    try add(Part(kind: .literal(literal)))
                    literal = []
                    continue
                }
                if index >= url.count { break }
                let isSet = url[index] == 0x7B
                index += 1
                position += 1
                let name = try readName()
                var part = isSet ? try readSet() : try readRange()
                part.number = globCount
                part.name = name
                globCount += 1
                try add(part)
            }
        }

        /// `<name>` right after the opening bracket; anything else is the glob's own text.
        mutating func readName() throws(URLGlobError) -> [UInt8] {
            guard byte() == 0x3C, let close = url[(index + 1)...].firstIndex(of: 0x3E), close > index + 1,
                  close - index - 1 <= 64
            else { return [] }
            let name = Array(url[(index + 1)..<close])
            if parts.contains(where: { $0.name == name }) { throw failure("Duplicate glob name", at: close + 1) }
            position += close + 1 - index
            index = close + 1
            return name
        }

        /// The length of the IPv6 literal at `index`, or 0.
        func ipv6LiteralLength() -> Int {
            guard let close = url[index...].firstIndex(of: 0x5D), close - index + 1 < 128 else { return 0 }
            let inside = url[(index + 1)..<close]
            var address = Array(inside.prefix { $0 != 0x25 })
            address.append(0)
            var parsed = in6_addr()
            // `address` ends in NUL; `parsed` has the 16 bytes AF_INET6 writes.
            let result = address.withUnsafeBytes { unsafe inet_pton(AF_INET6, $0.baseAddress!.assumingMemoryBound(to: CChar.self), &parsed) }
            return result == 1 ? close - index + 1 : 0
        }

        mutating func readSet() throws(URLGlobError) -> Part {
            var elements: [[UInt8]] = []
            var element: [UInt8] = []
            let start = index
            while true {
                if index >= url.count { throw failure("unmatched brace") }
                switch url[index] {
                case 0x7B, 0x5B: throw failure("nested brace")
                case 0x5D: throw failure("unexpected close bracket")
                case 0x2C, 0x7D:
                    let done = url[index] == 0x7D
                    if done {
                        if index == start { throw failure("empty string within braces") }
                        try multiply(elements.count + 1, at: 0)
                    }
                    if elements.count >= 100_000 { throw failure("range overflow", at: 0) }
                    elements.append(element)
                    element.removeAll(keepingCapacity: true)
                    index += 1
                    if done { return Part(kind: .set(elements)) }
                    position += 1
                case let c:
                    if c == 0x5C, index + 1 < url.count {
                        index += 1
                        position += 1
                    }
                    element.append(url[index])
                    index += 1
                    position += 1
                }
            }
        }

        /// Digits at `index`, consumed; `nil` without one or past `maximum`.
        mutating func number(maximum: Int = .max) -> Int? {
            var i = index
            var value = 0
            while i < url.count, url[i] &- 0x30 < 10 {
                let digit = Int(url[i] - 0x30)
                if value > (maximum - digit) / 10 { return nil }
                value = value * 10 + digit
                i += 1
            }
            if i == index { return nil }
            index = i
            return value
        }

        mutating func expect(_ wanted: UInt8) -> Bool {
            if byte() != wanted { return false }
            index += 1
            return true
        }

        mutating func readRange() throws(URLGlobError) -> Part {
            let start = index
            if (byte() | 0x20) &- 0x61 < 26 {
                var first = 0
                var last = 0
                var step = 1
                var matched = false
                if byte(1) == 0x2D, index + 3 < url.count {
                    first = Int(url[index])
                    last = Int(url[index + 2])
                    let terminator = url[index + 3]
                    if terminator == 0x3A {
                        matched = true
                        index += 4
                        if let value = number(maximum: 256), expect(0x5D) { step = value & 0xFF } else { step = 0 }
                    } else if terminator == 0x5D {
                        matched = true
                        index += 4
                    }
                }
                position += index - start
                if !matched || step == 0 || (first == last && step != 1)
                    || (first != last && (first > last || step > last - first || last - first > 25)) {
                    throw failure("bad range")
                }
                try multiply((last - first) / step + 1, at: position)
                return Part(kind: .letters(first: first, last: last, step: step), current: first)
            }
            guard byte() &- 0x30 < 10 else { throw failure("bad range specification") }
            var width = 0
            if byte() == 0x30 {
                while byte(width) &- 0x30 < 10 { width += 1 }
            }
            var first = 0
            var last = 0
            var step = 0
            if let low = number() {
                first = low
                if expect(0x2D) {
                    while byte() == 0x20 || byte() == 0x09 { index += 1 }
                    if let high = number() {
                        last = high
                        if expect(0x5D) {
                            step = 1
                        } else if expect(0x3A), let value = number(), expect(0x5D) {
                            step = value
                        }
                    }
                }
            }
            position += index - start
            if step == 0 || (first == last && step != 1) || (first != last && (first > last || step > last - first)) {
                throw failure("bad range")
            }
            if Int.max - step < last { throw failure("range end/step overflow") }
            let (steps, overflow) = ((last - first) / step).addingReportingOverflow(1)
            if overflow { throw failure("range overflow") }
            try multiply(steps, at: position)
            return Part(kind: .numbers(first: first, last: last, step: step, width: width), current: first)
        }
    }
}
