public import Bytes

/// A type that's an object in JSON whatever its value, and reads and writes its members by name: every `@JSONRecord` struct is.
///
/// An enum with its tag among the members (`@JSONRecord(tag: "type")`) can only have such values, as it puts the tag beside their members. For a type with a conformance written by hand it's a promise,
/// which the compiler can't check:
///
/// - `read(from:)` reads an object, and goes past members it doesn't know, or refuses them by ``JSONScanner/_otherName(in:isRefused:)`` alone.
/// - `write(to:)` writes an object.
public protocol JSONObjectValue {}

// MARK: - Tags

public extension JSONScanner {
    /// For generated code: goes into an object, to the value of the member that tells what the others are. That's nearly always the first; if it isn't, those before it are gone past.
    ///
    /// - Parameter tag: Its name, and the closing quote. No escapes are needed for it.
    /// - Returns: Where its name is; negative if it isn't the first member, or there's none and the scanner has failed.
    @export(implementation) @inline(always)
    mutating func _beginTagged(_ tag: StaticString) -> Int {
        let start = position
        let hasMembers = beginObject()
        if hasMembers, next == UInt8(ascii: "\"") {
            let name = position &+ 1
            if likely(_takeName(tag)) { return name }
        }
        let found = findTag(tag, hasMembers: hasMembers, from: start)
        position = found.position
        return ~found.name
    }

    /// The tag's name and its value, if it isn't an object's first member.
    @usableFromInline @inline(never)
    internal func findTag(_ tag: StaticString, hasMembers: Bool, from start: Int) -> (name: Int, position: Int) {
        guard !hasFailed else { return (0, -1) }
        let wanted = tag.bytes.extracting(first: tag.utf8CodeUnitCount &- 1)
        if hasMembers {
            var scanner = self
            repeat {
                let name = scanner.memberName(isForeseen: false)
                guard !scanner.hasFailed else { return (0, -1) }
                if JSONEscapes.withUnescaped(text, from: name.start, to: name.end, { $0.bytesEqual(wanted) }) { return (name.start, scanner.position) }
                guard scanner.skipValue() else { return (0, -1) }
            } while scanner.nextMember()
            guard !scanner.hasFailed else { return (0, -1) }
        }
        note(.missing(name: String(tag.description.dropLast())), at: start)
        return (0, -1)
    }

    /// For generated code: which of a type's cases a tag is that no `_takeString` took, and goes past it.
    ///
    /// - Parameters:
    ///   - names: All names, separated by NULs.
    ///   - unknown: What to say for a string that's none of them; negative if that's refused.
    /// - Returns: Its place among the names; negative if the scanner has failed.
    @export(implementation) @inline(always)
    mutating func _otherTag(in names: StaticString, of type: StaticString, tag: StaticString, unknown: Int = -1) -> Int {
        let other = otherTag(in: names, of: type, tag: tag, unknown: unknown)
        position = other.position
        return other.index
    }

    @usableFromInline @inline(never)
    internal func otherTag(in names: StaticString, of type: StaticString, tag: StaticString, unknown: Int) -> (index: Int, position: Int) {
        guard !hasFailed else { return (-1, -1) }
        var scanner = self
        let token = scanner._string(), index = scanner._index(of: token, in: names)
        if index >= 0 { return (index, scanner.position) }
        if unknown >= 0, !scanner.hasFailed { return (unknown, scanner.position) }
        scanner._failCase(token, of: type)
        scanner._fail(in: tag)
        return (-1, -1)
    }

    /// For generated code: goes to the first of the members beside a tag: the one after it if the tag is the first, and otherwise the object's own first, the tag among those that follow.
    ///
    /// - Parameters:
    ///   - tag: What `_beginTagged` gave; the scanner is after the tag's value.
    ///   - start: The object's place.
    @export(implementation) @inline(always)
    mutating func _beginMembers(after tag: Int, from start: Int) -> Bool {
        if likely(tag > 0) { return nextMember() }
        beginAgain(at: start)
        return beginObject()
    }

    /// For generated code: reads the object that a tag was found in as a record, which goes past the tag, also if it refuses members it doesn't know.
    @export(implementation) @inline(always)
    mutating func _readRecord<Value: JSONReadable & JSONObjectValue>(_: Value.Type, tag: Int, from start: Int) -> Value? {
        // (Another such object can be inside this one, before the member that asks for this one's tag.)
        let outer = marks
        marks = (tag < 0 ? ~tag : tag) &<< 11 | remainingDepth &<< 1 | outer & 1
        beginAgain(at: start)
        let value = read(Value.self)
        marks = outer
        return value
    }

    /// Leaves an object that this has gone into, for its start.
    @export(implementation) @inline(always)
    internal mutating func beginAgain(at start: Int) {
        remainingDepth &+= 1
        _resume(at: start)
    }

    /// For generated code: refuses what's at `offset`, for a reason that's always the same.
    @export(implementation) @inline(always)
    mutating func _refuse(_ reason: StaticString, at offset: Int) {
        noteRefusal(reason, at: offset)
        position = -1
    }

    @usableFromInline @inline(never)
    internal func noteRefusal(_ reason: StaticString, at offset: Int) { note(.refused("\(reason)"), at: offset) }

    /// Whether a member that a record doesn't know is the tag of the enum that it's a value of, or another by that name.
    internal func isTag(_ name: JSONToken) -> Bool {
        let depth = marks &>> 1 & 1023, place = marks &>> 11
        // (Only members of the same object: the depth is what's left in it.)
        guard place != 0, depth == remainingDepth else { return false }
        if place == name.start { return true }
        var scanner = self
        scanner.position = place &- 1
        return string(scanner.memberName()).utf8.elementsEqual(string(name).utf8)
    }
}

// MARK: - Writing

public extension JSONTextWriter {
    /// For generated code: writes a record's members after a tag, whose object has been begun, and ends it.
    @export(implementation) @inline(always)
    mutating func _writeMembers(_ value: borrowing some JSONWritable & JSONObjectValue) {
        let offset = byteCount
        value.write(to: &self)
        // Its opening brace is the comma's place. Unsafe: a store without a check, and a place before this one. Safe: more than two bytes have been written from there on in the first case, and
        // `offset` had been in the second.
        if likely(byteCount &- offset > 2) {
            unsafe (start + offset).storeBytes(of: UInt8(ascii: ","), as: UInt8.self)
        } else {
            unsafe place = start + min(offset, byteCount)
            append(UInt8(ascii: "}"))
        }
    }
}
