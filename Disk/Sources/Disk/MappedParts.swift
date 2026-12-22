public import Bytes
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Bytes that lie in several mappings, read as one range: a split archive's parts end to end, or any ranges of mapped
/// files (what's after each part's own header, a block that continues in the next file of a set).
///
/// Offsets count over the whole. What lies in one part is read in place; only a range that crosses from one part to the
/// next is copied (``withBytes(_:scratch:_:)``, ``mapped(_:)``), or read a part at a time (``run(at:)``). Parts are any
/// size: page boundaries don't matter.
///
/// ```swift
/// let parts = try MappedParts(paths: ["a.7z.001", "a.7z.002"])
/// var scratch: RawStorage?
/// let header = parts.withBytes(offset..<offset + 32, scratch: &scratch) { parse($0) }
/// var position = range.lowerBound
/// while position < range.upperBound {                          // a long range, a part at a time, nothing copied
///     let run = parts.run(at: position..<range.upperBound)
///     decode(run.bytes)
///     position += run.range.count
/// }
/// ```
///
/// One file (``init(_:)``) allocates nothing and is handed back as it is (``single``), so a reader's ordinary path stays
/// its own. Copies share the mappings, which go with the last of them.
public struct MappedParts: Sendable {
    /// A range of a mapped file.
    public struct Part: Sendable {
        public let file: MappedFile
        public let range: Range<Int>

        /// - Precondition: `range` is within the file.
        @inlinable
        public init(file: MappedFile, range: Range<Int>) {
            precondition(range.lowerBound >= 0 && range.upperBound <= file.count, "a part outside its file")
            self.file = file
            self.range = range
        }

        /// The range's bytes, borrowing this value, which keeps the mapping alive.
        public var bytes: RawSpan {
            @_lifetime(borrow self)
            get {
                // Unsafe: the span's lifetime, set by hand from the mapping's to this value's. Safe: this value holds the
                // mapping for as long as the borrow.
                unsafe _overrideLifetime(file.bytes.extracting(range), borrowing: self)
            }
        }
    }

    /// Several parts, and where each starts in the whole.
    @usableFromInline final class Table: Sendable {
        let parts: [Part]
        /// One more than the parts: the last is the end.
        let starts: [Int]

        init(parts: [Part], starts: [Int]) {
            self.parts = parts
            self.starts = starts
        }
    }

    @export(implementation) let first: MappedFile
    @export(implementation) let table: Table?
    /// The whole's size in bytes.
    public let count: Int

    /// One file, whole.
    public init(_ file: MappedFile) {
        first = file
        table = nil
        count = file.count
    }

    /// `parts`, end to end. Empty ones keep their place (``start(ofPart:)``) and hold nothing.
    ///
    /// - Precondition: There's at least one, and their sizes' sum fits an `Int`.
    public init(_ parts: [Part]) {
        precondition(!parts.isEmpty, "no parts")
        first = parts[0].file
        if parts.count == 1, parts[0].range == 0..<parts[0].file.count {
            table = nil
            count = first.count
            return
        }
        var starts: [Int] = []
        starts.reserveCapacity(parts.count + 1)
        var total = 0
        for part in parts {
            starts.append(total)
            total += part.range.count
        }
        starts.append(total)
        table = Table(parts: parts, starts: starts)
        count = total
    }

    /// The files at `paths`, whole, end to end: each opened, mapped (``MappedFile/init(path:access:source:)``), and
    /// closed before the next, so a set of thousands needs one descriptor.
    ///
    /// - Throws: ``DiskError/system(_:path:_:)`` naming the file that can't be opened or mapped.
    /// - Precondition: There's at least one.
    public init(paths: [FilePath], access: MappedFile.Access = .random) throws(DiskError) {
        precondition(!paths.isEmpty, "no parts")
        if paths.count == 1 {
            try self.init(MappedFile(path: paths[0], access: access))
            return
        }
        var parts: [Part] = []
        parts.reserveCapacity(paths.count)
        for path in paths {
            let file = try MappedFile(path: path, access: access)
            parts.append(Part(file: file, range: 0..<file.count))
        }
        self.init(parts)
    }

    /// The one file all of it is, whole: `nil` when there are several parts, or a part of a file.
    @inlinable public var single: MappedFile? { table == nil ? first : nil }

    /// The parts there are: 1 for ``single``.
    public var partCount: Int { table?.parts.count ?? 1 }

    /// Where part `index` starts in the whole.
    ///
    /// - Precondition: `index` is a part's.
    public func start(ofPart index: Int) -> Int {
        guard let table else {
            precondition(index == 0, "no such part")
            return 0
        }
        precondition(index >= 0 && index < table.parts.count, "no such part")
        return table.starts[index]
    }

    /// Part `index`'s bytes.
    ///
    /// - Precondition: `index` is a part's.
    public func part(_ index: Int) -> Part {
        guard let table else {
            precondition(index == 0, "no such part")
            return Part(file: first, range: 0..<first.count)
        }
        return table.parts[index]
    }

    /// The part holding the byte at `offset` (a binary search; never an empty part). For `count`, the last part.
    ///
    /// - Precondition: `offset` is in `0...count`.
    public func partIndex(containing offset: Int) -> Int {
        precondition(offset >= 0 && offset <= count, "an offset outside the parts")
        guard let table else { return 0 }
        return Self.partIndex(containing: offset, in: table.starts)
    }

