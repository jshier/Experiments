internal import Bytes

/// Decodes `Decodable` types from JSON text, as Foundation's `JSONDecoder` does, without Foundation and several times as fast.
///
/// ```swift
/// let posts = try JSONTextDecoder().decode([Post].self, from: bytes.span.bytes)
/// ```
///
/// The text is checked and indexed first (``JSONReader``), and the containers that types read from are places in that index: nothing is made of what isn't asked for, and a member
/// that's asked for in the text's order is found at once. Coding paths are put together when they're asked for, or for an error.
///
/// Where a name comes twice in an object, its first value counts.
///
/// Types that decode themselves inside each other take the thread's stack, as they do with any decoder: ``maximumDepth`` limits how much.
///
/// Foundation's own types decode as their `Decodable` says, which isn't what `JSONDecoder` does with `URL`, `Data`, and `Decimal`: BytesJSONFoundation has a decoder for those,
/// and for dates.
public struct JSONTextDecoder {
    /// How an object's names become coding keys.
    public enum NameStyle: Sendable {
        /// As they're written.
        case asWritten
        /// `one_two_three` and `oneTwoThree` are the key `oneTwoThree`, as `JSONDecoder`'s `convertFromSnakeCase` has it, which also makes `one_2nd` the key `one2Nd`.
        case fromSnakeCase
    }

    /// Makes a type's value in another way than its `init(from:)`; `nil` leaves the type to itself. It isn't asked for numbers, strings, and Booleans, except for numbers other than
    /// `Int` and `Double` that a collection or another generic type decodes.
    public typealias Conversion = (_ type: any Decodable.Type, _ value: borrowing JSONView, _ decoder: any Decoder) throws -> Any?

    /// How many arrays and objects may be inside each other: 0 through ``JSONReader/greatestDepth``.
    public var maximumDepth = 128

    public var nameStyle = NameStyle.asWritten
    public var conversion: Conversion?

    /// What types find in their decoder's `userInfo`.
    public var userInfo: [CodingUserInfoKey: Any] = [:]

    public init() {}

    /// Decodes a text.
    ///
    /// - Throws: `DecodingError.dataCorrupted` with a ``Bytes/BytesError`` under it for what isn't JSON, and what the type throws.
    public func decode<T: Decodable>(_ type: T.Type, from text: RawSpan) throws -> T {
        var reader = JSONReader(maximumDepth: maximumDepth)
        let view: JSONView
        // (Only the reader's errors: a type may throw the same.)
        do throws(BytesError) {
            view = try reader.read(text)
        } catch {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "The text isn't JSON.", underlyingError: error))
        }
        return try decode(type, from: view)
    }

    /// Decodes a part of a text that has been read.
    ///
    /// ```swift
    /// let answer = try reader.read(text)
    /// if let posts = answer["posts"] { return try decoder.decode([Post].self, from: posts) }
    /// ```
    public func decode<T: Decodable>(_ type: T.Type, from view: borrowing JSONView) throws -> T {
        try decode(type, JSONDecodingState(view, first: view.index &+ 1, options: self))
    }

    /// Decodes an object of which some members have been read: the type sees the ones that `rest` hasn't returned yet.
    public func decode<T: Decodable>(_ type: T.Type, from rest: borrowing JSONMembers) throws -> T {
        try decode(type, JSONDecodingState(rest.object, first: rest.index, options: self))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ state: consuming JSONDecodingState) throws -> T {
        var state = state
        // Whoever kept a container has the state too, and may go on reading.
        defer { if !isKnownUniquelyReferenced(&state) { state.keepText() } }
        return try state.decode(type, at: state.root, depth: 0)
    }
}

/// The text and nodes that all containers of one decoding read from.
///
/// Used by one thread at a time, and by none while `decode` returns: containers aren't `Sendable`, and nor are `JSONDecoder`'s.
@safe final class JSONDecodingState {
    private var bytes: UnsafeRawBufferPointer
    private let isASCII: Bool
    private var nodes: UnsafePointer<JSONNode>
    /// What `bytes` and `nodes` are in, once they're not borrowed any more.
    private var copy: JSONTextCopy?
    private let conversion: JSONTextDecoder.Conversion?
    private let convertsNames: Bool
    let userInfo: [CodingUserInfoKey: Any]

    /// The node of the value that's decoded.
    let root: Int

    /// The first node in it: a later one if some of an object's members have been read.
    private let rootFirst: Int

