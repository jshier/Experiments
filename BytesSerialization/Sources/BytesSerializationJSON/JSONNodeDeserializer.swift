internal import Bytes
public import BytesJSON
public import Serialization
public import SerializationJSON

public extension JSONReader {
    /// Reads a text as one of swift-serialization's types.
    ///
    /// ```swift
    /// @JSONDeserializable struct Post { let id: Int, title: String }
    ///
    /// var reader = JSONReader()
    /// let post = try reader.deserialize(Post.self, from: bytes.span.bytes)
    /// ```
    ///
    /// All of the text is checked before the type sees any of it, so its errors are only about what the text says.
    @inlinable
    mutating func deserialize<T: JSONDeserializable & ~Copyable>(_: T.Type, from text: RawSpan) throws(DeserializationError) -> T {
        let view: JSONView
        do throws(BytesError) {
            view = try read(text)
        } catch {
            throw .dataCorrupted(message: "The text isn't JSON: \(error)")
        }
        return try T.deserialize(from: JSONNodeDeserializer(view))
    }
}

/// swift-serialization's view of a ``BytesJSON/JSONView``: a value that a type is read from.
///
/// It is a place in the text's index and nothing else: a value that isn't read is passed over in one step, and an object's members can be read in any order. Paths are found when an
/// error needs one.
public struct JSONNodeDeserializer: JSONDeserializerProtocol, ~Copyable, ~Escapable {
    @usableFromInline var view: JSONView

    /// The members that are left, for a deserializer of the rest of an object.
    @usableFromInline var rest: JSONMembers?

    @inlinable @inline(__always) @_lifetime(copy view)
    public init(_ view: JSONView) {
        self.view = view
        rest = nil
    }

    @inlinable @inline(__always) @_lifetime(copy view, copy rest)
    init(_ view: JSONView, rest: JSONMembers) {
        self.view = view
        self.rest = rest
    }

    public var structurePath: StructurePath { view.structurePath }

    /// The value as the library's own kind: of an object, the members that are left.
    private var primitive: JSONPrimitive {
        guard let rest else { return view.primitive }
        return .dictionary(rest.primitives)
    }

    // MARK: Containers

    @inlinable @inline(__always) @_lifetime(copy self)
    public consuming func beginStruct() throws(DeserializationError) -> StructDeserializer {
        if let rest { return StructDeserializer(view, members: rest) }
        guard view.kind == .object else { throw view.mismatch("object") }
        return StructDeserializer(view, members: view.members)
    }

    @inlinable @inline(__always) @_lifetime(copy self)
    public consuming func beginDictionary() throws(DeserializationError) -> StructDeserializer { try beginStruct() }

    @inlinable @inline(__always) @_lifetime(copy self)
    public consuming func beginArray() throws(DeserializationError) -> ArrayDeserializer {
        guard view.kind == .array else { throw view.mismatch("array") }
        return ArrayDeserializer(view)
    }

    @inlinable
    public consuming func skip() throws(DeserializationError) {}

    // MARK: Scalars

    @inlinable @inline(__always) @_lifetime(self: copy self)
    public mutating func deserializeNil() throws(DeserializationError) -> Bool { view.isNull }

    @inlinable @inline(__always)
    public consuming func deserialize(_: Bool.Type) throws(DeserializationError) -> Bool {
        guard let value = view.bool else { throw view.mismatch("Bool") }
        return value
    }

    @inlinable @inline(__always)
    public consuming func deserialize(_: String.Type) throws(DeserializationError) -> String {
        guard let value = view.string else { throw view.mismatch("String") }
        return value
    }

    @inlinable @inline(__always)
    public consuming func deserialize(_: Double.Type) throws(DeserializationError) -> Double {
        guard let value = view.double, value.isFinite else { throw view.mismatch("Double") }
        return value
    }

    @inlinable
    public consuming func deserialize(_: Float.Type) throws(DeserializationError) -> Float {
        guard let value = view.float else { throw view.mismatch("Float") }
        return value
    }

