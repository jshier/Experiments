internal import Bytes

/// Builds a ``JSONValue`` from a text's parts.
///
/// Elements wait on one stack until their array ends, and are then moved to it at once: each array is allocated once, with room for just what's in it.
@safe struct JSONValueBuilder: ~Copyable, JSONVisitor {
    /// The values that don't have their array or object yet, and members' names.
    private var values: _JSONStack<JSONValue>, names: _JSONStack<String>
    /// How many values and names there were where each open array or object started.
    private var starts: _JSONStack<(values: Int, names: Int)>
    private var table = JSONNameTable()

    /// How much memory a builder starts with: enough for a small message, and as much as there is on the stack at most.
    static var startingByteCount: Int { 1024 }

    /// - Precondition: Unsafe: `memory` has `startingByteCount` bytes, aligned to 16, and stays as long as the builder.
    @unsafe init(startingIn memory: UnsafeMutableRawPointer) {
        unsafe values = _JSONStack(startingIn: memory, byteCount: 512)
        unsafe names = _JSONStack(startingIn: memory + 512, byteCount: 384)
        unsafe starts = _JSONStack(startingIn: memory + 896, byteCount: 128)
    }

    /// The one value that's left at the end.
    mutating func finish() -> JSONValue { values.pop() }

    @inline(always) mutating func visitNull() { values.push(.null) }
    @inline(always) mutating func visit(_ value: Bool) { values.push(.bool(value)) }
    @inline(always) mutating func visit(_ string: JSONStringToken, in scanner: borrowing JSONScanner) { values.push(.string(scanner.string(string))) }

    @inline(always) mutating func visit(_ number: JSONNumberToken, in scanner: borrowing JSONScanner) {
        if number.isInteger, let integer = scanner.integer(number) { values.push(.integer(integer)) } else { values.push(.double(scanner.double(number))) }
    }

    @inline(always) mutating func visitName(_ name: JSONStringToken, in scanner: borrowing JSONScanner) {
        if name.saved == 0, name.end &- name.start >= 16 {
            names.push(table.string(in: scanner.text, from: name.start, count: name.end &- name.start, isASCII: scanner.isASCII))
        } else {
            names.push(scanner.string(name))
        }
    }

    @inline(always) mutating func beginArray() { starts.push((values.count, names.count)) }
    @inline(always) mutating func beginObject() { starts.push((values.count, names.count)) }

    @inline(never) mutating func endArray() {
        let start = starts.pop().values, count = values.count &- start
        guard count > 0 else { return values.push(.array([])) }
        // Unsafe: moves the stack's last `count` values. Safe: they're there, and the stack has forgotten them; each is moved once.
        let first = unsafe values.removeLast(count)
        values.push(.array([JSONValue](exactCount: count) { unsafe (first + $0).move() }))
    }

    @inline(never) mutating func endObject() {
        let start = starts.pop(), count = values.count &- start.values
        var object = JSONObject()
        if count > 0 {
            // Unsafe and safe as above: an object has as many names as values.
            let values = unsafe values.removeLast(count), names = unsafe names.removeLast(count)
            object.members = [JSONObject.Member](exactCount: count) { unsafe JSONObject.Member(name: (names + $0).move(), value: (values + $0).move()) }
        }
        values.push(.object(object))
    }
}

extension JSONValue: JSONReadable {
    /// Reads any value. A number is an ``integer(_:)`` if it's written as one that `Int64` holds.
    @inline(never)
    public static func read(from scanner: inout JSONScanner) -> JSONValue? {
        withUnsafeTemporaryAllocation(byteCount: JSONValueBuilder.startingByteCount, alignment: 16) { memory in
            // Unsafe: memory behind a pointer. Safe: it's as much as the builder wants, and the builder is gone before it.
            var builder = unsafe JSONValueBuilder(startingIn: memory.baseAddress.unsafelyUnwrapped)
            return scanner.visitValue(&builder) ? builder.finish() : nil
        }
    }
}

/// Counts values: each array and object, and everything in them but names.
struct JSONValueCounter: JSONVisitor {
    private(set) var count = 0

    @inline(always) mutating func visitNull() { count &+= 1 }
    @inline(always) mutating func visit(_: Bool) { count &+= 1 }
    @inline(always) mutating func visit(_: JSONNumberToken, in _: borrowing JSONScanner) { count &+= 1 }
    @inline(always) mutating func visit(_: JSONStringToken, in _: borrowing JSONScanner) { count &+= 1 }
    @inline(always) mutating func beginArray() { count &+= 1 }
    @inline(always) mutating func beginObject() { count &+= 1 }
}