    /// The part holding `offset`, by where each starts (and the end, last): the last one starting at or before it. An empty
    /// part shares its start with the next one, which wins.
    static func partIndex(containing offset: Int, in starts: [Int]) -> Int {
        var low = 0, high = starts.count - 2
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// The bytes from `range`'s start that lie in one part, up to its end or the part's: all of `range`, unless it
    /// crosses into the next part.
    ///
    /// - Returns: The mapping and the bytes' range in it: empty only for an empty `range`.
    /// - Precondition: `range` is in `0...count`.
    @inlinable @inline(__always)
    public func run(at range: Range<Int>) -> Part {
        guard table != nil else { return Part(file: first, range: range) }
        return runInParts(at: range)
    }

    /// ``run(at:)`` with several parts.
    @usableFromInline
    func runInParts(at range: Range<Int>) -> Part {
        precondition(range.lowerBound >= 0 && range.upperBound <= count, "a range outside the parts")
        let table = table!
        let index = partIndex(containing: range.lowerBound)
        let part = table.parts[index]
        let from = range.lowerBound - table.starts[index]
        let end = min(part.range.count, from + range.count)
        // An empty range at the end of the whole, after an empty last part, may start past it.
        let start = min(from, end)
        return Part(file: part.file, range: (part.range.lowerBound + start)..<(part.range.lowerBound + end))
    }

    /// Asks for what a reader at `position` in one part comes to in the parts after it (``MappedFile/readAhead(at:within:)``): from
    /// `next`, where the next one starts, as far ahead as within one file, or to `end`.
    ///
    /// - Parameter readsWhole: As ``MappedFile/ReadAhead/readsWhole``.
    /// - Precondition: `next...end` is in `0...count`.
    public func readAhead(_ next: Int, to end: Int, from position: Int, readsWhole: Bool) {
        var next = next
        while next < end, next - position < 2 * AskedStretches.defaultStretch {
            let run = run(at: next..<end)
            _ = run.file.readAhead(at: run.range.lowerBound, within: readsWhole ? 0..<run.file.count : run.range)
            next += run.range.count
        }
    }

    /// Calls `body` with the bytes in `range` as one span: in place where they lie in one part, else joined in
    /// `scratch` (made, or made larger, when it's needed). For short ranges: headers, a decoder's piece.
    ///
    /// - Precondition: `range` is in `0...count`.
    public func withBytes<R, E: Error>(
        _ range: Range<Int>, scratch: inout RawStorage?, _ body: (RawSpan) throws(E) -> R
    ) throws(E) -> R {
        let run = run(at: range)
        if run.range.count == range.count { return try body(run.bytes) }
        let storage = Self.room(range.count, in: &scratch)
        // Unsafe: the scratch storage's bytes, written. Safe: `range.count` of them, within it (above); the caller's
        // own for the call (an `inout`).
        unsafe storage.withOutputRawSpan(overwriting: 0..<range.count) { copyBytes(range, into: &$0) }
        return try body(storage.bytes(0..<range.count))
    }

    /// `scratch`, made (or made again) with room for `count` bytes.
    private static func room(_ count: Int, in scratch: inout RawStorage?) -> RawStorage {
        if let scratch, scratch.byteCount >= count { return scratch }
        let made = RawStorage(byteCount: count)
        scratch = made
        return made
    }

    /// Appends the bytes in `range` to `output`, from as many parts as they lie in.
    ///
    /// - Precondition: `range` is in `0...count`, and fits `output`.
    public func copyBytes(_ range: Range<Int>, into output: inout OutputRawSpan) {
        var position = range.lowerBound
        while position < range.upperBound {
            let run = run(at: position..<range.upperBound)
            output.append(copying: run.bytes)
            position += run.range.count
        }
    }

    /// The bytes in `range` in a mapping that can be kept: their own part's, or when they cross parts, a copy in memory.
    /// For what outlives a call and holds the mapping (an archive's directory, whose names are read in place). `scratch`
    /// and a closure do for the rest (``withBytes(_:scratch:_:)``).
    ///
    /// - Returns: The mapping, and where `range` starts in it.
    /// - Throws: ``DiskError/system(_:path:_:)`` with `mmap`'s error, when the memory for a copy can't be had.
    /// - Precondition: `range` is in `0...count`.
    public func mapped(_ range: Range<Int>) throws(DiskError) -> (file: MappedFile, offset: Int) {
        let run = run(at: range)
        if run.range.count == range.count { return (run.file, run.range.lowerBound) }
        do throws(Errno) {
            return try (MappedFile(copying: range, of: self), 0)
        } catch {
            throw .system("mmap", path: "memory for \(range.count) bytes", error)
        }
    }

    /// Everything in one mapping: ``single``, or a copy in an unlinked temporary file. For readers that take one mapping
    /// (the copy costs the whole's size on disk, until the mapping goes); ``run(at:)`` costs nothing.
    ///
    /// - Throws: ``DiskError/cancelled`` when the task is cancelled between parts; ``DiskError/system(_:path:_:)`` with
    ///   the error of making, writing, or mapping the temporary file.
    public func joined() throws(DiskError) -> MappedFile {
        guard let table else { return first }
        let descriptor = try MappedFile.unlinkedTemporaryFile()
        defer { MappedFile.closeTemporaryFile(descriptor) }
        for (index, part) in table.parts.enumerated() where !part.range.isEmpty {
            if Task.isCancelled { throw .cancelled }
            var position = table.starts[index]
            try part.file.forEachPiece(in: part.range) { piece throws(DiskError) in
                try piece.withUnsafeBytes { bytes throws(DiskError) in
                    // Unsafe: the part's mapped bytes, to `pwrite`. Safe: the piece's own, valid for the call.
                    try unsafe FileIO.writeFully(descriptor.rawValue, bytes.baseAddress!, count: bytes.count, at: position, path: .none)
                }
                position += piece.byteCount
            }
        }
        do throws(Errno) {
            return try MappedFile(descriptor, count: count, access: .random)
        } catch {
            throw .system("mmap", path: "a temporary file", error)
        }
    }
}