    @inlinable @inline(__always)
    public consuming func deserialize(_ type: Int.Type) throws(DeserializationError) -> Int { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: Int8.Type) throws(DeserializationError) -> Int8 { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: Int16.Type) throws(DeserializationError) -> Int16 { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: Int32.Type) throws(DeserializationError) -> Int32 { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: Int64.Type) throws(DeserializationError) -> Int64 { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: Int128.Type) throws(DeserializationError) -> Int128 { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: UInt.Type) throws(DeserializationError) -> UInt { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: UInt8.Type) throws(DeserializationError) -> UInt8 { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: UInt16.Type) throws(DeserializationError) -> UInt16 { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: UInt32.Type) throws(DeserializationError) -> UInt32 { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: UInt64.Type) throws(DeserializationError) -> UInt64 { try view.exactly(type) }
    @inlinable @inline(__always)
    public consuming func deserialize(_ type: UInt128.Type) throws(DeserializationError) -> UInt128 { try view.exactly(type) }

    public consuming func deserializeNumber() throws(DeserializationError) -> JSONPrimitive.Number {
        guard view.kind == .number else { throw view.mismatch("number") }
        return JSONPrimitive.Number(extendedPrecisionRepresentation: String(decoding: view.literal, as: UTF8.self))
    }

    // MARK: Visitors

    @inlinable @_lifetime(copy self)
    public consuming func deserializeString<V: DeserializationStringVisitor & ~Copyable & ~Escapable>(_ visitor: borrowing V) throws(DeserializationError) -> V.DeserializedValue {
        if let characters = view.utf8Span { return try visitor.visitBorrowedUTF8Bytes(characters) }
        guard let string = view.string else { throw view.mismatch("String") }
        return try visitor.visitUTF8Bytes(string.utf8Span)
    }

    /// (By the library's own deserializer of a value in memory, like the next: what bytes are in JSON is its business.)
    @_lifetime(copy self)
    public consuming func deserializeBytes<V: DeserializationBytesVisitor & ~Copyable & ~Escapable>(_ visitor: borrowing V) throws(DeserializationError) -> V.DeserializedValue {
        try JSONPrimitiveDeserializer(value: primitive).deserializeBytes(visitor)
    }

    public var supportsDeserializeAny: Bool { true }

    @_lifetime(copy self)
    public consuming func deserializeAny<V: CommonDeserializationVisitor>(_ visitor: V) throws(DeserializationError) -> V.DeserializedValue {
        try JSONPrimitiveDeserializer(value: primitive).deserializeAny(visitor)
    }

    @_lifetime(copy self)
    public consuming func deserializeAny<V: JSONDeserializationVisitor & ~Copyable & ~Escapable>(_ visitor: borrowing V) throws(DeserializationError) -> V.DeserializedValue {
        try JSONPrimitiveDeserializer(value: primitive).deserializeAny(visitor)
    }

    public consuming func deserializeJSONPrimitive() throws(DeserializationError) -> JSONPrimitive { primitive }

    // MARK: Other types

    @inlinable @inline(__always)
    public consuming func deserialize<T: JSONDeserializable & ~Copyable>(_: T.Type) throws(DeserializationError) -> T { try T.deserialize(from: self) }

    /// A type that is both is read as JSON's.
    @inlinable @inline(__always)
    public consuming func deserialize<T: JSONDeserializable & CommonDeserializable & ~Copyable>(_ type: T.Type) throws(DeserializationError) -> T { try deserializeAsJSON(type) }

    @inlinable @inline(__always)
    consuming func deserializeAsJSON<T: JSONDeserializable & ~Copyable>(_: T.Type) throws(DeserializationError) -> T { try T.deserialize(from: self) }

    @inlinable @inline(__always)
    public consuming func deserialize<T: CommonDeserializable & ~Copyable>(_: T.Type) throws(DeserializationError) -> T { try T.deserialize(from: self) }

