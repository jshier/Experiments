internal import Bytes

/// Encodes `Encodable` types as JSON text, as Foundation's `JSONEncoder` does by default, without Foundation: the counterpart of ``JSONTextDecoder``.
///
/// ```swift
/// request.body = try JSONTextEncoder().encode(post)
/// ```
///
/// Values are written straight into the text, in the order in which they're encoded. Only what a container is given after the one around it went on, a value for a key that has one already,
/// and what was left behind by an error that its type caught are put in their places at the end.
///
/// The text is without blanks, and `/` isn't escaped, as with `JSONEncoder`'s `withoutEscapingSlashes`. Members keep the order in which they're encoded (`JSONEncoder` has none). Where a key
/// is encoded twice, the last value counts, and a nested container that's asked for twice goes on.
///
/// Infinities and what isn't a number throw `EncodingError.invalidValue`, with the way to them (`JSONEncoder` leaves out an array's index), and so does a value that encodes nothing; one inside
/// another is `{}`. (-0.0 is written as 0, as by ``JSONTextWriter``.) A single value container that is given an object where there is
/// one goes on with that, and any other second value throws. As with `JSONEncoder`, it's a mistake that stops the program to ask for an array where there's an object, or for a container where
/// there's a number or a string.
///
/// Where a type catches an error and goes on, what threw it leaves nothing behind, except in a single value container for which there was an object or array before: that keeps what was added,
/// as with `JSONEncoder`. Containers kept from a value that failed, or from an encoding that has ended, write nothing.
///
/// Names are compared by their bytes: `é` as one character isn't `é` as two, which `JSONEncoder` has for the same name.
///
/// Until the end, about 100 bytes are kept for every array and object and 32 for every member, besides the text: it's meant for messages, and texts of many millions of members are better
/// written by `@JSONRecord` or in parts.
///
/// Types that encode themselves inside each other take the thread's stack, as they do with any encoder: ``maximumDepth`` limits how much.
///
/// Foundation's own types encode as their `Encodable` says, which isn't what `JSONEncoder` does with `URL`, `Data`, and `Decimal`: BytesJSONFoundation has an encoder for those, and for dates.
public struct JSONTextEncoder {
    /// How coding keys become an object's names.
    public enum NameStyle: Sendable {
        /// As they are.
        case asWritten
        /// The key `oneTwoThree` is `one_two_three`, and `myURLProperty` is `my_url_property`, as `JSONEncoder`'s `convertToSnakeCase` has it. The keys of a dictionary with strings for
        /// keys stay as they are.
        case toSnakeCase
    }

    /// Writes a value in another way than its `encode(to:)`: gives what's written instead, or encodes it into `encoder` and gives `nil`. `nil` and nothing encoded leaves the value to
    /// itself. It isn't asked for numbers, strings, and Booleans, except for numbers other than `Int` and `Double` that a collection or another generic type encodes; it is for arrays of all
    /// of them.
    public typealias Conversion = (_ value: any Encodable, _ encoder: any Encoder) throws -> any JSONWritable?

    /// How many arrays and objects may be inside each other: as many as ``JSONTextDecoder`` reads if it isn't told otherwise. More throw `EncodingError.invalidValue`.
    ///
    /// Each takes 1.1 KB of stack or so in optimized code and 2.2 KB in debug builds, about as much as ``JSONTextDecoder`` takes, and what the types need themselves. (What isn't limited is a
    /// value that encodes another one in its place, by a single value container, without end.)
    public var maximumDepth = 128

    public var nameStyle = NameStyle.asWritten
    public var conversion: Conversion?

    /// What types find in their encoder's `userInfo`.
    public var userInfo: [CodingUserInfoKey: Any] = [:]

    public init() {}

    /// Encodes a value as a text of its own.
    ///
    /// - Throws: `EncodingError.invalidValue` for a number that JSON doesn't have, too many arrays and objects inside each other, or a value that encodes nothing, and what the type throws.
    public func encode<T: Encodable>(_ value: T) throws -> [UInt8] {
        var writer = JSONTextWriter(capacity: 256)
        try encode(value, into: &writer)
        return [UInt8](copying: writer.bytes)
    }

    /// Encodes a value where `writer` is, for one that keeps its memory, or as a part of a text that's written by hand:
    ///
    /// ```swift
    /// writer.beginObject()
    /// writer.writeName("posts")
    /// try encoder.encode(posts, into: &writer)
    /// writer.endObject()
    /// ```
    ///
    /// If it throws, `writer` has what it had before.
    ///
    /// Nothing is written before the value. So an array's elements need ``JSONTextWriter/beginElement()`` before each, which writes the commas, as `writeName(_:)` does for members:
    ///
    /// ```swift
    /// writer.beginArray()
    /// for post in posts {
    ///     writer.beginElement()
    ///     try encoder.encode(post, into: &writer)
    /// }
    /// writer.endArray()
    /// ```
    ///
    /// - Throws: As ``encode(_:)``.
    public func encode<T: Encodable>(_ value: T, into writer: inout JSONTextWriter) throws {
        let start = writer.byteCount, state = JSONEncodingState(self, start: start)
        // The state writes with the caller's writer, which is given back however this ends. (Whoever kept a container has the state too, and writes into nothing from then on.)
        swap(&writer, &state.main.text)
        defer { swap(&writer, &state.main.text) }
        do {
            try state.encodeAll(value)
        } catch {
            state.main.text.removeAll(after: start)
            throw error
        }
    }
}