    /// How many members have been passed in search of others, and how many may be before objects get tables: as many as there are nodes. So a type that asks for an object's members in
    /// their order, which is nearly every one, never needs a table, and one that asks in the worst order takes no longer than a table for everything would.
    private var passedCount = 0
    private let passableCount: Int

    /// The members of large objects by name, and of the small one last looked at in each level of nesting.
    private var tables: [Int: [String: UInt32]] = [:]
    private var smallTables: [(object: Int, members: [String: UInt32])] = []

    /// How many elements there are in the large arrays that were asked.
    private var counts: [Int: Int] = [:]

    /// Names as coding keys have them, for some of those that were converted.
    private var keys: [String: String] = [:]

    /// Where the last member was found, for each level of nesting.
    private var cursors: [Cursor] = []

    private struct Cursor {
        var object: UInt32 = .max

        /// The last member's name; 0 before the first is read (which is the root's node, and not a name).
        var last: UInt32 = 0

        /// A bit for each name up to that one, by its length and ends: a name without its bit here isn't among them.
        var passed: UInt64 = 0

        /// Whether no name comes twice, so that it doesn't matter which were passed: what a dictionary finds out first.
        var isUnique = false
    }

    init(_ view: borrowing JSONView, first: Int, options: JSONTextDecoder) {
        // Unsafe: pointers to what the view borrows. Safe: `decode` ends before the view does, and then calls `keepText()` if there are containers left.
        unsafe bytes = view.text.withUnsafeBytes { unsafe $0 }
        isASCII = view.isASCII
        unsafe nodes = view.nodes
        (root, rootFirst) = (view.index, first)
        passableCount = view.nextIndex &- view.index
        conversion = options.conversion
        convertsNames = options.nameStyle == .fromSnakeCase
        userInfo = options.userInfo
    }

    /// Goes on with a copy of the text and its nodes: what they were borrowed from is about to end. All that are kept from one reading of a text share it.
    func keepText() {
        guard copy == nil else { return }
        // Unsafe: pointers into the copy. Safe: this object has a reference to it, and nodes and the bytes they're at keep their places.
        let copy = unsafe JSONNodeNotes.of(nodes).copy(of: text, nodes, count: nextIndex(after: 0))
        unsafe bytes = copy.bytes
        unsafe nodes = copy.nodes
        self.copy = copy
    }

    // MARK: The text

    @inline(__always)
    private var text: RawSpan {
        // Unsafe: a span over the pointer. Safe: the memory is there as long as this object's containers are read (above), and spans stay within a call.
        @_lifetime(borrow self) get { unsafe _overrideLifetime(RawSpan(_unsafeBytes: bytes), borrowing: self) }
    }

    @inline(__always) @_lifetime(borrow self)
    func view(_ index: Int) -> JSONView {
        // Unsafe: a view of a node. Safe: as above, and the containers' indices come from the nodes.
        unsafe _overrideLifetime(JSONView(text: RawSpan(_unsafeBytes: bytes), isASCII: isASCII, nodes: nodes, index: index), borrowing: self)
    }

    @inline(__always)
    private func node(_ index: Int) -> JSONNode {
        // Unsafe: a load through the pointer. Safe: as above.
        unsafe nodes[index]
    }

    /// The node after a value and all that's in it.
    @inline(__always)
    func nextIndex(after index: Int) -> Int {
        let node = node(index)
        return node.isContainer ? Int(node.end) : index &+ 1
    }

    /// The first node in an array or object.
    @inline(__always)
    func firstIndex(in index: Int) -> Int { index == root ? rootFirst : index &+ 1 }

    /// How many elements an array has.
    func count(of array: Int) -> Int {
        guard nextIndex(after: array) &- array > 32 else { return view(array).count }
        if let count = counts[array] { return count }
        let count = view(array).count
        counts[array] = count
        return count
    }

    // MARK: Members

    /// A member's name, as a coding key has it.
    func name(_ index: Int) -> String {
        let name = view(index).string ?? ""
        guard convertsNames else { return name }
        if let key = keys[name] { return key }
        let key = Self.fromSnakeCase(name)
        if keys.count < 1024 { keys[name] = key }
        return key
    }

    /// An object's members by their names, each one's first value.
    private func table(of object: Int, depth: Int) -> [String: UInt32] {
        if depth < smallTables.count, smallTables[depth].object == object { return smallTables[depth].members }
        if let table = tables[object] { return table }
        let end = nextIndex(after: object)
        var table: [String: UInt32] = [:], index = firstIndex(in: object)
        while index < end {
            let name = name(index), value = UInt32(truncatingIfNeeded: index &+ 1)
            if table[name] == nil { table[name] = value }
            index = nextIndex(after: index &+ 1)
        }
        // (Small ones are made again when they're needed again: there can be as many as there are values.)
        if end &- object > 1024 {
            tables[object] = table
        } else {
            while smallTables.count <= depth { smallTables.append((-1, [:])) }
            smallTables[depth] = (object, table)
        }
        return table
    }

