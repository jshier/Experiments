// The containers that `Decodable` types read from: places in a text's index, small enough (two and three words) that an existential holds them without allocating.

/// A value, as the decoder of a type, and as the container of a single value.
struct JSONViewDecoder: Decoder, SingleValueDecodingContainer {
    let state: JSONDecodingState
    private let place: UInt32, level: UInt32

    @inline(__always)
    init(state: JSONDecodingState, index: Int, depth: Int) {
        self.state = state
        (place, level) = (UInt32(truncatingIfNeeded: index), UInt32(truncatingIfNeeded: depth))
    }

    private var index: Int { Int(place) }

    var codingPath: [any CodingKey] { state.codingPath(to: index) }
    var userInfo: [CodingUserInfoKey: Any] { state.userInfo }

    func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> {
        try KeyedDecodingContainer(JSONMembersContainer<Key>(state: state, index: index, depth: Int(level)))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer { try JSONElementsContainer(state: state, index: index, depth: Int(level)) }

    func singleValueContainer() -> any SingleValueDecodingContainer { self }

    func decodeNil() -> Bool { state.view(index).isNull }
    func decode(_: Bool.Type) throws -> Bool { try state.bool(index) }
    func decode(_: String.Type) throws -> String { try state.string(index) }
    func decode(_: Double.Type) throws -> Double { try state.double(index) }
    func decode(_: Float.Type) throws -> Float { try state.float(index) }
    func decode(_ type: Int.Type) throws -> Int { try state.integer(type, index) }
    func decode(_ type: Int8.Type) throws -> Int8 { try state.integer(type, index) }
    func decode(_ type: Int16.Type) throws -> Int16 { try state.integer(type, index) }
    func decode(_ type: Int32.Type) throws -> Int32 { try state.integer(type, index) }
    func decode(_ type: Int64.Type) throws -> Int64 { try state.integer(type, index) }
    func decode(_ type: Int128.Type) throws -> Int128 { try state.integer(type, index) }
    func decode(_ type: UInt.Type) throws -> UInt { try state.integer(type, index) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try state.integer(type, index) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try state.integer(type, index) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try state.integer(type, index) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try state.integer(type, index) }
    func decode(_ type: UInt128.Type) throws -> UInt128 { try state.integer(type, index) }
    func decode<T: Decodable>(_ type: T.Type) throws -> T { try state.decode(type, at: index, depth: Int(level)) }
}

/// An object.
private struct JSONMembersContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    private let state: JSONDecodingState
    private let place: UInt32, level: UInt32

    init(state: JSONDecodingState, index: Int, depth: Int) throws {
        guard state.view(index).kind == .object else { throw state.mismatch([String: Any].self, at: index) }
        self.state = state
        (place, level) = (UInt32(truncatingIfNeeded: index), UInt32(truncatingIfNeeded: depth))
    }

    var codingPath: [any CodingKey] { state.codingPath(to: Int(place)) }
    var allKeys: [Key] { state.names(of: Int(place), depth: Int(level)).compactMap { Key(stringValue: $0) } }

    private func found(_ key: Key) -> Int? { state.member(key.stringValue, of: Int(place), depth: Int(level)) }

    @inline(__always)
    private func index(_ key: Key) throws -> Int {
        guard let index = found(key) else { throw state.missing(key, in: Int(place)) }
        return index
    }

    func contains(_ key: Key) -> Bool { found(key) != nil }
    func decodeNil(forKey key: Key) throws -> Bool { try state.view(index(key)).isNull }
    func decode(_: Bool.Type, forKey key: Key) throws -> Bool { try state.bool(index(key)) }
    func decode(_: String.Type, forKey key: Key) throws -> String { try state.string(index(key)) }
    func decode(_: Double.Type, forKey key: Key) throws -> Double { try state.double(index(key)) }
    func decode(_: Float.Type, forKey key: Key) throws -> Float { try state.float(index(key)) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try state.integer(type, index(key)) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try state.integer(type, index(key)) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try state.integer(type, index(key)) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try state.integer(type, index(key)) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try state.integer(type, index(key)) }
    func decode(_ type: Int128.Type, forKey key: Key) throws -> Int128 { try state.integer(type, index(key)) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try state.integer(type, index(key)) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try state.integer(type, index(key)) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try state.integer(type, index(key)) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try state.integer(type, index(key)) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try state.integer(type, index(key)) }
    func decode(_ type: UInt128.Type, forKey key: Key) throws -> UInt128 { try state.integer(type, index(key)) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try state.decode(type, at: index(key), depth: Int(level) + 1) }