/// What all containers of one encoding write.
///
/// The text is a stream: a container that writes ends all that are open inside it. One that has been ended and is written to after all gets a stream of its own, and that's put where the
/// container ended (or, if it hadn't begun, where it would have) once everything is written. So no text ever moves, whatever the order.
///
/// Used by one thread at a time: containers aren't `Sendable`, and nor are `JSONEncoder`'s.
///
/// Accesses to what changes with every value aren't checked for overlaps at run time (`@exclusivity(unchecked)`), which took half of the time. Safe: only code of others that runs
/// during an access could come back here and make another, and none does:
///
/// - What's written during one is a number, a Boolean, or a string that has its characters in Swift's own memory (`JSONEncodingState.native`): one that has them from an object of
///   Objective-C's, whose class can be anybody's, is copied before. That goes for values, arrays of strings, names, and what's kept of keys.
/// - A converted value writes itself into a writer of its own, and that's copied.
/// - What these properties hold are numbers, native strings, this file's streams, and (for `failure`) a path of names and indices: to copy, compare, or release them calls nobody else's code.
/// - Whatever calls a type's own code, such as a key's `stringValue`, a string's copying, or a value's `encode(to:)`, does so before the access or after it, in a statement of its own. What was
///   looked up before is looked up again, or can't have changed: a place stays where it is until the call that made it returns.
final class JSONEncodingState {
    let main = JSONEncodingStream()

    /// Who writes: what containers and encoders have, besides the state.
    struct Handle {
        fileprivate let place: UInt32

        /// When it was made, counted in values: a place can have been another value's, or this one's of an earlier attempt.
        fileprivate let birth: UInt32
    }

    /// `main` and what's put into it, or into one of the others before it.
    @safe @exclusivity(unchecked) private var streams: [JSONEncodingStream]
    @safe @exclusivity(unchecked) private var places: [JSONEncodingPlace] = []
    @safe @exclusivity(unchecked) private var members: [JSONEncodedMember] = []

    /// The last member of each name, for objects that have many.
    @safe @exclusivity(unchecked) private var tables: [UInt32: [JSONEncodedName: UInt32]] = [:]

    /// How many values have been begun.
    private var birthCount: UInt32 = 1

    /// The births of values that failed in a single value container, in order: whoever has a handle from one of them writes nothing any more.
    private var failedBirths: [Range<UInt32>] = []

    /// Whether streams have to be put together, or something has to go.
    private var hasEdits = false

    /// What went wrong where nothing can be thrown.
    @safe @exclusivity(unchecked) private var failure: EncodingError.Context?

    private let start: Int
    private let maximumDepth: Int
    private let conversion: JSONTextEncoder.Conversion?
    private let convertsNames: Bool
    let userInfo: [CodingUserInfoKey: Any]

    /// Names of keys, for some of those that were converted.
    private var names: [String: String] = [:]

    init(_ options: JSONTextEncoder, start: Int) {
        streams = [main]
        self.start = start
        maximumDepth = options.maximumDepth
        conversion = options.conversion
        convertsNames = options.nameStyle == .toSnakeCase
        userInfo = options.userInfo
        // (Enough for most messages at once, not in several steps.)
        places.reserveCapacity(16)
        members.reserveCapacity(32)
        main.open.reserveCapacity(8)
        places.append(JSONEncodingPlace(stream: 0, start: start, parent: .max, birth: 0, depth: 0, step: .root))
        main.open.append(0)
    }

    /// A string that has its characters in Swift's own memory.
    ///
    /// (Others ask an object for them, a class of anybody's: not while something's being written.)
    @inline(__always)
    private static func native(_ string: String) -> String { likely(string.isNative) ? string : copied(string) }

    @inline(never)
    private static func copied(_ string: String) -> String {
        // (`makeContiguousUTF8` leaves an object's as it is if that has them in one place.)
        String(decoding: string.utf8, as: UTF8.self)
    }

    // MARK: Places

    private func handle(_ place: UInt32) -> Handle { Handle(place: place, birth: places[Int(place)].birth) }

    /// Whether what has a handle can still write: its value isn't one that failed or was a number and done, and the encoding hasn't ended.
    @inline(__always)
    private func isLive(_ handle: Handle) -> Bool {
        let place = Int(handle.place)
        return place < places.count && (places[place].birth == handle.birth || isLiveInPlace(handle))
    }

    /// The same for one that's from a value inside a single value container, or from before the place's own.
    private func isLiveInPlace(_ handle: Handle) -> Bool {
        guard handle.birth > places[Int(handle.place)].birth else { return false }
        // The last range that doesn't start after it.
        var (low, high) = (0, failedBirths.count)
        while low < high {
            let middle = (low &+ high) &>> 1
            if failedBirths[middle].lowerBound <= handle.birth { low = middle &+ 1 } else { high = middle }
        }
        return low == 0 || !failedBirths[low &- 1].contains(handle.birth)
    }

    private func nextBirth() -> UInt32 {
        defer { birthCount += 1 }
        return birthCount
    }

    /// The stream that a place writes into, with everything ended that was open inside it.
    @inline(__always)
    private func stream(for place: UInt32) -> JSONEncodingStream {
        let stream = streams[Int(places[Int(place)].stream)]
        return stream.open.last == place ? stream : reopened(place, stream)
    }

    @inline(never)
    private func reopened(_ place: UInt32, _ stream: JSONEncodingStream) -> JSONEncodingStream {
        if places[Int(place)].isClosed { return moved(place) }
        while stream.open.last != place { closeLast(in: stream) }
        return stream
    }