    /// The node of an object's first member of that name, its value's.
    func member(_ name: String, of object: Int, depth: Int) -> Int? {
        // (Converting each name once is cheaper than comparing them in order.)
        if convertsNames { return table(of: object, depth: depth)[name].map(Int.init) }
        if !tables.isEmpty, let table = tables[object] { return table[name].map(Int.init) }
        let key = JSONMemberName(name), end = nextIndex(after: object), first = firstIndex(in: object)
        while cursors.count <= depth { cursors.append(Cursor()) }
        var cursor = cursors[depth]
        if cursor.object != UInt32(truncatingIfNeeded: object) { cursor = Cursor(object: UInt32(truncatingIfNeeded: object)) }
        let isUnique = cursor.isUnique
        var index = first, stepCount = 0
        if cursor.last != 0 {
            index = Int(cursor.last)
            // (The same again: `contains`, `decodeNil`, and then `decode`.)
            if isName(index, key) { return index &+ 1 }
            index = nextIndex(after: index &+ 1)
        }
        // From there on, unless one that was passed may have the name.
        var passed = cursor.passed
        if isUnique || passed & bit(key) == 0 {
            while index < end {
                if !isUnique { passed |= bit(index) }
                if isName(index, key) {
                    (cursor.last, cursor.passed) = (UInt32(truncatingIfNeeded: index), passed)
                    cursors[depth] = cursor
                    passedCount &+= stepCount
                    return index &+ 1
                }
                index = nextIndex(after: index &+ 1)
                stepCount &+= 1
                if isTooFar(stepCount) { return table(of: object, depth: depth)[name].map(Int.init) }
            }
            guard cursor.last != 0 else {
                passedCount &+= stepCount
                return nil
            }
        }
        index = first
        var found: Int?
        while index < end {
            if isName(index, key) {
                found = index &+ 1
                break
            }
            index = nextIndex(after: index &+ 1)
            stepCount &+= 1
            if isTooFar(stepCount) { return table(of: object, depth: depth)[name].map(Int.init) }
        }
        passedCount &+= stepCount
        return found
    }

    /// Whether one search has passed so many members, after all those before it, that a table is due.
    @inline(__always)
    private func isTooFar(_ stepCount: Int) -> Bool { stepCount & 31 == 0 && passedCount &+ stepCount > passableCount }

    /// The names of an object, each once.
    func names(of object: Int, depth: Int) -> [String] {
        let end = nextIndex(after: object)
        var names: [String] = [], seen = Set<String>(), index = firstIndex(in: object), count = 0
        while index < end {
            let name = name(index)
            if seen.insert(name).inserted { names.append(name) }
            index = nextIndex(after: index &+ 1)
            count &+= 1
        }
        if names.count == count {
            while cursors.count <= depth { cursors.append(Cursor()) }
            cursors[depth] = Cursor(object: UInt32(truncatingIfNeeded: object), isUnique: true)
        }
        return names
    }

    @inline(__always)
    private func bit(_ key: JSONMemberName) -> UInt64 {
        // (One beyond ASCII can be written with other bytes, and a name with escapes may be any.)
        key.isASCII ? Self.bit(count: key.count, first: key.first, last: key.last) : ~0
    }

    @inline(__always)
    private func bit(_ name: Int) -> UInt64 {
        let node = node(name), start = node.offset &+ 1, count = node.stringEnd &- start
        guard !node.hasEscapes, count > 0 else { return ~0 }
        let first = text.byte(at: start), last = text.byte(at: start &+ count &- 1)
        return Self.bit(count: count, first: first, last: last)
    }

    @inline(__always)
    private static func bit(count: Int, first: UInt8, last: UInt8) -> UInt64 { 1 &<< UInt64(truncatingIfNeeded: count &* 17 &+ Int(first) &+ Int(last) &* 5) }