    // What synthesized code calls for optional members: one lookup, not three.
    @inline(__always)
    private func present<T>(_ key: Key, _ value: (Int) throws -> T) throws -> T? {
        guard let index = found(key), !state.view(index).isNull else { return nil }
        return try value(index)
    }

    func decodeIfPresent(_: Bool.Type, forKey key: Key) throws -> Bool? { try present(key) { try state.bool($0) } }
    func decodeIfPresent(_: String.Type, forKey key: Key) throws -> String? { try present(key) { try state.string($0) } }
    func decodeIfPresent(_: Double.Type, forKey key: Key) throws -> Double? { try present(key) { try state.double($0) } }
    func decodeIfPresent(_: Float.Type, forKey key: Key) throws -> Float? { try present(key) { try state.float($0) } }
    func decodeIfPresent(_ type: Int.Type, forKey key: Key) throws -> Int? { try present(key) { try state.integer(type, $0) } }
    func decodeIfPresent(_ type: Int64.Type, forKey key: Key) throws -> Int64? { try present(key) { try state.integer(type, $0) } }
    func decodeIfPresent(_ type: UInt64.Type, forKey key: Key) throws -> UInt64? { try present(key) { try state.integer(type, $0) } }
    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? { try present(key) { try state.decode(type, at: $0, depth: Int(level) + 1) } }

    func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        try decoder(key).container(keyedBy: NestedKey.self)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer { try decoder(key).unkeyedContainer() }
    func superDecoder(forKey key: Key) throws -> any Decoder { superDecoder(key) }
    func superDecoder() throws -> any Decoder { superDecoder(JSONCodingKey(stringValue: "super")) }

    /// (A superclass may need nothing: if there's no such member, it's for that to say so.)
    private func superDecoder(_ key: any CodingKey) -> any Decoder {
        guard let index = state.member(key.stringValue, of: Int(place), depth: Int(level)) else { return JSONMissingValueDecoder(codingPath: codingPath + [key], userInfo: state.userInfo) }
        return JSONViewDecoder(state: state, index: index, depth: Int(level) + 1)
    }

    private func decoder(_ key: Key) throws -> JSONViewDecoder { try JSONViewDecoder(state: state, index: index(key), depth: Int(level) + 1) }
}

/// An array.
private struct JSONElementsContainer: UnkeyedDecodingContainer {
    private let state: JSONDecodingState
    private let place: UInt32
    private var next: UInt32, position: UInt32 = 0
    private let level: UInt32

    init(state: JSONDecodingState, index: Int, depth: Int) throws {
        guard state.view(index).kind == .array else { throw state.mismatch([Any].self, at: index) }
        self.state = state
        (place, next, level) = (UInt32(truncatingIfNeeded: index), UInt32(truncatingIfNeeded: index &+ 1), UInt32(truncatingIfNeeded: depth))
    }

    var codingPath: [any CodingKey] { state.codingPath(to: Int(place)) }
    var count: Int? { state.count(of: Int(place)) }
    var currentIndex: Int { Int(position) }
    var isAtEnd: Bool { Int(next) >= state.nextIndex(after: Int(place)) }