    /// Ends the innermost open value.
    private func closeLast(in stream: JSONEncodingStream) {
        let place = Int(stream.open.removeLast())
        places[place].isClosed = true
        places[place].end = stream.text.byteCount
        switch places[place].kind {
        // (If there's a value after all, it takes this one's place.)
        case .nothing: stream.text._write(literal: "{}")
        case .single: break
        case .array: stream.text.endArray()
        case .object: stream.text.endObject()
        }
    }

    /// Gives a place that has been ended a stream of its own.
    private func moved(_ place: UInt32) -> JSONEncodingStream {
        let stream = JSONEncodingStream(), index = UInt32(streams.count), old = places[Int(place)]
        switch old.kind {
        case .nothing:
            streams[Int(old.home)].edits.append(JSONEncodingStream.Edit(offset: old.start, kind: .value(index)))
            (places[Int(place)].home, places[Int(place)].start) = (index, 0)
        case .array, .object:
            streams[Int(old.stream)].edits.append(JSONEncodingStream.Edit(offset: old.end, kind: .items(index)))
            stream.hasItemsOnly = true
        case .single: preconditionFailure("A second value for a single value container")
        }
        hasEdits = true
        streams.append(stream)
        stream.open.append(place)
        places[Int(place)].stream = index
        places[Int(place)].isClosed = false
        return stream
    }

    /// A new place for a value, which is next in its stream.
    @inline(__always)
    private func open(in stream: JSONEncodingStream, parent: UInt32, step: JSONEncodingPlace.Step) -> UInt32 {
        let place = UInt32(places.count), index = places[Int(parent)].stream, depth = places[Int(parent)].depth &+ 1
        let value = JSONEncodingPlace(stream: index, start: stream.text.byteCount, parent: parent, birth: nextBirth(), depth: depth, step: step)
        places.append(value)
        stream.open.append(place)
        return place
    }

    /// The same for whoever has a handle.
    func begin(_ kind: JSONEncodingPlace.Kind, at handle: Handle) { if isLive(handle) { begin(kind, at: handle.place) } }

    /// Makes a place an array or an object, unless it's one already.
    private func begin(_ kind: JSONEncodingPlace.Kind, at place: UInt32) {
        let current = places[Int(place)].kind
        guard current != kind else { return }
        precondition(current == .nothing, "A container for a value that has been encoded as something else")
        let stream = stream(for: place)
        if kind == .array { stream.text.beginArray() } else { stream.text.beginObject() }
        places[Int(place)].kind = kind
        if places[Int(place)].depth >= maximumDepth, failure == nil {
            failure = EncodingError.Context(codingPath: codingPath(to: place), debugDescription: "More than \(maximumDepth) arrays and objects inside each other.")
        }
    }

    func count(of handle: Handle) -> Int { isLive(handle) ? places[Int(handle.place)].count : 0 }

    /// The way from the root to a value; none for one that's gone.
    func codingPath(to handle: Handle) -> [any CodingKey] { isLive(handle) ? codingPath(to: handle.place) : [] }

    private func codingPath(to place: UInt32) -> [any CodingKey] {
        var path: [any CodingKey] = [], place = place
        while true {
            switch places[Int(place)].step {
            case .root: return path.reversed()
            case let .name(name): path.append(JSONCodingKey(stringValue: name))
            case let .index(index): path.append(JSONCodingKey(intValue: index))
            }
            place = places[Int(place)].parent
        }
    }

    // MARK: Members

    /// A coding key as a member's name.
    @inline(__always)
    private func name(_ key: String) -> String { convertsNames ? converted(key) : key }

    private func converted(_ key: String) -> String {
        if let name = names[key] { return name }
        let name = Self.native(Self.toSnakeCase(key))
        if names.count < 1024 { names[key] = name }
        return name
    }

    /// `oneTwo` to `one_two`: `JSONEncoder.KeyEncodingStrategy.convertToSnakeCase`'s rule.
    static func toSnakeCase(_ key: String) -> String {
        guard !key.isEmpty else { return key }
        var words: [Substring] = [], start = key.startIndex, search = key.index(after: start)
        while let upper = key[search...].firstIndex(where: \.isLargeLetter) {
            words.append(key[start..<upper])
            guard let lower = key[upper...].firstIndex(where: \.isSmallLetter) else {
                start = upper
                break
            }
            // Of several large letters, the last one belongs to the next word.
            start = key.index(before: lower)
            if start != upper { words.append(key[upper..<start]) }
            search = key.index(after: lower)
        }
        words.append(key[start...])
        return words.map { $0.lowercased() }.joined(separator: "_")
    }

    /// Writes a member's name (native), for one whose value is written next.
    @inline(__always)
    private func beginMember(_ name: String, in object: UInt32) -> JSONEncodingStream {
        let stream = stream(for: object)
        if stream.needsComma(after: UInt8(ascii: "{")) { stream.text.append(UInt8(ascii: ",")) }
        let offset = stream.text.byteCount
        stream.text.write(name)
        stream.text.append(UInt8(ascii: ":"))
        // A bit by the name's length and ends: one without its bit here isn't among the object's.
        let bit = stream.text.nameBit(at: offset)
        var replaced = UInt32.max
        if places[Int(object)].names & bit != 0, let member = member(at: offset, in: stream, of: object) {
            remove(member)
            replaced = member
        }
        places[Int(object)].names |= bit
        let index = UInt32(truncatingIfNeeded: members.count)
        members.append(JSONEncodedMember(offset: offset, stream: places[Int(object)].stream, previous: places[Int(object)].last, replaced: replaced))
        places[Int(object)].last = index
        if !tables.isEmpty, tables[object] != nil {
            let name = JSONEncodedName(stream, offset)
            tables[object]?[name] = index
        }
        return stream
    }