    @inline(__always)
    private func isName(_ index: Int, _ key: JSONMemberName) -> Bool {
        let node = node(index), start = node.offset &+ 1, count = node.stringEnd &- start, text = text
        if !node.hasEscapes, key.isASCII {
            guard count == key.count else { return false }
            // (An object goes on after its names, so it's a small string unless the text ends in 16 bytes.)
            if let bits = key.bits, let name = text.smallString(at: start, count: count) {
                // Unsafe: a string's two words. Safe: any bits are integers.
                let words = unsafe unsafeBitCast(name, to: (UInt64, UInt64).self)
                return (words.0 ^ bits.0) | (words.1 ^ bits.1) == 0
            }
            return text.extracting(start..<start &+ count).bytesEqual(key.string.utf8.span.bytes)
        }
        return isNameSlowly(index, key)
    }

    @inline(never)
    private func isNameSlowly(_ index: Int, _ key: JSONMemberName) -> Bool {
        // (An ASCII key is its bytes, however they're written. The three characters that Unicode has equal to one of ASCII's, such as the Kelvin sign, aren't it.)
        key.isASCII ? view(index).isString(key.string.utf8.span.bytes) : name(index) == key.string
    }

    /// `one_two` to `oneTwo`, underscores at both ends kept: `JSONDecoder.KeyDecodingStrategy.convertFromSnakeCase`'s rule.
    static func fromSnakeCase(_ name: String) -> String {
        guard let first = name.firstIndex(where: { $0 != "_" }), let last = name.lastIndex(where: { $0 != "_" }) else { return name }
        let words = name[first...last].split(separator: "_")
        guard words.count > 1 else { return name }
        var key = name[..<first] + words[0].lowercased()
        for word in words.dropFirst() {
            // Foundation's `capitalized`: a letter is large after all but letters, so not only the first one. (An apostrophe is part of a word, like marks and what isn't seen.)
            var isStart = true
            for character in word.unicodeScalars {
                switch character.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter:
                    key += isStart ? character.properties.titlecaseMapping : character.properties.lowercaseMapping
                    isStart = false
                case .nonspacingMark, .format, .modifierLetter:
                    key.unicodeScalars.append(character)
                case .otherPunctuation where character == "'", .finalPunctuation where character == "’":
                    key.unicodeScalars.append(character)
                default:
                    key.unicodeScalars.append(character)
                    isStart = true
                }
            }
        }
        return String(key + name[name.index(after: last)...])
    }

    // MARK: Values

    func bool(_ index: Int) throws -> Bool {
        if let value = view(index).bool { return value }
        throw mismatch(Bool.self, at: index)
    }

    @inline(__always)
    func string(_ index: Int) throws -> String {
        if let value = view(index).string { return value }
        throw mismatch(String.self, at: index)
    }

    @inline(__always)
    func double(_ index: Int) throws -> Double {
        guard let value = view(index).double else { throw mismatch(Double.self, at: index) }
        guard value.isFinite else { throw doesNotFit(Double.self, at: index) }
        return value
    }

    func float(_ index: Int) throws -> Float {
        if let value = view(index).float { return value }
        throw view(index).kind == .number ? doesNotFit(Float.self, at: index) : mismatch(Float.self, at: index)
    }

    @inline(__always)
    func integer<T: FixedWidthInteger>(_ type: T.Type, _ index: Int) throws -> T {
        if let value = view(index).integer(as: type) { return value }
        throw view(index).kind == .number ? doesNotFit(type, at: index) : mismatch(type, at: index)
    }

    /// A value of any type.
    func decode<T: Decodable>(_ type: T.Type, at index: Int, depth: Int) throws -> T {
        // What arrays, dictionaries, and optionals ask for by a type parameter: without their `init(from:)`, which goes through another container.
        // Unsafe, all: a value as the type that it is. Safe: the types are the same.
        if type == String.self { return try unsafe unsafeBitCast(string(index), to: type) }
        if type == Double.self { return try unsafe unsafeBitCast(double(index), to: type) }
        if type == Int.self { return try unsafe unsafeBitCast(integer(Int.self, index), to: type) }
        if type == Bool.self { return try unsafe unsafeBitCast(bool(index), to: type) }
        if type == [Double].self { return try unsafe unsafeBitCast(elements(of: index) { try double($0) }, to: type) }
        if type == [String].self { return try unsafe unsafeBitCast(elements(of: index) { try string($0) }, to: type) }
        if type == [Int].self { return try unsafe unsafeBitCast(elements(of: index) { try integer(Int.self, $0) }, to: type) }
        let decoder = JSONViewDecoder(state: self, index: index, depth: depth)
        if let conversion, let value = try conversion(type, view(index), decoder) {
            guard let value = value as? T else { throw mismatch(type, at: index) }
            return value
        }
        // (A dictionary's keys are what the text says. Its own `init(from:)` would ask for them as coding keys.)
        if convertsNames, let dictionary = type as? any NamedValues.Type, let value = try dictionary.init(self, at: index, depth: depth) as? T { return value }
        return try T(from: decoder)
    }

    @inline(__always)
    private func elements<Element>(of index: Int, _ element: (Int) throws -> Element) throws -> [Element] {
        guard view(index).kind == .array else { throw mismatch([Element].self, at: index) }
        let end = nextIndex(after: index)
        var elements: [Element] = [], child = index &+ 1
        elements.reserveCapacity(view(index).capacity)
        while child < end {
            try elements.append(element(child))
            child = nextIndex(after: child)
        }
        return elements
    }

    // MARK: Errors

    /// The way from the root to a node.
    func codingPath(to index: Int) -> [any CodingKey] {
        view(index).path(from: root).map { step in
            switch step {
            case let .name(name): JSONCodingKey(stringValue: convertsNames ? Self.fromSnakeCase(name) : name)
            case let .index(index): JSONCodingKey(intValue: index)
            }
        }
    }

    @inline(never)
    func mismatch(_ type: any Any.Type, at index: Int) -> DecodingError {
        let kind = view(index).kind
        let context = DecodingError.Context(codingPath: codingPath(to: index), debugDescription: "Expected to decode \(type) but found \(kind == .null ? "null" : "\(kind)") instead.")
        return kind == .null ? .valueNotFound(type, context) : .typeMismatch(type, context)
    }

    @inline(never)
    func doesNotFit(_ type: any Any.Type, at index: Int) -> DecodingError {
        .dataCorrupted(DecodingError.Context(codingPath: codingPath(to: index), debugDescription: "The number \(view(index).literalText.prefix(100)) does not fit in \(type)."))
    }

    @inline(never)
    func missing(_ key: any CodingKey, in index: Int) -> DecodingError {
        .keyNotFound(key, DecodingError.Context(codingPath: codingPath(to: index), debugDescription: "No value associated with the key \"\(key.stringValue)\"."))
    }
}

