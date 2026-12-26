public import Bytes

/// A value in a JSON text: where it is, and what it says when it's asked (``JSONReader``).
///
/// Its accessors are ``JSONValue``'s. Each looks at the text again: a number that's needed twice is better kept.
///
/// It's no more than a place, so all that finds the way through a text is part of its caller's code.
@safe @frozen public struct JSONView: ~Escapable {
    /// What a value can be.
    @frozen public enum Kind: Sendable {
        case null, bool, number, string, array, object
    }

    @export(implementation) let text: RawSpan
    @export(implementation) let isASCII: Bool
    @export(implementation) let nodes: UnsafePointer<JSONNode>
    @export(implementation) let index: Int

    /// - Precondition: Unsafe: `nodes` are the ones `JSONIndexer` found in this text, in memory from `JSONNodeNotes`, `index` is one of them, and they stay as long as the view.
    @unsafe @export(implementation) @inline(__always) @_lifetime(copy text)
    init(text: RawSpan, isASCII: Bool, nodes: UnsafePointer<JSONNode>, index: Int) {
        self.text = text
        self.isASCII = isASCII
        unsafe self.nodes = nodes
        self.index = index
    }

    @export(implementation) @inline(__always)
    var node: JSONNode {
        // Unsafe: a load through the pointer. Safe: the index is a node's (`init`).
        unsafe nodes[index]
    }

    @export(implementation) @inline(__always)
    var firstByte: UInt8 {
        // Unsafe: an unchecked load. Safe: a node's offset, below the text's count.
        unsafe text.unsafeLoad(fromUncheckedByteOffset: node.offset, as: UInt8.self)
    }

    @export(implementation) @inline(__always) @_lifetime(copy self)
    func view(at index: Int) -> JSONView {
        // Unsafe: another of the same nodes. Safe: the callers' indices come from the nodes.
        unsafe JSONView(text: text, isASCII: isASCII, nodes: nodes, index: index)
    }

    /// The node after this one's, and after all that's in it.
    @export(implementation) @inline(__always)
    var nextIndex: Int { node.isContainer ? Int(node.end) : index &+ 1 }

    private var reader: JSONNodeReader {
        @_lifetime(copy self) @inline(__always) get {
            // Unsafe: a reader over the same nodes. Safe: it is gone before they are.
            unsafe JSONNodeReader(text: text, isASCII: isASCII, nodes: nodes)
        }
    }

    // MARK: What it is

    @export(implementation) @inline(__always)
    public var kind: Kind {
        switch firstByte {
        case UInt8(ascii: "\""): .string
        case UInt8(ascii: "["): .array
        case UInt8(ascii: "{"): .object
        case UInt8(ascii: "n"): .null
        case UInt8(ascii: "t"), UInt8(ascii: "f"): .bool
        default: .number
        }
    }

    @export(implementation) @inline(__always)
    public var isNull: Bool { firstByte == UInt8(ascii: "n") }

    @export(implementation) @inline(__always)
    public var bool: Bool? {
        switch firstByte {
        case UInt8(ascii: "t"): true
        case UInt8(ascii: "f"): false
        default: nil
        }
    }

    /// A number as an integer: one with a fraction loses it, and one out of range is the nearest there is.
    public var integer: Int64? { number?.integer }

    /// A number that `type` holds exactly: written as an integer, or with a fraction or an exponent that leave it whole. `nil` for any other, and for what isn't a number.
    ///
    /// Unlike ``integer``, nothing is lost: `UInt64` and `Int128` get all of their digits.
    @export(implementation) @inline(__always)
    public func integer<T: FixedWidthInteger>(as type: T.Type) -> T? {
        guard isNumber else { return nil }
        if let value = JSONNumber.shortInteger(in: text, from: node.offset, to: Int(node.end)) { return T(exactly: value) }
        return otherInteger(type)
    }