    /// The object's member that has the name which has just been written.
    @inline(never)
    private func member(at offset: Int, in stream: JSONEncodingStream, of object: UInt32) -> UInt32? {
        if let table = tables[object] {
            guard let member = table[JSONEncodedName(stream, offset)], !members[Int(member)].isRemoved else { return nil }
            return member
        }
        var member = places[Int(object)].last, passedCount = 0
        while member != .max {
            let other = members[Int(member)]
            if !other.isRemoved, stream.text.hasName(at: offset, equalToThatAt: other.offset, in: streams[Int(other.stream)].text) { break }
            member = other.previous
            passedCount &+= 1
        }
        // (Also if it has been found: past many others, such as those that have gone.)
        if passedCount > 32 { makeTable(of: object) }
        return member == .max ? nil : member
    }

    private func makeTable(of object: UInt32) {
        var table: [JSONEncodedName: UInt32] = [:], member = places[Int(object)].last
        while member != .max {
            let other = members[Int(member)]
            if !other.isRemoved { table[JSONEncodedName(streams[Int(other.stream)], other.offset)] = member }
            member = other.previous
        }
        tables[object] = table
    }

    private func remove(_ member: UInt32) {
        // (Its text goes at the end.)
        members[Int(member)].isRemoved = true
        hasEdits = true
    }

    /// Takes a member out whose value threw an error, for a type that catches it and goes on: what had its name before is there again.
    private func undo(_ member: UInt32, in object: UInt32) {
        if !places[Int(object)].isClosed { _ = stream(for: object) }
        guard !members[Int(member)].isRemoved else { return }
        remove(member)
        let replaced = members[Int(member)].replaced
        guard replaced != .max else { return }
        let (offset, stream) = (members[Int(replaced)].offset, streams[Int(members[Int(replaced)].stream)])
        members[Int(replaced)].isRemoved = false
        if tables[object] != nil {
            let name = JSONEncodedName(stream, offset)
            tables[object]?[name] = replaced
        }
    }

    /// Starts an array's next element.
    @inline(__always)
    private func beginElement(of array: UInt32) -> JSONEncodingStream {
        let stream = stream(for: array)
        if stream.needsComma(after: UInt8(ascii: "[")) { stream.text.append(UInt8(ascii: ",")) }
        places[Int(array)].count &+= 1
        return stream
    }

    // MARK: Values

    /// Writes a member that's a number (one that JSON has), a Boolean, or a null.
    @inline(__always)
    func write(_ value: some JSONWritable, for key: String, in object: Handle) {
        let name = name(Self.native(key))
        guard isLive(object) else { return }
        beginMember(name, in: object.place).text.write(value)
    }

    @inline(__always)
    func write(_ value: String, for key: String, in object: Handle) {
        let name = name(Self.native(key)), value = Self.native(value)
        guard isLive(object) else { return }
        beginMember(name, in: object.place).text.write(value)
    }

    @inline(__always)
    func write(_ value: some JSONWritable, in array: Handle) { if isLive(array) { beginElement(of: array.place).text.write(value) } }

    @inline(__always)
    func write(_ value: String, in array: Handle) {
        let value = Self.native(value)
        guard isLive(array) else { return }
        beginElement(of: array.place).text.write(value)
    }

    /// Writes the only value of a place.
    @inline(__always)
    func write(_ value: some JSONWritable, at handle: Handle) throws {
        guard isLive(handle) else { return }
        guard places[Int(handle.place)].kind == .nothing else { throw secondValue(value, at: handle.place) }
        stream(for: handle.place).text.write(value)
        places[Int(handle.place)].kind = .single
    }

    @inline(__always)
    func write(_ value: String, at handle: Handle) throws {
        let value = Self.native(value)
        guard isLive(handle) else { return }
        guard places[Int(handle.place)].kind == .nothing else { throw secondValue(value, at: handle.place) }
        stream(for: handle.place).text.write(value)
        places[Int(handle.place)].kind = .single
    }

    @inline(never)
    private func secondValue(_ value: Any, at place: UInt32) -> EncodingError {
        .invalidValue(value, EncodingError.Context(codingPath: codingPath(to: place), debugDescription: "There is a value already where this one was encoded."))
    }

    @inline(__always)
    func checkFinite<T: BinaryFloatingPoint>(_ value: T, at place: Handle, _ step: @autoclosure () -> JSONEncodingPlace.Step = .root) throws {
        if unlikely(!value.isFinite) { throw notFinite(value, at: place, step()) }
    }

    @inline(never)
    private func notFinite<T: BinaryFloatingPoint>(_ value: T, at place: Handle, _ step: JSONEncodingPlace.Step) -> EncodingError {
        var path = codingPath(to: place)
        switch step {
        case .root: break
        case let .name(name): path.append(JSONCodingKey(stringValue: name))
        case let .index(index): path.append(JSONCodingKey(intValue: index))
        }
        return .invalidValue(value, EncodingError.Context(codingPath: path, debugDescription: "JSON has no number for \(value)."))
    }