/// A dictionary by names, which aren't coding keys and so aren't converted.
private protocol NamedValues {
    init(_ state: JSONDecodingState, at index: Int, depth: Int) throws
}

extension Dictionary: NamedValues where Key == String, Value: Decodable {
    fileprivate init(_ state: JSONDecodingState, at index: Int, depth: Int) throws {
        guard state.view(index).kind == .object else { throw state.mismatch(Self.self, at: index) }
        self.init(minimumCapacity: state.view(index).count)
        let end = state.nextIndex(after: index)
        var name = state.firstIndex(in: index)
        while name < end {
            let key = try state.string(name)
            if self[key] == nil { self[key] = try state.decode(Value.self, at: name &+ 1, depth: depth &+ 1) }
            name = state.nextIndex(after: name &+ 1)
        }
    }
}

/// A name that members are compared with.
private struct JSONMemberName {
    let string: String
    let count: Int
    let first: UInt8, last: UInt8
    let isASCII: Bool

    /// The words of a string that needs no memory of its own; `nil` for longer ones.
    let bits: (UInt64, UInt64)?

    @inline(__always)
    init(_ string: String) {
        // Unsafe: a string's two words. Safe: any bits are integers. They're only used if they are a small string's: its last byte has bit 5 set, and bit 6 if it's ASCII
        // (`_StringObject`, as in `smallString(at:count:)`), and the count below that.
        let words = unsafe unsafeBitCast(string, to: (UInt64, UInt64).self)
        if words.1 &>> 61 == 0b111 {
            self.string = string
            let count = Int(words.1 &>> 56 & 0xF), last = max(count, 1) &- 1
            (self.count, first, isASCII, bits) = (count, UInt8(truncatingIfNeeded: words.0), true, words)
            self.last = UInt8(truncatingIfNeeded: (last < 8 ? words.0 : words.1) &>> UInt64(truncatingIfNeeded: last &* 8))
            return
        }
        var string = string
        string.makeContiguousUTF8()
        let bytes = string.utf8.span
        (count, first, last, bits) = (bytes.count, bytes.isEmpty ? 0 : bytes[0], bytes.isEmpty ? 0 : bytes[bytes.count - 1], nil)
        isASCII = !bytes.bytes.containsByte { ByteMatches(highBits: $0.vector) }
        self.string = string
    }
}

/// A key that no type has: an array's place, or a name in a coding path.
struct JSONCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(stringValue: String) { (self.stringValue, intValue) = (stringValue, nil) }
    init(intValue: Int) { (stringValue, self.intValue) = ("Index \(intValue)", intValue) }
}