    /// Any number, by all of its digits: by way of a `Double`, those past 2^53 would change.
    @export(implementation) @inline(never)
    func otherInteger<T: FixedWidthInteger>(_: T.Type) -> T? {
        let number = text.extracting(node.offset..<Int(node.end)), isNegative = number.byte(at: 0) == UInt8(ascii: "-")
        // Zeros count once a digit follows them, or an exponent says that they do.
        var value: T = 0, zeroCount = 0, fractionCount = 0, exponent = 0, isFraction = false, index = isNegative ? 1 : 0

        func multiply(_ power: Int) -> Bool {
            for _ in 0..<power {
                let (product, isOver) = value.multipliedReportingOverflow(by: 10)
                guard !isOver else { return false }
                value = product
            }
            return true
        }

        while index < number.byteCount {
            let byte = number.byte(at: index)
            index &+= 1
            if byte == UInt8(ascii: ".") {
                isFraction = true
                continue
            }
            guard byte.isASCIIDigit else { break }
            fractionCount &+= isFraction ? 1 : 0
            guard byte != UInt8(ascii: "0") else {
                zeroCount &+= 1
                continue
            }
            if value != 0 {
                guard multiply(zeroCount &+ 1) else { return nil }
            }
            zeroCount = 0
            let digit = T(truncatingIfNeeded: byte &- 0x30), (sum, isOver) = isNegative ? value.subtractingReportingOverflow(digit) : value.addingReportingOverflow(digit)
            guard !isOver else { return nil }
            value = sum
        }
        guard value != 0 else { return 0 }
        if index < number.byteCount {
            let sign = number.byte(at: index), isBelow = sign == UInt8(ascii: "-")
            if isBelow || sign == UInt8(ascii: "+") { index &+= 1 }
            while index < number.byteCount {
                // (Cut where no text is long enough to take it back.)
                if exponent < 1 << 56 { exponent = exponent &* 10 &+ Int(number.byte(at: index) &- 0x30) }
                index &+= 1
            }
            if isBelow { exponent = 0 &- exponent }
        }
        let power = exponent &- fractionCount &+ zeroCount
        return power >= 0 && multiply(power) ? value : nil
    }

    /// What the text says, as a string.
    var literalText: String { literal.string(isASCII: isASCII) }

    /// A number, as the nearest `Double`.
    @export(implementation) @inline(__always)
    public var double: Double? {
        isNumber ? JSONNumber.double(in: text, from: node.offset, to: Int(node.end)) : nil
    }

    /// A number, as the nearest `Float`; `nil` for one that's out of range, and for what isn't a number.
    public var float: Float? {
        guard isNumber else { return nil }
        let float = JSONNumber.float(in: text, from: node.offset, to: Int(node.end))
        return float.isFinite ? float : nil
    }

    @export(implementation) @inline(__always)
    var isNumber: Bool {
        // (Quotes are below digits.)
        let first = firstByte
        return first <= UInt8(ascii: "9") && first != UInt8(ascii: "\"")
    }

    /// A number as a ``JSONValue``, which tells whether it's written as an integer; `nil` for anything else.
    public var number: JSONValue? { isNumber ? JSONNumber.value(in: text, from: node.offset, to: Int(node.end)) : nil }

    /// A string, its escapes replaced.
    public var string: String? { firstByte == UInt8(ascii: "\"") ? reader.string(node) : nil }

    /// A string where it is in the text; `nil` if it has escapes, and for anything else.
    @export(implementation)
    public var utf8Span: UTF8Span? {
        @_lifetime(copy self) @inline(__always) get {
            let node = node
            guard firstByte == UInt8(ascii: "\""), !node.hasEscapes else { return nil }
            // Unsafe: skips validation. Safe: the text has been validated (`JSONReader`), and there are quotes, which are characters of their own, on both sides.
            return unsafe UTF8Span(unchecked: Span<UInt8>(viewing: text.extracting(node.offset &+ 1..<node.stringEnd)), isKnownASCII: isASCII)
        }
    }

    /// Calls `body` with a string's bytes, its escapes replaced: the text's own if there are none. `nil` for anything else.
    @export(implementation) @inline(__always)
    public func withUTF8<Result>(_ body: (RawSpan) -> Result) -> Result? {
        guard firstByte == UInt8(ascii: "\"") else { return nil }
        let node = node, start = node.offset &+ 1, end = node.stringEnd
        return node.hasEscapes ? JSONEscapes.withUnescaped(text, from: start, to: end, body) : body(text.extracting(start..<end))
    }

    /// How many bytes a string has as UTF-8, its escapes replaced.
    @export(implementation) @inline(__always)
    public var utf8Count: Int? { withUTF8 { $0.byteCount } }

    /// The value as a ``JSONValue``, with all that's in it.
    public var value: JSONValue {
        var reader = reader
        return reader.value(at: index)
    }

    /// What the text says, quotes, brackets, and all.
    public var literal: RawSpan {
        @_lifetime(copy self) get {
            let node = node
            guard node.isContainer else { return text.extracting(node.offset..<(firstByte == UInt8(ascii: "\"") ? node.stringEnd &+ 1 : Int(node.end))) }
            // Its closing bracket comes after the last value in it, with blanks before it at the most.
            var offset = node.offset &+ 1
            if nextIndex > index &+ 1 {
                var last = view(at: index &+ 1)
                while last.nextIndex < nextIndex { last = view(at: last.nextIndex) }
                offset = last.node.offset &+ last.literal.byteCount
            }
            while text.byte(at: offset).isJSONBlank { offset &+= 1 }
            return text.extracting(node.offset..<offset &+ 1)
        }
    }