    /// Encodes a member of any type.
    func encode<T: Encodable>(_ value: T, for key: String, in object: Handle) throws {
        let key = Self.native(key), name = name(key)
        try encode(value, for: key, as: name, in: object)
    }

    /// Encodes a member under a name that is the key's, or that isn't to be converted. (Both are native.)
    private func encode<T: Encodable>(_ value: T, for key: String, as name: String, in handle: Handle) throws {
        if let failure { throw EncodingError.invalidValue(value, failure) }
        guard try !writeBasic(value, for: key, as: name, in: handle) else { return }
        let object = handle.place
        let stream = beginMember(name, in: object), member = places[Int(object)].last
        let place = open(in: stream, parent: object, step: .name(key))
        members[Int(member)].place = place
        do {
            try encodeItself(value, at: self.handle(place))
        } catch {
            places[Int(place)].birth = .max
            undo(member, in: object)
            throw error
        }
        if forget(place, in: stream) { members[Int(member)].place = .max }
    }

    /// Writes what dictionaries and optionals encode by a type parameter, without its `encode(to:)`, which goes through another container. (Or nothing, if nobody's there to write it.)
    ///
    /// These are functions of their own so that the ones that call themselves by way of types take less of the stack in debug builds.
    ///
    /// - Returns: `false` if it's a value of another type.
    @inline(__always)
    private func writeBasic<T: Encodable>(_ value: T, for key: String, as name: String, in handle: Handle) throws -> Bool {
        // Unsafe, all: a value as the type that it is. Safe: the types are the same.
        if T.self == Double.self { try unsafe checkFinite(unsafeBitCast(value, to: Double.self), at: handle, .name(key)) }
        let object = handle.place
        if T.self == String.self {
            let text = unsafe Self.native(unsafeBitCast(value, to: String.self))
            if isLive(handle) { beginMember(name, in: object).text.write(text) }
            return true
        }
        guard isLive(handle) else { return true }
        if T.self == Int.self {
            unsafe beginMember(name, in: object).text.write(unsafeBitCast(value, to: Int.self))
        } else if T.self == Bool.self {
            unsafe beginMember(name, in: object).text.write(unsafeBitCast(value, to: Bool.self))
        } else if T.self == Double.self {
            unsafe beginMember(name, in: object).text.write(unsafeBitCast(value, to: Double.self))
        } else {
            return false
        }
        return true
    }

    @inline(__always)
    private func writeBasic<T: Encodable>(_ value: T, in handle: Handle) throws -> Bool {
        // Unsafe and safe as above.
        if T.self == Double.self { try unsafe checkFinite(unsafeBitCast(value, to: Double.self), at: handle, .index(count(of: handle))) }
        let array = handle.place
        if T.self == String.self {
            let text = unsafe Self.native(unsafeBitCast(value, to: String.self))
            if isLive(handle) { beginElement(of: array).text.write(text) }
            return true
        }
        guard isLive(handle) else { return true }
        if T.self == Int.self {
            unsafe beginElement(of: array).text.write(unsafeBitCast(value, to: Int.self))
        } else if T.self == Bool.self {
            unsafe beginElement(of: array).text.write(unsafeBitCast(value, to: Bool.self))
        } else if T.self == Double.self {
            unsafe beginElement(of: array).text.write(unsafeBitCast(value, to: Double.self))
        } else {
            return false
        }
        return true
    }

    @inline(__always)
    private func writeBasic<T: Encodable>(_ value: T, at handle: Handle) throws -> Bool {
        // Unsafe and safe as above.
        if T.self == String.self {
            try unsafe write(unsafeBitCast(value, to: String.self), at: handle)
        } else if T.self == Int.self {
            try unsafe write(unsafeBitCast(value, to: Int.self), at: handle)
        } else if T.self == Bool.self {
            try unsafe write(unsafeBitCast(value, to: Bool.self), at: handle)
        } else if T.self == Double.self {
            let number = unsafe unsafeBitCast(value, to: Double.self)
            try checkFinite(number, at: handle)
            try write(number, at: handle)
        } else {
            return !isLive(handle)
        }
        return true
    }

    /// Encodes an element of any type.
    func encode<T: Encodable>(_ value: T, in handle: Handle) throws {
        if let failure { throw EncodingError.invalidValue(value, failure) }
        guard try !writeBasic(value, in: handle) else { return }
        let array = handle.place
        let index = places[Int(array)].count, stream = beginElement(of: array), offset = stream.text.byteCount
        let place = open(in: stream, parent: array, step: .index(index))
        do {
            try encodeItself(value, at: self.handle(place))
        } catch {
            places[Int(place)].birth = .max
            if !places[Int(array)].isClosed { _ = self.stream(for: array) }
            stream.edits.append(JSONEncodingStream.Edit(offset: offset, kind: .removal))
            hasEdits = true
            places[Int(array)].count &-= 1
            throw error
        }
        forget(place, in: stream)
    }

    /// Encodes the only value of a place, or goes on with the array or object that's there.
    func encodeSingle<T: Encodable>(_ value: T, at handle: Handle) throws {
        if let failure { throw EncodingError.invalidValue(value, failure) }
        guard try !writeBasic(value, at: handle) else { return }
        let place = handle.place, isFirst = places[Int(place)].kind == .nothing, birth = nextBirth()
        guard places[Int(place)].kind != .single else { throw secondValue(value, at: place) }
        do {
            try encodeItself(value, at: Handle(place: place, birth: birth))
        } catch {
            if isFirst { startOver(place, from: birth) }
            throw error
        }
        if places[Int(place)].kind == .nothing { begin(.object, at: place) }
    }

