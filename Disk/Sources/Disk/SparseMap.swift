/// Where the bytes stored of a sparse file go: its pieces, one after another in the archive, with holes between them, before
/// them, or after them that read as zeros and aren't stored; or nothing but a hole.
///
/// Built a number at a time, as archives write one, then checked as a whole (``end(at:)``). Reused for the next file
/// (``removeAll()``), its memory kept.
///
/// ```swift
/// map.append(65_536); map.append(4_096)      // 4 KiB at 64 KiB
/// guard map.end(at: 1_000_000) else { … }    // pieces out of order, over one another, or past the end
/// ```
public struct SparseMap: Sendable {
    /// Each piece's offset in the file and its byte count, in turn: after ``end(at:)``, in order, none empty, and none starting
    /// where another ends.
    public private(set) var numbers: [Int] = []
    /// The file's size, holes included.
    public private(set) var size = 0
    /// The pieces' bytes: what's stored.
    public private(set) var storedByteCount = 0

    /// No pieces, of an empty file.
    public init() {}

    /// No pieces again: the memory is kept, up to that of 32,768 of them.
    public mutating func removeAll() {
        if numbers.capacity <= 1 << 16 { numbers.removeAll(keepingCapacity: true) } else { numbers = [] }
        size = 0
        storedByteCount = 0
    }

    /// Room for `count` pieces.
    public mutating func reservePieces(_ count: Int) { numbers.reserveCapacity(2 * count) }

    /// The next number: a piece's offset, or its byte count.
    public mutating func append(_ number: Int) { numbers.append(number) }

    /// Takes `other`'s pieces, copied into this map's own memory.
    mutating func copy(_ other: SparseMap) {
        removeAll()
        numbers.append(contentsOf: other.numbers)
        size = other.size
        storedByteCount = other.storedByteCount
    }

    /// Ends the map of a file of `size` bytes: its pieces checked, the empty ones dropped (writers mark the file's end with one),
    /// and those with no hole between them joined.
    ///
    /// - Returns: `false` for numbers that aren't a map: a piece without its count, a negative number, pieces out of order or over
    ///   one another, one past the file's end.
    public mutating func end(at size: Int) -> Bool {
        guard numbers.count % 2 == 0, size >= 0 else { return false }
        var end = 0, total = 0, kept = 0
        for index in stride(from: 0, to: numbers.count, by: 2) {
            let offset = numbers[index], count = numbers[index + 1]
            let (pieceEnd, overflowed) = offset.addingReportingOverflow(count)
            guard offset >= end, count >= 0, !overflowed, pieceEnd <= size else { return false }
            guard count > 0 else { continue }
            if kept > 0, offset == end {
                numbers[kept - 1] += count
            } else {
                numbers[kept] = offset
                numbers[kept + 1] = count
                kept += 2
            }
            // (No more than the size, as the pieces are apart.)
            total += count
            end = pieceEnd
        }
        numbers.removeLast(numbers.count - kept)
        self.size = size
        storedByteCount = total
        return true
    }

    /// The holes there may be: one before each piece (empty before one that starts the file), and one after the last.
    var holeCount: Int { numbers.count / 2 + 1 }

    /// The hole before piece `index`, or after the last piece.
    func hole(_ index: Int) -> Range<Int> {
        let start = index == 0 ? 0 : numbers[2 * index - 2] + numbers[2 * index - 1]
        return start..<(2 * index < numbers.count ? numbers[2 * index] : size)
    }

    /// Stored bytes that go in one place, and the hole before them.
    public struct Run: Sendable {
        /// The hole before the run, where it starts a piece: empty elsewhere.
        public var hole: Range<Int>
        /// Where the run goes in the file, and its byte count.
        public var offset: Int
        public var count: Int
    }

    /// A place in the stored bytes, moved forward run by run.
    public struct Cursor: Sendable {
        private var piece = 0
        /// The bytes of the piece passed.
        private var taken = 0
        /// Where the last run ended in the file.
        private var end = 0

        /// At the first stored byte.
        public init() {}

        /// The next stored bytes that go in one place: at most `available` of them (at least one).
        ///
        /// - Precondition: `map` ended, and has a stored byte left.
        public mutating func next(_ available: Int, in map: SparseMap) -> Run {
            let offset = map.numbers[piece], count = map.numbers[piece + 1]
            let start = offset + taken, run = min(count - taken, available)
            let hole = taken == 0 ? end..<offset : start..<start
            taken += run
            end = start + run
            if taken == count {
                piece += 2
                taken = 0
            }
            return Run(hole: hole, offset: start, count: run)
        }

        /// The hole after the last piece, once every run has been passed: empty where a piece ends the file.
        public func lastHole(in map: SparseMap) -> Range<Int> { end..<map.size }
    }
}
