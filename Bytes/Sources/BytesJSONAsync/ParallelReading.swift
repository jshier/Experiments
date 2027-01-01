internal import Bytes
public import BytesAsync
@_exported public import BytesJSON
internal import Synchronization

// JSON that's in memory whole, read as a type by several cores: lines, or the elements of one array.
//
// Each worker takes the next part of the text and reads it into memory of its own; the values are then moved, not copied, into one array. There are several parts for each worker, as cores aren't
// alike and neither are parts. Cancelling the task doesn't stop them: what's read is all there, always.

public extension JSONLines {
    /// Reads all lines, with as many cores as there are and the text is worth.
    ///
    /// ```swift
    /// let posts = try await JSONLines.readConcurrently(Post.self, from: bytes)
    /// ```
    ///
    /// The values, and the errors, are those of ``BytesJSON/JSONLines/read(_:from:maximumDepth:)``.
    ///
    /// - Parameter resources: The machine: how many cores it has.
    @export(implementation)
    static func readConcurrently<Value: JSONReadable & Sendable>(
        _: Value.Type = Value.self, from text: [UInt8], maximumDepth: Int = 128, resources: SystemResources = .current
    ) async throws(JSONReadingError) -> [Value] {
        let count = _ParallelParts<Value>.count(forByteCount: text.count, resources), stride = text.count / count
        guard count > 1 else { return try read(Value.self, from: text.span.bytes, maximumDepth: maximumDepth) }
        let parts = _ParallelParts<Value>(count: count)
        await forEachClaimed(count, workers: _ParallelParts<Value>.workers(resources), state: {}) { index, _ in
            guard parts.isWanted(index) else { return }
            // From the first line that starts in the part, to the first that starts after it.
            let bytes = text.span.bytes
            let start = index == 0 ? 0 : min(_lineEnd(in: bytes, from: index * stride - 1) + 1, bytes.byteCount)
            let end = index == count - 1 ? bytes.byteCount : min(_lineEnd(in: bytes, from: (index + 1) * stride - 1) + 1, bytes.byteCount)
            guard start < end else { return }
            var values = _JSONStack<Value>()
            do throws(JSONReadingError) {
                try forEach(Value.self, in: bytes.extracting(start..<end), maximumDepth: maximumDepth) { values.push($0) }
                parts.finish(index, values)
            } catch {
                parts.fail(index, error, at: start, after: values.count)
            }
        }
        return try parts.joined()
    }
}

public extension Array where Element: JSONReadable & Sendable {
    /// Reads an array's text, with as many cores as there are and the text is worth.
    ///
    /// ```swift
    /// let posts = try await [Post](concurrentlyReading: bytes)
    /// ```
    ///
    /// The elements, and the errors, are those of ``BytesJSON/JSONReadable/init(json:maximumDepth:)``.
    ///
    /// - Parameter resources: The machine: how many cores it has.
    @export(implementation)
    init(concurrentlyReading text: [UInt8], maximumDepth: Int = 128, resources: SystemResources = .current) async throws(JSONReadingError) {
        let count = _ParallelParts<Element>.count(forByteCount: text.count, resources), workers = _ParallelParts<Element>.workers(resources)
        if count > 1, let cuts = await _cuts(in: text, count: count, workers: workers), cuts.places.count > 1 {
            let parts = _ParallelParts<Element>(count: cuts.places.count)
            await forEachClaimed(cuts.places.count, workers: workers, state: {}) { index, _ in
                guard parts.isWanted(index) else { return }
                var elements = _JSONStack<Element>()
                let end = index + 1 < cuts.places.count ? cuts.places[index + 1] : nil
                // Unsafe: the text has to be UTF-8. Safe: every chunk was looked at for that.
                if unsafe _JSONParts.read(text.span.bytes, after: cuts.places[index], to: end, isASCII: cuts.isASCII, maximumDepth: maximumDepth, into: &elements) {
                    parts.finish(index, elements)
                } else {
                    parts.fail(index)
                }
            }
            if let elements = try? parts.joined() {
                self = elements
                return
            }
        }
        // A small one, or something's wrong, and reading it from its start tells what.
        try self.init(json: text.span.bytes, maximumDepth: maximumDepth)
    }
}

