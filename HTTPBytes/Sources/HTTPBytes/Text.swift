internal import Bytes

// Fields and URLs as text, and fields replaced and removed by name: for whoever asks for a few of them. What's done for every field of every message takes and gives spans
// (`HTTPFieldStore.append(_:flags:)`, `firstValue(of:)`).

public extension HTTPFieldStore {
    /// The value of the first field named `name` as text, or `nil`: `fields.text(of: .contentType)`.
    ///
    /// All of it: what isn't UTF-8 becomes U+FFFD. (``firstValue(of:)`` gives the bytes, without a copy.)
    func text(of name: HTTPFieldName) -> String? { text(of: FieldNameSought(name)) }

    /// The value of the first field named `name`, ignoring case, as text, or `nil`: `fields.text(of: "X-Request-ID")`.
    func text(of name: String) -> String? { text(of: FieldNameSought(name.utf8Span.span.bytes)) }

    /// The values of all fields named `name` as text, in order: `fields.texts(of: .setCookie)`.
    func texts(of name: HTTPFieldName) -> [String] { texts(of: FieldNameSought(name)) }

    /// The values of all fields named `name`, ignoring case, as text, in order.
    func texts(of name: String) -> [String] { texts(of: FieldNameSought(name.utf8Span.span.bytes)) }

    /// Makes `value` the only one of `name`: in the place of the first field of that name, or as the last field if there was none. The others of that name are gone.
    ///
    /// A field that replaces one flagged ``neverIndexed`` is flagged too, and the old value is written over. (Memory that a store has outgrown isn't, here as in `append`: for
    /// secrets, ``init(byteCapacity:fieldCapacity:)`` with room for all.)
    ///
    /// - Throws: ``HTTPFieldError/invalidValue``, or ``HTTPFieldError/tooLarge``; nothing has changed then.
    mutating func set(_ name: HTTPFieldName, _ value: String, flags: UInt8 = 0) throws(HTTPFieldError) {
        try set(FieldNameSought(name), value.utf8Span.span.bytes, flags: flags)
    }

    /// Makes `value` the only one of `name`, as ``set(_:_:flags:)-(HTTPFieldName,_,_)`` does: `try fields.set("X-Request-ID", id)`. Names are compared without case; the field
    /// has the name as it's given here.
    ///
    /// - Throws: ``HTTPFieldError/invalidName`` for a name that isn't a token, ``HTTPFieldError/invalidValue``, or ``HTTPFieldError/tooLarge``; nothing has changed then.
    mutating func set(_ name: String, _ value: String, flags: UInt8 = 0) throws(HTTPFieldError) {
        let name = name.utf8Span.span.bytes
        guard name.byteCount > 0, !name.containsByte(where: HTTPCharacters.nonToken) else { throw .invalidName }
        try set(FieldNameSought(name), value.utf8Span.span.bytes, flags: flags)
    }

    /// Removes every field named `name`, and says whether there was one.
    @discardableResult
    mutating func remove(_ name: HTTPFieldName) -> Bool { remove(FieldNameSought(name), from: 0) }

    /// Removes every field named `name`, ignoring case, and says whether there was one.
    @discardableResult
    mutating func remove(_ name: String) -> Bool { remove(FieldNameSought(name.utf8Span.span.bytes), from: 0) }
}

/// A name that's looked for in a store: one that HTTPBytes knows by its index, any other by its bytes.
private struct FieldNameSought: ~Escapable {
    let bytes: RawSpan
    let known: HTTPFieldName?

    @_lifetime(immortal)
    init(_ name: HTTPFieldName) {
        bytes = name.lowercaseBytes
        known = name
    }

    @_lifetime(copy bytes)
    init(_ bytes: RawSpan) {
        self.bytes = bytes
        known = HTTPFieldName(caseInsensitive: bytes)
    }
}

private extension HTTPFieldStore {
    func firstIndex(of name: FieldNameSought, from start: Int = 0) -> Int? {
        if let known = name.known { return firstIndex(of: known, from: start) }
        var index = start
        while index < count {
            if knownNames[index] == 0xFF, field(at: index).name.equalsIgnoringASCIICase(name.bytes) { return index }
            index &+= 1
        }
        return nil
    }

    func text(of name: FieldNameSought) -> String? {
        guard let index = firstIndex(of: name) else { return nil }
        return field(at: index).valueText
    }

    func texts(of name: FieldNameSought) -> [String] {
        var texts: [String] = [], next = 0
        while let index = firstIndex(of: name, from: next) {
            texts.append(field(at: index).valueText)
            next = index &+ 1
        }
        return texts
    }