    /// Whether it's the string that these bytes are, its escapes replaced.
    @export(implementation) @inline(__always)
    public func isString(_ bytes: RawSpan) -> Bool {
        let node = node, start = node.offset &+ 1
        guard firstByte == UInt8(ascii: "\"") else { return false }
        if node.hasEscapes { return isEscapedString(bytes) }
        return node.stringEnd &- start == bytes.byteCount && text.extracting(start..<node.stringEnd).bytesEqual(bytes)
    }

    @usableFromInline func isEscapedString(_ bytes: RawSpan) -> Bool {
        // (An escape is longer than what it stands for.)
        guard node.stringEnd &- node.offset &- 1 > bytes.byteCount else { return false }
        return reader.string(node).utf8.span.bytes.bytesEqual(bytes)
    }

    // MARK: What's in it

    /// An array's elements, or none.
    public var elements: JSONElements {
        @_lifetime(copy self) @export(implementation) @inline(__always) get { JSONElements(self) }
    }

    /// An object's members, or none.
    public var members: JSONMembers {
        @_lifetime(copy self) @export(implementation) @inline(__always) get { JSONMembers(self) }
    }

    /// How many elements or members there are, found by going past them; 0 for what has none.
    @export(implementation)
    public var count: Int {
        guard node.isContainer else { return 0 }
        let isObject = kind == .object, end = nextIndex
        var count = 0, child = index &+ 1
        while child < end {
            child = view(at: isObject ? child &+ 1 : child).nextIndex
            count &+= 1
        }
        return count
    }

    /// Room for all of the elements or members, found without going past them where they are scalars: ``count``, or more than that where only some of them are.
    @export(implementation) @inline(__always)
    public var capacity: Int {
        guard node.isContainer else { return 0 }
        let nodeCount = nextIndex &- index &- 1, isObject = kind == .object
        guard nodeCount > (isObject ? 1 : 0) else { return 0 }
        // (By the first of them: what an array has first, it mostly has throughout.)
        return view(at: index &+ (isObject ? 2 : 1)).node.isContainer ? count : isObject ? nodeCount &>> 1 : nodeCount
    }

    /// A step on the way to a value.
    public enum PathStep: Sendable, Hashable {
        case name(String)
        case index(Int)
    }

    /// The way here from the text's root: for messages, since it's looked for each time.
    public var path: [PathStep] { path(from: 0) }

    /// The same from the node `root`, which this one is in.
    func path(from root: Int) -> [PathStep] {
        // Unsafe: the notes of nodes. Safe: they are a reader's, or a copy's (`init`).
        unsafe JSONNodeNotes.of(nodes).path(to: self, from: root)
    }

    /// An object's first member of that name; `nil` for any other value. It's found by going through them: to read many, go through ``members`` once.
    public subscript(name: String) -> JSONView? {
        @_lifetime(copy self) get {
            let bytes = name.utf8.span.bytes
            var members = members
            while let member = members.next() {
                if member.name.isString(bytes) { return member.value }
            }
            return nil
        }
    }
}

/// An array's elements, one after the other.
///
/// ```swift
/// var elements = view.elements
/// while let element = elements.next() { … }
/// ```
@frozen public struct JSONElements: ~Escapable {
    @export(implementation) let array: JSONView
    @export(implementation) var index: Int
    @export(implementation) let end: Int

    @export(implementation) @inline(__always) @_lifetime(copy array)
    init(_ array: JSONView) {
        self.array = array
        index = array.index &+ 1
        end = array.kind == .array ? array.nextIndex : 0
    }

    @export(implementation) @inline(__always) @_lifetime(copy self)
    public mutating func next() -> JSONView? {
        guard index < end else { return nil }
        let element = array.view(at: index)
        index = element.nextIndex
        return element
    }
}

/// An object's members, in the text's order, one after the other.
@frozen public struct JSONMembers: ~Escapable {
    @frozen public struct Member: ~Escapable {
        /// The name: a string.
        public let name: JSONView
        public let value: JSONView

        @export(implementation) @inline(__always) @_lifetime(copy name)
        init(name: JSONView) {
            self.name = name
            value = name.view(at: name.index &+ 1)
        }
    }

    @export(implementation) let object: JSONView
    @export(implementation) var index: Int
    @export(implementation) let end: Int

    @export(implementation) @inline(__always) @_lifetime(copy object)
    init(_ object: JSONView) {
        self.object = object
        index = object.index &+ 1
        end = object.kind == .object ? object.nextIndex : 0
    }

    @export(implementation) @inline(__always) @_lifetime(copy self)
    public mutating func next() -> Member? {
        guard index < end else { return nil }
        let member = Member(name: object.view(at: index))
        index = member.value.nextIndex
        return member
    }
}