/// Where an array's parts start: its bracket, and commas between its elements; `nil` if the text isn't an array, or not UTF-8.
@usableFromInline
func _cuts(in text: [UInt8], count: Int, workers: Int) async -> (places: [Int], isASCII: Bool)? {
    guard let first = text.firstIndex(where: { $0 != 0x20 && $0 != 0x0A && $0 != 0x0D && $0 != 0x09 }), text[first] == UInt8(ascii: "[") else { return nil }
    let stride = text.count / count, summaries = Mutex([_JSONParts.Summary?](repeating: nil, count: count))
    @Sendable func range(_ index: Int) -> Range<Int> { index * stride..<(index == count - 1 ? text.count : (index + 1) * stride) }
    await forEachClaimed(count, workers: workers, state: {}) { index, _ in
        let summary = _JSONParts.summary(of: text.span.bytes, in: range(index))
        summaries.withLock { $0[index] = summary }
    }
    // What each chunk starts in: known one after the other.
    var starts: [(isInString: Bool, depth: Int)] = [], isInString = false, depth = 0, isASCII = true
    for summary in summaries.withLock({ $0 }) {
        guard let summary else { return nil }
        starts.append((isInString, depth))
        depth += isInString ? summary.depthInside : summary.depthOutside
        if summary.flipsString { isInString.toggle() }
        isASCII = isASCII && summary.isASCII
    }
    let known = starts, places = Mutex([Int?](repeating: nil, count: count))
    await forEachClaimed(count - 1, workers: workers, state: {}) { index, _ in
        let place = _JSONParts.firstComma(in: text.span.bytes, range(index + 1), isInString: known[index + 1].isInString, depth: known[index + 1].depth)
        places.withLock { $0[index + 1] = place }
    }
    return ([first] + places.withLock { $0 }.compactMap(\.self), isASCII)
}

/// What the workers have read, part by part, and the first part that something's wrong with.
public final class _ParallelParts<Value: Sendable>: Sendable {
    /// One part's values, on their way to the array.
    @usableFromInline final class Part: @unchecked Sendable {
        // Safe: it's used by the worker that makes it, then in the lock's array, and once the workers are done by the task that joins them.
        @usableFromInline var values: _JSONStack<Value>

        @inlinable init(_ values: consuming _JSONStack<Value>) { self.values = values }
    }

    private struct State: Sendable {
        var parts: [Part?]
        var failure: (index: Int, error: JSONReadingError, offset: Int, count: Int)?
    }

    private let state: Mutex<State>

    public init(count: Int) { state = Mutex(State(parts: [Part?](repeating: nil, count: count))) }

    /// How many tasks read at once: every core up to 16, and of a machine that has more its performance cores.
    ///
    /// Reading makes memory for its values, whose pages the system hands out to one after the other, so what many cores gain gets less: of an M3 Ultra (24 + 8) 24 read
    /// 50 MB of lines in 5.4 ms and all 32 in 7.1, for 1.7 times the CPU time; 400 MB took 33 and 38 ms, and an array of 50 MB 6.0 and 7.7. (An M1 Max's ten were measured together, 2026-12-26.)
    public static func workers(_ resources: SystemResources) -> Int { min(resources.cores, Swift.max(16, resources.performanceCores)) }

    /// How many parts a text is worth: none is smaller than what takes longer to read than a task to start.
    public static func count(forByteCount count: Int, _ resources: SystemResources) -> Int {
        let workers = workers(resources)
        return workers > 1 ? Swift.max(1, min(count / (64 << 10), workers * 4)) : 1
    }

    /// Whether a part's values are still needed: not after one that couldn't be read.
    public func isWanted(_ index: Int) -> Bool { state.withLock { index < $0.failure?.index ?? .max } }

    @export(implementation)
    public func finish(_ index: Int, _ values: consuming _JSONStack<Value>) { keep(Part(values), index) }

    @usableFromInline func keep(_ part: Part, _ index: Int) { state.withLock { $0.parts[index] = part } }

    /// Something's wrong with a part, and what that is, reading the text from its start tells.
    public func fail(_ index: Int) { fail(index, JSONReadingError(reason: .text(.invalidValue), offset: 0), at: 0, after: 0) }

    /// The parts, once the workers are done.
    @usableFromInline func finished() throws(JSONReadingError) -> [Part?] {
        let (parts, failure) = state.withLock { ($0.parts, $0.failure) }
        if let failure { throw Self.moved(failure.error, by: failure.offset, after: parts[..<failure.index].reduce(0) { $0 + ($1?.values.count ?? 0) }) }
        return parts
    }

    public func fail(_ index: Int, _ error: JSONReadingError, at offset: Int, after count: Int) {
        state.withLock { state in
            if index < state.failure?.index ?? .max { state.failure = (index, error, offset, count) }
        }
    }

    /// All values in one array.
    ///
    /// - Throws: The first part's error, as it would be if the text were read from its start.
    @export(implementation)
    public func joined() throws(JSONReadingError) -> [Value] {
        let parts = try finished()
        // Unsafe: an array whose elements aren't there yet, and moves without checks. Safe: there's room for all, and each part's are moved once.
        return unsafe [Value](unsafeUninitializedCapacity: parts.reduce(0) { $0 + ($1?.values.count ?? 0) }) { room, initialized in
            for part in parts {
                guard let part, part.values.count > 0 else { continue }
                let count = part.values.count
                unsafe (room.baseAddress.unsafelyUnwrapped + initialized).moveInitialize(from: part.values.removeLast(count), count: count)
                initialized += count
            }
        }
    }

    /// An error in a part, whose path starts with a number of values, as one of the whole text.
    private static func moved(_ error: JSONReadingError, by offset: Int, after count: Int) -> JSONReadingError {
        var error = error
        error.offset += offset
        if case let .index(index)? = error.path.first { error.path[0] = .index(index + count) }
        return error
    }
}