    mutating func set(_ name: FieldNameSought, _ value: RawSpan, flags: UInt8) throws(HTTPFieldError) {
        try Self.validate(value: value)
        if let first = firstIndex(of: name) {
            let growth = value.byteCount &- Int(entries[first].valueCount)
            guard byteCount &+ growth <= Int(UInt32.max) else { throw .tooLarge }
            // (The flags before the others go: one of them may be the secret.)
            let flags = flags | allFlags(of: name, from: first)
            remove(name, from: first &+ 1)
            replaceField(at: first, name: name.bytes, value: value, flags: flags)
        } else {
            try appendUnchecked(name: name.bytes, value: value, knownName: name.known, flags: flags)
        }
        // (As `append` has it.)
        if let known = name.known, known.isPseudoHeader || known.index == HTTPFieldName.host.index { needsRequestCheck = true }
    }

    func allFlags(of name: FieldNameSought, from start: Int) -> UInt8 {
        var flags: UInt8 = 0, next = start
        while let index = firstIndex(of: name, from: next) {
            flags |= entries[index].flags
            next = index &+ 1
        }
        return flags
    }

    /// Writes a field over the one at `index`, whose name is as long, and moves what follows.
    mutating func replaceField(at index: Int, name: RawSpan, value: RawSpan, flags: UInt8) {
        let old = entries[index], growth = value.byteCount &- Int(old.valueCount)
        let start = Int(old.start), valueStart = start &+ name.byteCount, oldEnd = valueStart &+ Int(old.valueCount), end = bytes.count
        if growth > 0 { bytes.append(contentsOf: repeatElement(0, count: growth)) }
        var span = bytes.mutableSpan
        span.copyBytes(within: oldEnd..<end, toByteOffset: oldEnd &+ growth)
        span.copyBytes(from: name, toByteOffset: start)
        span.copyBytes(from: value, toByteOffset: valueStart)
        if growth < 0 { removeBytes(from: end &+ growth) }
        entries[index] = Entry(start: old.start, valueCount: UInt32(value.byteCount), nameCount: old.nameCount, flags: flags)
        for later in index &+ 1..<entries.count { entries[later].start = UInt32(Int(entries[later].start) &+ growth) }
        allFlags |= flags
    }

    /// Removes the fields named `name` from the one at `start` on, moving the others together: their bytes are always in order and without gaps.
    @discardableResult
    mutating func remove(_ name: FieldNameSought, from start: Int) -> Bool {
        guard let first = firstIndex(of: name, from: start) else { return false }
        var kept = first, end = Int(entries[first].start), next: Int? = first
        for index in first..<entries.count {
            // (What's looked at is always after what has been moved.)
            if index == next {
                next = firstIndex(of: name, from: index &+ 1)
                continue
            }
            var entry = entries[index]
            let entryStart = Int(entry.start), entryCount = Int(entry.nameCount) &+ Int(entry.valueCount)
            var span = bytes.mutableSpan
            span.copyBytes(within: entryStart..<entryStart &+ entryCount, toByteOffset: end)
            entry.start = UInt32(end)
            entries[kept] = entry
            knownNames[kept] = knownNames[index]
            kept &+= 1
            end &+= entryCount
        }
        removeBytes(from: end)
        entries.removeLast(entries.count &- kept)
        knownNames.removeLast(knownNames.count &- kept)
        allFlags = entries.reduce(0) { $0 | $1.flags }
        if isEmpty { needsRequestCheck = false }
        return true
    }

    /// Drops the bytes from `end` on: written over, if there's a secret in the store, as what was moved is still there.
    @inline(never)
    mutating func removeBytes(from end: Int) {
        if hasNeverIndexed {
            for index in end..<bytes.count { bytes[index] = 0 }
        }
        bytes.removeLast(bytes.count &- end)
    }
}

public extension HTTPFieldView {
    /// The name as text.
    var nameText: String { String(decoding: name, as: UTF8.self) }

    /// The value as text: all of it, with U+FFFD for what isn't UTF-8.
    var valueText: String { String(decoding: value, as: UTF8.self) }
}

public extension HTTPURL {
    /// The host as text, without an IPv6 address's brackets and zone (``host``).
    var hostText: String { String(decoding: host, as: UTF8.self) }

    /// The path as text, as it's in the URL: percent-encoded (``path``).
    var pathText: String { String(decoding: path, as: UTF8.self) }

    /// What follows `?` as text, percent-encoded, if there's one (``query``).
    var queryText: String? {
        guard let query else { return nil }
        return String(decoding: query, as: UTF8.self)
    }

    /// What follows `#` as text, percent-encoded, if there's one (``fragment``).
    var fragmentText: String? {
        guard let fragment else { return nil }
        return String(decoding: fragment, as: UTF8.self)
    }
}