    @_disfavoredOverload
    public consuming func deserialize<T: Decodable>(_ type: T.Type) throws(DeserializationError) -> T {
        do {
            if let rest { return try JSONTextDecoder().decode(type, from: rest) }
            return try JSONTextDecoder().decode(type, from: view)
        } catch {
            throw .dataCorrupted(at: view.structurePath, message: "\(error)")
        }
    }
}

// MARK: - Containers

public extension JSONNodeDeserializer {
    typealias DictionaryDeserializer = StructDeserializer

    /// An object.
    struct StructDeserializer: JSONDictionaryDeserializer, ~Copyable, ~Escapable {
        public typealias ValueDeserializer = JSONNodeDeserializer
        public typealias KeyDeserializer = JSONNameDeserializer

        @usableFromInline let object: JSONView
        /// The members from the next on.
        @usableFromInline var members: JSONMembers
        /// The value of the one whose name has been read.
        @usableFromInline var value: JSONView?

        @inlinable @inline(__always) @_lifetime(copy object, copy members)
        init(_ object: JSONView, members: JSONMembers) {
            self.object = object
            self.members = members
            value = nil
        }

        public var structurePath: StructurePath { object.structurePath }

        @inlinable
        public var capacityHint: Int? { object.capacity }

        /// Goes to the next member; returns its name.
        @inlinable @inline(__always) @_lifetime(self: copy self) @_lifetime(copy self)
        mutating func nextName() -> JSONView? {
            guard let member = members.next() else { return nil }
            value = member.value
            return member.name
        }

        @inlinable @inline(__always) @_lifetime(self: copy self) @_lifetime(copy self)
        public mutating func nextField() throws(DeserializationError) -> FieldDeserializer? {
            guard let name = nextName() else { return nil }
            return FieldDeserializer(name)
        }

        @inlinable @inline(__always) @_lifetime(self: copy self)
        public mutating func nextKey() throws(DeserializationError) -> String? { nextName()?.string }

        @inlinable @inline(__always) @_lifetime(&self)
        public mutating func nextKeyDeserializer() throws(DeserializationError) -> JSONNameDeserializer? {
            guard let name = nextName() else { return nil }
            return JSONNameDeserializer(name)
        }

        @inlinable @inline(__always) @_lifetime(&self)
        public mutating func nextValue() throws(DeserializationError) -> JSONNodeDeserializer {
            guard let value else { preconditionFailure("nextValue() without a name read before it") }
            return JSONNodeDeserializer(value)
        }

        @inlinable @inline(__always) @_lifetime(&self)
        public mutating func expectField(required: Bool, matchingClosure: (UTF8Span) -> Bool, optimizedSafeStringKey: JSONSafeStringKey?) throws(DeserializationError) -> JSONNodeDeserializer? {
            var following = members
            guard let member = following.next() else { return nil }
            let isExpected: Bool = if let key = optimizedSafeStringKey?.string {
                // Unsafe: a span over a literal. Safe: literals stay, and the keys that the macros make have more than one character, so there's a pointer.
                unsafe key.hasPointerRepresentation && member.name.isString(RawSpan(_unsafeStart: key.utf8Start, byteCount: key.utf8CodeUnitCount))
            } else if let name = member.name.utf8Span {
                matchingClosure(name)
            } else {
                matchingClosure((member.name.string ?? "").utf8Span)
            }
            guard isExpected else { return nil }
            members = following
            value = member.value
            return JSONNodeDeserializer(member.value)
        }

        /// (They aren't this one's any more, as with the library's parser, which has read them then.)
        @inlinable @_lifetime(&self)
        public mutating func remainingFieldsDeserializer() throws(DeserializationError) -> JSONNodeDeserializer {
            let rest = members
            while members.next() != nil {}
            return JSONNodeDeserializer(object, rest: rest)
        }

        /// (The library makes this only for itself; an empty object of its own has one.)
        public func prepareIntermediateValueStorage() -> JSONIntermediateKeyValueStorage {
            do throws(DeserializationError) {
                return try JSONPrimitiveDeserializer(value: .dictionary([])).beginStruct().prepareIntermediateValueStorage()
            } catch {
                preconditionFailure("An empty object is an object: \(error)")
            }
        }

