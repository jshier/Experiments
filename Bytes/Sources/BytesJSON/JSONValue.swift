internal import Bytes

/// A JSON value (RFC 8259): read whole from bytes, or built in memory and written.
///
/// ```swift
/// let message = try JSONValue(json: body)
/// let streams = message["parallel"]?.integer(as: Int.self) ?? 1
///
/// var reply: JSONObject = ["id": 1, "bytes": JSONValue(count)]
/// reply["retransmits"] = 0
/// output.append(JSONValue.object(reply), style: .compact)
/// ```
///
/// For messages and reports, which are small: every value is a value of its own, so a large document takes many times its size.
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    /// A number written without a fraction or an exponent that `Int64` holds.
    case integer(Int64)
    /// Any other number. One that isn't finite is written as `null`.
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object(JSONObject)
}

/// An object's members, in the order they were read or added.
///
/// Lookups go through them one after the other: objects have few members.
public struct JSONObject: Sendable, Hashable {
    public struct Member: Sendable, Hashable {
        public var name: String
        public var value: JSONValue

        public init(name: String, value: JSONValue) {
            self.name = name
            self.value = value
        }
    }

    public var members: [Member] = []

    public init() {}

    /// The first member of that name, compared as it's written: `é` as one character isn't `é` as two. Setting it replaces that member's value, or adds one at the
    /// end; `nil` removes it.
    public subscript(name: String) -> JSONValue? {
        get { index(of: name).map { members[$0].value } }
        set {
            switch (index(of: name), newValue) {
            case let (index?, value?): members[index].value = value
            case let (index?, nil): members.remove(at: index)
            case let (nil, value?): members.append(Member(name: name, value: value))
            case (nil, nil): break
            }
        }
    }

    private func index(of name: String) -> Int? {
        let bytes = name.utf8.span.bytes
        for index in members.indices where members[index].name.utf8.span.bytes.bytesEqual(bytes) {
            return index
        }
        return nil
    }

    /// Adds a member at the end, without looking for another of that name.
    public mutating func append(_ name: String, _ value: JSONValue) { members.append(Member(name: name, value: value)) }

    /// Adds a number at the end, as ``JSONValue/init(_:)`` makes it.
    public mutating func append(_ name: String, _ value: some BinaryInteger) { append(name, JSONValue(value)) }
}

// MARK: - What a value is

public extension JSONValue {
    /// An integer: a ``double(_:)``, the nearest there is, if `Int64` doesn't hold it, as when it's read.
    init(_ value: some BinaryInteger) { self = Int64(exactly: value).map { .integer($0) } ?? .double(Double(value)) }

    /// An object's first member of that name; `nil` for any other value.
    subscript(name: String) -> JSONValue? { object?[name] }

    var object: JSONObject? {
        guard case let .object(value) = self else { return nil }
        return value
    }

    var array: [JSONValue]? {
        guard case let .array(value) = self else { return nil }
        return value
    }

    var string: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    var bool: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    /// A number that `type` holds exactly; `nil` for any other, and for what is no number.
    ///
    /// One written with a fraction or an exponent counts too if it's whole and below 2^53: from there on it may have been another before it became a `Double`, as may one whose fraction was too small for it. (``JSONView`` still has all of the digits.)
    func integer<T: FixedWidthInteger>(as type: T.Type) -> T? {
        switch self {
        case let .integer(value): T(exactly: value)
        case let .double(value): value.magnitude < 0x1p53 ? T(exactly: value) : nil
        default: nil
        }
    }

    /// A number as an integer: one with a fraction loses it, and one out of range is the nearest there is. (``integer(as:)`` loses nothing.)
    var integer: Int64? {
        switch self {
        case let .integer(value): value
        case let .double(value): value.isNaN ? nil : Int64(exactly: value.rounded(.towardZero)) ?? (value < 0 ? .min : .max)
        default: nil
        }
    }

    var double: Double? {
        switch self {
        case let .integer(value): Double(value)
        case let .double(value): value
        default: nil
        }
    }
}

// MARK: - Literals

extension JSONValue: ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .integer(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(JSONObject(elements)) }
}

extension JSONObject: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self.init(elements) }

    init(_ elements: [(String, JSONValue)]) { members = elements.map { Member(name: $0.0, value: $0.1) } }
}