    /// Lets a type encode itself, or has it converted.
    private func encodeItself<T: Encodable>(_ value: T, at handle: Handle) throws {
        if conversion != nil, try convert(value, at: handle) { return }
        if try writeArray(value, at: handle) { return }
        // (A dictionary's keys are what the text has. Its own `encode(to:)` would give them as coding keys.)
        if convertsNames, let dictionary = value as? any NamedEncodables {
            begin(.object, at: handle.place)
            return try dictionary.encode(to: self, at: handle)
        }
        try value.encode(to: JSONValueEncoder(state: self, handle: handle))
    }

    /// Asks the user's conversion for another value.
    ///
    /// - Returns: `false` if it leaves the value to itself: it has given none and encoded nothing.
    @inline(never)
    private func convert<T: Encodable>(_ value: T, at handle: Handle) throws -> Bool {
        func state() -> (JSONEncodingPlace.Kind, Int, UInt32) {
            let place = Int(handle.place)
            return (places[place].kind, places[place].count, places[place].last)
        }
        let before = state()
        guard let other = try conversion?(value, JSONValueEncoder(state: self, handle: handle)) else { return state() != before }
        // (Into a writer that's nobody else's while it runs: its type's code is another's, and might even encode something here.)
        var text = JSONTextWriter()
        other.write(to: &text)
        guard places[Int(handle.place)].kind == .nothing else { throw secondValue(value, at: handle.place) }
        stream(for: handle.place).text.append(text.bytes)
        places[Int(handle.place)].kind = .single
        return true
    }

    /// Writes an array of the basic types, if it's one and is the place's first value.
    @inline(__always)
    private func writeArray<T: Encodable>(_ value: T, at handle: Handle) throws -> Bool {
        let place = handle.place
        guard T.self == [String].self || T.self == [Int].self || T.self == [Double].self, places[Int(place)].kind == .nothing else { return false }
        // Unsafe and safe as above.
        if T.self == [String].self {
            var strings = unsafe unsafeBitCast(value, to: [String].self)
            if !strings.allSatisfy(\.isNative) { strings = strings.map { Self.native($0) } }
            write(elements: strings, at: place)
        } else if T.self == [Int].self {
            unsafe write(elements: unsafeBitCast(value, to: [Int].self), at: place)
        } else {
            let numbers = unsafe unsafeBitCast(value, to: [Double].self)
            if let index = numbers.firstIndex(where: { !$0.isFinite }) { try checkFinite(numbers[index], at: handle, .index(index)) }
            write(elements: numbers, at: place)
        }
        return true
    }

    /// Encodes a member of a dictionary, whose names aren't converted.
    fileprivate func encodeNamed<T: Encodable>(_ value: T, _ name: String, in object: Handle) throws {
        let name = Self.native(name)
        try encode(value, for: name, as: name, in: object)
    }

    /// Writes an array that needs no container for its elements, and leaves its place as if it had had one.
    private func write<Element: JSONWritable>(elements: [Element], at place: UInt32) {
        begin(.array, at: place)
        let stream = stream(for: place)
        // (With its own bracket.)
        stream.text.removeAll(after: stream.text.byteCount &- 1)
        elements.write(to: &stream.text)
        stream.text.removeAll(after: stream.text.byteCount &- 1)
        places[Int(place)].count = elements.count
    }

    /// Forgets a place that has its only value, so that numbers and strings of other types than those above take no memory each.
    @inline(__always) @discardableResult
    private func forget(_ place: UInt32, in stream: JSONEncodingStream) -> Bool {
        guard Int(place) == places.count &- 1, places[Int(place)].kind == .single, stream.open.last == place else { return false }
        stream.open.removeLast()
        places.removeLast()
        return true
    }

    /// Makes room for another value in a place whose value threw an error, and has all that's left of that one write nothing.
    private func startOver(_ place: UInt32, from birth: UInt32) {
        while let last = failedBirths.last, last.lowerBound >= birth { failedBirths.removeLast() }
        failedBirths.append(birth..<birthCount)
        guard places[Int(place)].kind != .nothing else { return }
        if !places[Int(place)].isClosed { closeLast(in: stream(for: place)) }
        (places[Int(place)].kind, places[Int(place)].count) = (.nothing, 0)
        (places[Int(place)].names, places[Int(place)].last) = (0, .max)
        tables[place] = nil
        _ = moved(place)
    }

    // MARK: Containers in containers

    /// The place of a member that's a container of its own, or of an encoder if there's no `kind`.
    func nested(_ kind: JSONEncodingPlace.Kind?, for key: String, in handle: Handle) -> Handle {
        let object = handle.place, key = Self.native(key), name = name(key)
        guard isLive(handle) else { return handle }
        if kind != nil, let place = existing(name, in: object) { return self.handle(place) }
        let stream = beginMember(name, in: object), member = places[Int(object)].last
        let place = open(in: stream, parent: object, step: .name(key))
        members[Int(member)].place = place
        return self.handle(place)
    }

    /// The place of the member that has the name already.
    private func existing(_ name: String, in object: UInt32) -> UInt32? {
        guard places[Int(object)].names != 0 else { return nil }
        // Its text is compared, and then goes again.
        let stream = stream(for: object), offset = stream.text.byteCount
        stream.text.write(name)
        stream.text.append(UInt8(ascii: ":"))
        defer { stream.text.removeAll(after: offset) }
        guard let member = member(at: offset, in: stream, of: object) else { return nil }
        let place = members[Int(member)].place
        precondition(place != .max, "A container for a key that has a single value")
        return place
    }