    /// Reads the next element, and goes past it if that works.
    @inline(__always)
    private mutating func element<T>(_ value: (JSONDecodingState, Int) throws -> T) throws -> T {
        guard !isAtEnd else {
            let path = codingPath + [JSONCodingKey(intValue: currentIndex)]
            throw DecodingError.valueNotFound(T.self, DecodingError.Context(codingPath: path, debugDescription: "Unkeyed container is at end."))
        }
        let value = try value(state, Int(next))
        next = UInt32(truncatingIfNeeded: state.nextIndex(after: Int(next)))
        position &+= 1
        return value
    }

    mutating func decodeNil() throws -> Bool {
        // (Only a null is gone past.)
        guard !isAtEnd else { return try element { _, _ in true } }
        guard state.view(Int(next)).isNull else { return false }
        return try element { _, _ in true }
    }

    mutating func decode(_: Bool.Type) throws -> Bool { try element { try $0.bool($1) } }
    mutating func decode(_: String.Type) throws -> String { try element { try $0.string($1) } }
    mutating func decode(_: Double.Type) throws -> Double { try element { try $0.double($1) } }
    mutating func decode(_: Float.Type) throws -> Float { try element { try $0.float($1) } }
    mutating func decode(_ type: Int.Type) throws -> Int { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: Int8.Type) throws -> Int8 { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: Int16.Type) throws -> Int16 { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: Int32.Type) throws -> Int32 { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: Int64.Type) throws -> Int64 { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: Int128.Type) throws -> Int128 { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: UInt.Type) throws -> UInt { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try element { try $0.integer(type, $1) } }
    mutating func decode(_ type: UInt128.Type) throws -> UInt128 { try element { try $0.integer(type, $1) } }

    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let depth = Int(level) + 1
        return try element { try $0.decode(type, at: $1, depth: depth) }
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
        let depth = Int(level) + 1
        return try element { try JSONViewDecoder(state: $0, index: $1, depth: depth).container(keyedBy: NestedKey.self) }
    }

    mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
        let depth = Int(level) + 1
        return try element { try JSONViewDecoder(state: $0, index: $1, depth: depth).unkeyedContainer() }
    }

    mutating func superDecoder() throws -> any Decoder {
        let depth = Int(level) + 1
        return try element { JSONViewDecoder(state: $0, index: $1, depth: depth) }
    }
}

/// The decoder of a value that isn't in the text: a null.
private struct JSONMissingValueDecoder: Decoder, SingleValueDecodingContainer {
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    private func missing(_ type: any Any.Type) -> DecodingError {
        .valueNotFound(type, DecodingError.Context(codingPath: codingPath, debugDescription: "Expected to decode \(type) but found no value."))
    }

    func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> { throw missing([String: Any].self) }
    func unkeyedContainer() throws -> any UnkeyedDecodingContainer { throw missing([Any].self) }
    func singleValueContainer() -> any SingleValueDecodingContainer { self }

    func decodeNil() -> Bool { true }
    func decode(_ type: Bool.Type) throws -> Bool { throw missing(type) }
    func decode(_ type: String.Type) throws -> String { throw missing(type) }
    func decode(_ type: Double.Type) throws -> Double { throw missing(type) }
    func decode(_ type: Float.Type) throws -> Float { throw missing(type) }
    func decode(_ type: Int.Type) throws -> Int { throw missing(type) }
    func decode(_ type: Int8.Type) throws -> Int8 { throw missing(type) }
    func decode(_ type: Int16.Type) throws -> Int16 { throw missing(type) }
    func decode(_ type: Int32.Type) throws -> Int32 { throw missing(type) }
    func decode(_ type: Int64.Type) throws -> Int64 { throw missing(type) }
    func decode(_ type: Int128.Type) throws -> Int128 { throw missing(type) }
    func decode(_ type: UInt.Type) throws -> UInt { throw missing(type) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { throw missing(type) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { throw missing(type) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { throw missing(type) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { throw missing(type) }
    func decode(_ type: UInt128.Type) throws -> UInt128 { throw missing(type) }
    func decode<T: Decodable>(_: T.Type) throws -> T { try T(from: self) }
}