        /// (What wasn't read has been checked.)
        @inlinable @inline(__always)
        public consuming func finish() throws(DeserializationError) {}
    }

    /// A member's name, to be told from others.
    struct FieldDeserializer: JSONFieldDeserializer, ~Escapable {
        @usableFromInline let name: JSONView

        @inlinable @inline(__always) @_lifetime(copy name)
        init(_ name: JSONView) { self.name = name }

        @inlinable @inline(__always)
        public func deserialize<T: DeserializationField>(_: T.Type) throws(DeserializationError) -> T {
            if let characters = name.utf8Span { return try T.field(for: characters) }
            return try T.field(for: name.string ?? "")
        }

        @inlinable
        public func matches(_ field: some DeserializationField) -> Bool {
            if let characters = name.utf8Span { return field.matches(characters) }
            return field.matches(name.string ?? "")
        }
    }

    /// An array.
    struct ArrayDeserializer: JSONArrayDeserializer, ~Copyable, ~Escapable {
        public typealias ElementDeserializer = JSONNodeDeserializer

        @usableFromInline let array: JSONView
        @usableFromInline var elements: JSONElements

        @inlinable @inline(__always) @_lifetime(copy array)
        init(_ array: JSONView) {
            self.array = array
            elements = array.elements
        }

        public var structurePath: StructurePath { array.structurePath }

        @inlinable
        public var capacityHint: Int? { array.capacity }

        @inlinable @inline(__always) @_lifetime(&self)
        public mutating func nextElement() throws(DeserializationError) -> JSONNodeDeserializer? {
            guard let element = elements.next() else { return nil }
            return JSONNodeDeserializer(element)
        }

        @inlinable @inline(__always)
        public consuming func finish() throws(DeserializationError) {}
    }
}

/// A dictionary's key: a string, or an integer written in one, as the library's own reader has it.
public struct JSONNameDeserializer: CommonDeserializer, ~Copyable, ~Escapable {
    public typealias StructDeserializer = JSONNodeDeserializer.StructDeserializer
    public typealias DictionaryDeserializer = JSONNodeDeserializer.StructDeserializer
    public typealias ArrayDeserializer = JSONNodeDeserializer.ArrayDeserializer
    public typealias FieldDeserializer = JSONNodeDeserializer.FieldDeserializer

    @usableFromInline let name: JSONView

    @inlinable @inline(__always) @_lifetime(copy name)
    init(_ name: JSONView) { self.name = name }

    public var structurePath: StructurePath { name.structurePath }

    @inlinable
    func integer<T: FixedWidthInteger>(_: T.Type) throws(DeserializationError) -> T {
        guard let name = name.string, let value = T(name) else { throw .dataCorrupted(at: structurePath, message: "The key can't be converted to \(T.self)") }
        return value
    }

    public consuming func deserialize(_ type: Int.Type) throws(DeserializationError) -> Int { try integer(type) }
    public consuming func deserialize(_ type: Int8.Type) throws(DeserializationError) -> Int8 { try integer(type) }
    public consuming func deserialize(_ type: Int16.Type) throws(DeserializationError) -> Int16 { try integer(type) }
    public consuming func deserialize(_ type: Int32.Type) throws(DeserializationError) -> Int32 { try integer(type) }
    public consuming func deserialize(_ type: Int64.Type) throws(DeserializationError) -> Int64 { try integer(type) }
    public consuming func deserialize(_ type: Int128.Type) throws(DeserializationError) -> Int128 { try integer(type) }
    public consuming func deserialize(_ type: UInt.Type) throws(DeserializationError) -> UInt { try integer(type) }
    public consuming func deserialize(_ type: UInt8.Type) throws(DeserializationError) -> UInt8 { try integer(type) }
    public consuming func deserialize(_ type: UInt16.Type) throws(DeserializationError) -> UInt16 { try integer(type) }
    public consuming func deserialize(_ type: UInt32.Type) throws(DeserializationError) -> UInt32 { try integer(type) }
    public consuming func deserialize(_ type: UInt64.Type) throws(DeserializationError) -> UInt64 { try integer(type) }
    public consuming func deserialize(_ type: UInt128.Type) throws(DeserializationError) -> UInt128 { try integer(type) }