    func nested(in handle: Handle) -> Handle {
        guard isLive(handle) else { return handle }
        let array = handle.place, index = places[Int(array)].count, stream = beginElement(of: array)
        return self.handle(open(in: stream, parent: array, step: .index(index)))
    }

    // MARK: The end

    /// Encodes the outermost value, all of it.
    func encodeAll<T: Encodable>(_ value: T) throws {
        // (Nobody writes any more afterwards: no place is left.)
        defer { places = [] }
        if T.self == String.self || T.self == Int.self || T.self == Bool.self || T.self == Double.self {
            try encodeSingle(value, at: handle(0))
        } else {
            if let failure { throw EncodingError.invalidValue(value, failure) }
            try encodeItself(value, at: handle(0))
        }
        try finish(value)
    }

    /// Ends what's open, and puts the text together if it's in parts.
    private func finish(_ value: some Encodable) throws {
        if let failure { throw EncodingError.invalidValue(value, failure) }
        guard places[0].kind != .nothing else {
            throw EncodingError.invalidValue(value, EncodingError.Context(codingPath: [], debugDescription: "The value didn't encode anything."))
        }
        for stream in streams {
            while !stream.open.isEmpty {
                // (The bracket is in the stream that the array or object began in.)
                if stream.hasItemsOnly, stream.open.count == 1 { break }
                closeLast(in: stream)
            }
        }
        guard hasEdits else { return }
        for member in members where member.isRemoved { streams[Int(member.stream)].edits.append(JSONEncodingStream.Edit(offset: member.offset, kind: .removal)) }
        var text = JSONTextWriter(capacity: main.text.byteCount &- start)
        put(main.text, main.edits, from: start, into: &text)
        main.text.removeAll(after: start)
        main.text.append(text.bytes)
    }

    /// Copies a stream's text with its edits made.
    private func put(_ source: borrowing JSONTextWriter, _ edits: [JSONEncodingStream.Edit], from start: Int, into text: inout JSONTextWriter) {
        let bytes = source.bytes
        var place = start
        // (What's removed goes first where there's also another value for it.)
        for edit in edits.sorted(by: { ($0.offset, $0.order) < ($1.offset, $1.order) }) {
            // Not in what has been passed: that's gone with all that would be in it.
            guard edit.offset >= place else { continue }
            text.append(bytes.extracting(place..<edit.offset))
            place = edit.offset
            switch edit.kind {
            case .removal:
                place = Self.endOfItem(bytes, from: place)
                // With the comma before it, or else the one after it.
                if text.ends(with: UInt8(ascii: ",")) {
                    text.removeAll(after: text.byteCount &- 1)
                } else if place < bytes.byteCount, bytes.byte(at: place) == UInt8(ascii: ",") {
                    place &+= 1
                }
            case let .value(index):
                place = Self.endOfItem(bytes, from: place)
                let value = streams[Int(index)]
                put(value.text, value.edits, from: 0, into: &text)
            case let .items(index):
                let items = streams[Int(index)]
                guard items.text.byteCount > 0 else { continue }
                if !text.ends(with: UInt8(ascii: "{")), !text.ends(with: UInt8(ascii: "[")) { text.append(UInt8(ascii: ",")) }
                put(items.text, items.edits, from: 0, into: &text)
            }
        }
        text.append(bytes.extracting(place...))
    }

    /// Where a member or an element ends that starts at `start`: at a comma, a closing bracket, or the text's end.
    private static func endOfItem(_ bytes: RawSpan, from start: Int) -> Int {
        var place = start, depth = 0, isInString = false
        while place < bytes.byteCount {
            let byte = bytes.byte(at: place)
            if isInString {
                if byte == UInt8(ascii: "\\") { place &+= 1 } else if byte == UInt8(ascii: "\"") { isInString = false }
            } else {
                switch byte {
                case UInt8(ascii: "\""): isInString = true
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth &+= 1
                case UInt8(ascii: ",") where depth == 0: return place
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    if depth == 0 { return place }
                    depth &-= 1
                default: break
                }
            }
            place &+= 1
        }
        return place
    }
}

/// Text that's written from its start to its end.
final class JSONEncodingStream {
    // (As the state's.)
    @safe @exclusivity(unchecked) var text = JSONTextWriter()

    /// The values that aren't ended, each inside the one before it.
    @safe @exclusivity(unchecked) fileprivate var open: [UInt32] = []

    /// Whether these are members or elements of one that's in another stream, with its brackets.
    fileprivate var hasItemsOnly = false

    fileprivate var edits: [Edit] = []

    /// What's to be done to the text once all is written.
    fileprivate struct Edit {
        enum Kind {
            /// The member or element here goes.
            case removal
            /// The value here is the one in that stream.
            case value(UInt32)
            /// The array or object that ends here goes on with what's in that stream.
            case items(UInt32)
        }

        let offset: Int
        let kind: Kind

        var order: Int { if case .removal = kind { 0 } else { 1 } }
    }

    @inline(__always)
    fileprivate func needsComma(after opening: UInt8) -> Bool { text.byteCount > 0 && !text.ends(with: opening) }
}

/// A value's place in the text.
struct JSONEncodingPlace {
    enum Kind { case nothing, single, array, object }

    /// The way to it from what it's in: a coding key as its type has it, or an index.
    enum Step {
        case root, name(String), index(Int)
    }

