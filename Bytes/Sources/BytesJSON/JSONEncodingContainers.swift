// The containers that `Encodable` types write into: a place in the text, small enough (two words) that an existential holds them without allocating.

/// A value, as the encoder of a type, and as the container of a single value.
struct JSONValueEncoder: Encoder, SingleValueEncodingContainer {
    let state: JSONEncodingState
    let handle: JSONEncodingState.Handle

    var codingPath: [any CodingKey] { state.codingPath(to: handle) }
    var userInfo: [CodingUserInfoKey: Any] { state.userInfo }

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedEncodingContainer<Key> {
        state.begin(.object, at: handle)
        return KeyedEncodingContainer(JSONMembersEncodingContainer<Key>(state: state, handle: handle))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        state.begin(.array, at: handle)
        return JSONElementsEncodingContainer(state: state, handle: handle)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer { self }

    func encodeNil() throws { try state.write(Bool?.none, at: handle) }

    func encode(_ value: Double) throws {
        try state.checkFinite(value, at: handle)
        try state.write(value, at: handle)
    }

    func encode(_ value: Float) throws {
        try state.checkFinite(value, at: handle)
        try state.write(value, at: handle)
    }

    func encode(_ value: Bool) throws { try state.write(value, at: handle) }
    func encode(_ value: String) throws { try state.write(value, at: handle) }
    func encode(_ value: Int) throws { try state.write(value, at: handle) }
    func encode(_ value: Int8) throws { try state.write(value, at: handle) }
    func encode(_ value: Int16) throws { try state.write(value, at: handle) }
    func encode(_ value: Int32) throws { try state.write(value, at: handle) }
    func encode(_ value: Int64) throws { try state.write(value, at: handle) }
    func encode(_ value: Int128) throws { try state.write(value, at: handle) }
    func encode(_ value: UInt) throws { try state.write(value, at: handle) }
    func encode(_ value: UInt8) throws { try state.write(value, at: handle) }
    func encode(_ value: UInt16) throws { try state.write(value, at: handle) }
    func encode(_ value: UInt32) throws { try state.write(value, at: handle) }
    func encode(_ value: UInt64) throws { try state.write(value, at: handle) }
    func encode(_ value: UInt128) throws { try state.write(value, at: handle) }
    func encode<T: Encodable>(_ value: T) throws { try state.encodeSingle(value, at: handle) }
}

/// An object.
private struct JSONMembersEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let state: JSONEncodingState
    let handle: JSONEncodingState.Handle

    var codingPath: [any CodingKey] { state.codingPath(to: handle) }

    func encodeNil(forKey key: Key) { state.write(Bool?.none, for: key.stringValue, in: handle) }

    func encode(_ value: Double, forKey key: Key) throws {
        try state.checkFinite(value, at: handle, .name(key.stringValue))
        state.write(value, for: key.stringValue, in: handle)
    }

    func encode(_ value: Float, forKey key: Key) throws {
        try state.checkFinite(value, at: handle, .name(key.stringValue))
        state.write(value, for: key.stringValue, in: handle)
    }

    func encode(_ value: Bool, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: String, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: Int, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: Int8, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: Int16, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: Int32, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: Int64, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: Int128, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: UInt, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: UInt8, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: UInt16, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: UInt32, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: UInt64, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode(_ value: UInt128, forKey key: Key) { state.write(value, for: key.stringValue, in: handle) }
    func encode<T: Encodable>(_ value: T, forKey key: Key) throws { try state.encode(value, for: key.stringValue, in: handle) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        encoder(.object, key.stringValue).container(keyedBy: NestedKey.self)
    }

    func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer { encoder(.array, key.stringValue).unkeyedContainer() }
    func superEncoder() -> any Encoder { encoder(nil, "super") }
    func superEncoder(forKey key: Key) -> any Encoder { encoder(nil, key.stringValue) }

    private func encoder(_ kind: JSONEncodingPlace.Kind?, _ key: String) -> JSONValueEncoder { JSONValueEncoder(state: state, handle: state.nested(kind, for: key, in: handle)) }
}

/// An array.
private struct JSONElementsEncodingContainer: UnkeyedEncodingContainer {
    let state: JSONEncodingState
    let handle: JSONEncodingState.Handle

    var codingPath: [any CodingKey] { state.codingPath(to: handle) }
    var count: Int { state.count(of: handle) }

    func encodeNil() { state.write(Bool?.none, in: handle) }

    func encode(_ value: Double) throws {
        try state.checkFinite(value, at: handle, .index(count))
        state.write(value, in: handle)
    }

    func encode(_ value: Float) throws {
        try state.checkFinite(value, at: handle, .index(count))
        state.write(value, in: handle)
    }

    func encode(_ value: Bool) { state.write(value, in: handle) }
    func encode(_ value: String) { state.write(value, in: handle) }
    func encode(_ value: Int) { state.write(value, in: handle) }
    func encode(_ value: Int8) { state.write(value, in: handle) }
    func encode(_ value: Int16) { state.write(value, in: handle) }
    func encode(_ value: Int32) { state.write(value, in: handle) }
    func encode(_ value: Int64) { state.write(value, in: handle) }
    func encode(_ value: Int128) { state.write(value, in: handle) }
    func encode(_ value: UInt) { state.write(value, in: handle) }
    func encode(_ value: UInt8) { state.write(value, in: handle) }
    func encode(_ value: UInt16) { state.write(value, in: handle) }
    func encode(_ value: UInt32) { state.write(value, in: handle) }
    func encode(_ value: UInt64) { state.write(value, in: handle) }
    func encode(_ value: UInt128) { state.write(value, in: handle) }
    func encode<T: Encodable>(_ value: T) throws { try state.encode(value, in: handle) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> { encoder().container(keyedBy: NestedKey.self) }
    func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { encoder().unkeyedContainer() }
    func superEncoder() -> any Encoder { encoder() }

    private func encoder() -> JSONValueEncoder { JSONValueEncoder(state: state, handle: state.nested(in: handle)) }
}