    public consuming func deserialize(_: Bool.Type) throws(DeserializationError) -> Bool { throw .unsupportedType("Bool key", at: structurePath) }
    public consuming func deserialize(_: Double.Type) throws(DeserializationError) -> Double { throw .unsupportedType("Double key", at: structurePath) }
    public consuming func deserialize(_: Float.Type) throws(DeserializationError) -> Float { throw .unsupportedType("Float key", at: structurePath) }

    @inlinable @inline(__always)
    public consuming func deserialize(_: String.Type) throws(DeserializationError) -> String { name.string ?? "" }

    @inlinable @inline(__always) @_lifetime(copy self)
    public consuming func deserializeString<V: DeserializationStringVisitor & ~Copyable>(_ visitor: borrowing V) throws(DeserializationError) -> V.DeserializedValue {
        try JSONNodeDeserializer(name).deserializeString(visitor)
    }

    @_lifetime(self: copy self)
    public mutating func deserializeNil() throws(DeserializationError) -> Bool { false }
    public consuming func skip() throws(DeserializationError) {}
    public var supportsDeserializeAny: Bool { false }

    @_lifetime(copy self)
    public consuming func deserializeAny<V: CommonDeserializationVisitor>(_: V) throws(DeserializationError) -> V.DeserializedValue {
        throw .unsupportedType("any key", at: structurePath)
    }

    @_lifetime(copy self)
    public consuming func deserializeBytes<V: DeserializationBytesVisitor & ~Copyable>(_: borrowing V) throws(DeserializationError) -> V.DeserializedValue {
        throw .unsupportedType("bytes key", at: structurePath)
    }

    @_disfavoredOverload
    public consuming func deserialize<T: Decodable>(_ type: T.Type) throws(DeserializationError) -> T { throw .unsupportedType("\(type) key", at: structurePath) }
}

// MARK: - Values

extension JSONView {
    var structurePath: StructurePath {
        StructurePath(path.map { step in
            switch step {
            case let .name(name): .stringKey(name)
            case let .index(index): .index(index)
            }
        })
    }

    @inlinable @inline(__always)
    func exactly<T: FixedWidthInteger>(_ type: T.Type) throws(DeserializationError) -> T {
        guard let value = integer(as: type) else { throw mismatch("\(type)") }
        return value
    }

    /// The error of a value that isn't what a type wants, or a number that it can't hold.
    @usableFromInline @inline(never)
    func mismatch(_ expected: String) -> DeserializationError {
        switch kind {
        case .number where expected != "String" && expected != "Bool" && expected != "object" && expected != "array":
            .dataCorrupted(at: structurePath, message: "The number \(String(decoding: literal, as: UTF8.self).prefix(100)) does not fit in \(expected)")
        case .null: .valueNotFound(expected: expected, at: structurePath)
        case let kind: .typeMismatch(expected: expected, found: "\(kind)", at: structurePath)
        }
    }

    /// The library's own kind of value.
    var primitive: JSONPrimitive {
        switch kind {
        case .null: return .null
        case .bool: return .bool(bool ?? false)
        case .string: return .string(string ?? "")
        case .number: return .number(JSONPrimitive.Number(extendedPrecisionRepresentation: String(decoding: literal, as: UTF8.self)))
        case .array:
            var elements = elements, values: [JSONPrimitive] = []
            values.reserveCapacity(count)
            while let element = elements.next() { values.append(element.primitive) }
            return .array(values)
        case .object: return .dictionary(members.primitives)
        }
    }
}

private extension JSONMembers {
    var primitives: [(key: String, value: JSONPrimitive)] {
        var members = self, values: [(key: String, value: JSONPrimitive)] = []
        while let member = members.next() { values.append((member.name.string ?? "", member.value.primitive)) }
        return values
    }
}