    /// The stream it's written into now.
    fileprivate var stream: UInt32

    /// Where it starts, and in which stream.
    fileprivate var home: UInt32
    fileprivate var start: Int

    /// Where its closing bracket is, if it's closed.
    fileprivate var end = 0
    fileprivate var isClosed = false
    fileprivate var kind = Kind.nothing

    fileprivate let parent: UInt32

    /// How many values had been begun before it. (Its handles have at least that, and those of a value that had the place before have less. The greatest number for a
    /// value that failed: nobody has a handle like that.)
    fileprivate var birth: UInt32
    fileprivate let depth: UInt32
    fileprivate let step: Step

    /// How many elements an array has.
    fileprivate var count = 0

    /// A bit for each name of an object, and its last member.
    fileprivate var names: UInt64 = 0
    fileprivate var last = UInt32.max

    fileprivate init(stream: UInt32, start: Int, parent: UInt32, birth: UInt32, depth: UInt32, step: Step) {
        (self.stream, home, self.start) = (stream, stream, start)
        (self.parent, self.birth, self.depth, self.step) = (parent, birth, depth, step)
    }
}

/// A member that has been written.
private struct JSONEncodedMember {
    /// Where its name is.
    let offset: Int
    let stream: UInt32

    /// The object's member before it.
    let previous: UInt32

    /// The one of the same name that this one took the place of.
    let replaced: UInt32

    var isRemoved = false

    /// Its value's place, if it has one.
    var place = UInt32.max
}

/// A name as it's written, by its bytes: `é` as one character isn't `é` as two.
private struct JSONEncodedName: Hashable {
    private let text: String

    /// The name at a place in a stream.
    init(_ stream: JSONEncodingStream, _ offset: Int) {
        text = stream.text.name(at: offset)
    }

    static func ==(one: Self, other: Self) -> Bool { one.text.utf8.elementsEqual(other.text.utf8) }

    func hash(into hasher: inout Hasher) {
        for byte in text.utf8 { hasher.combine(byte) }
    }
}

/// A dictionary by names, which aren't coding keys and so aren't converted.
private protocol NamedEncodables {
    func encode(to state: JSONEncodingState, at place: JSONEncodingState.Handle) throws
}

extension Dictionary: NamedEncodables where Key == String, Value: Encodable {
    fileprivate func encode(to state: JSONEncodingState, at place: JSONEncodingState.Handle) throws {
        for (name, value) in self { try state.encodeNamed(value, name, in: place) }
    }
}

private extension String {
    /// Whether the characters are in Swift's own memory or in the string itself, and not those of an object of Objective-C's.
    var isNative: Bool {
        @inline(__always) get {
            #if _pointerBitWidth(_64) && _endian(little)
            // Bit 61 of the second word says that a string is a small one, and bit 62 of any other that it's an object's (`_StringObject`'s discriminator).
            // Unsafe: a string's words. Safe: there are two, and any bits are integers.
            unsafe unsafeBitCast(self, to: SIMD2<UInt64>.self).y &>> 61 & 0b11 != 0b10
            #else
            isContiguousUTF8
            #endif
        }
    }
}

private extension Character {
    var isLargeLetter: Bool { unicodeScalars.contains { $0.properties.generalCategory == .uppercaseLetter || $0.properties.generalCategory == .titlecaseLetter } }
    var isSmallLetter: Bool { unicodeScalars.contains { $0.properties.generalCategory == .lowercaseLetter } }
}

private extension JSONTextWriter {
    /// The bit of the name that's written last, from `offset` on with its colon: by its length and ends.
    @inline(__always)
    func nameBit(at offset: Int) -> UInt64 {
        let count = byteCount &- offset, bytes = bytes, first = bytes.byte(at: offset &+ 1), last = bytes.byte(at: offset &+ max(count &- 3, 1))
        return 1 &<< UInt64(truncatingIfNeeded: count &* 17 &+ Int(first) &+ Int(last) &* 5)
    }

    /// Whether the name that's written last, from `offset` on, is another one. (With its colon: no name starts with another one and its quote.)
    func hasName(at offset: Int, equalToThatAt other: Int, in text: borrowing JSONTextWriter) -> Bool {
        let count = byteCount &- offset
        return other &+ count <= text.byteCount && text.bytes.extracting(other..<other &+ count).bytesEqual(bytes.extracting(offset...))
    }

    /// The name that starts at `offset`, with its escapes.
    func name(at offset: Int) -> String {
        let bytes = bytes
        var end = offset &+ 1
        while end < bytes.byteCount, bytes.byte(at: end) != UInt8(ascii: "\"") { end &+= bytes.byte(at: end) == UInt8(ascii: "\\") ? 2 : 1 }
        return bytes.extracting(min(offset &+ 1, bytes.byteCount)..<min(end, bytes.byteCount)).string(isASCII: false)
    }

    /// Forgets what's after the first `count` bytes.
    @inline(__always)
    mutating func removeAll(after count: Int) {
        // Unsafe: a place in the memory. Safe: one that has been written, or the end of that.
        unsafe place = start + min(count, byteCount)
    }

    /// Text that's JSON already.
    mutating func append(_ text: RawSpan) {
        let count = text.byteCount
        reserve(count)
        // Unsafe: a copy without a check. Safe: there's room.
        text.withUnsafeBytes { bytes in
            if let start = bytes.baseAddress { unsafe place.copyMemory(from: start, byteCount: count) }
        }
        unsafe place += count
    }
}
