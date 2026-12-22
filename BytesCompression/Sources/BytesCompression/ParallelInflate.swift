public import Bytes
internal import Dispatch
internal import Synchronization

/// DEFLATE (raw, zlib, or gzip) decompressed on several cores at once, where the stream allows it, and
/// sequentially where it doesn't: always the same output as ``DeflateDecoder``.
///
/// A DEFLATE stream has no index, and a block can copy from anywhere in the 32 KB before it, so in general
/// it decodes in order. But a sync flush (an empty stored block: bytes `00 00 FF FF`, as every chunk of a
/// ``ParallelDeflateEncoder`` ends with) leaves the stream between blocks on a byte boundary, and if no
/// later match reaches back across it, what follows decodes on its own. The decoder speculates, as
/// rapidgzip and pugz do, but accepts a speculation only when it's proven right:
///
/// 1. The input is cut into windows, up to four (`segmentsPerLane`) per lane, so a lane that runs slow (a busy or
///    efficiency core) holds up one small segment, not a whole share of the stream. Each window's split point
///    is just after the first `00 00 FF FF` in it that a block header could follow (a vectorized scan; most
///    `00 00 FF FF`s inside blocks are followed by bits no header starts with).
/// 2. The lanes take the segments in order, each the next not yet taken, find its split points (each
///    depends only on its window), and decode it from nothing: segment 0 from the stream's first block,
///    segment *j* from split *j* to the next, into a buffer of its own (a window without a split point has
///    no segment). A match reaching back past a segment's start finds no data there and throws. A segment that
///    reaches its end inside a block (the next split was a false `00 00 FF FF`: Huffman-coded bits, or a
///    stored block's data) decodes on to the following split, and so on, until it ends between blocks at
///    one or the stream ends.
/// 3. The segments are joined in order from segment 0, which starts where the stream does. A segment whose
///    start is proven (the previous one ended exactly there, between blocks) and that ended between blocks
///    at a later split, or with the stream's final block, without throwing, is accepted: its start was a
///    real block boundary, its blocks parse the same whatever came before, and its matches stayed within
///    it, so its bytes are the stream's. Its end is then proven, by induction. The lanes copy each accepted
///    segment to the output as soon as every one before it is, while the others are still decoding.
/// 4. A segment that failed (a match across its start, corrupt data) is decoded again sequentially, into
///    the output after what's joined so far, so matches reach the stream's real history, until that
///    decode is between blocks at a later split; the join goes on from there. A bad split costs its own
///    region, not the stream. Only if segment 0 fails (or no split points are found) is the whole stream
///    decoded sequentially.
///
/// Streams from ``ParallelDeflateEncoder`` with `independentChunks`, pigz `-i`, and zlib streams with full
/// flushes decode in parallel. Others (matches across every split) decode their first segment in parallel
/// and the rest sequentially. The segments' bytes are copied to the output in order; gzip's CRC-32 and
/// zlib's Adler-32 are computed per segment and combined.
///
/// Segments keep their buffers, each sized to the largest output it has held (about the stream's output in
/// all, however many segments): after the first stream of a size, decoding allocates nothing.
///
/// Three ways to run the segment workers (`InflateScheduler`), as for ``ParallelDeflateEncoder``:
///
/// - ``decompressAll(_:into:)``: synchronous, on Dispatch's `concurrentPerform`, the calling thread among them.
/// - `decompressAll(_:into:on:)` (BytesCompressionAsync): the whole call on a Dispatch queue; the calling task
///   suspends, its thread free.
/// - `decompressAllConcurrently(_:into:)` (BytesCompressionAsync): the workers child tasks of a task group on the
///   cooperative thread pool, and the call's sequential parts (the plan, the join, a sequential decode) a child task
///   of their own.
///
/// The async forms stop early when their task is cancelled: workers take no more segments, and the call throws
/// `CancellableError.cancelled` with nothing appended (a sequential decode, once started, runs to its end).
@safe
public struct ParallelDeflateDecoder: ~Copyable {
    /// The container: raw DEFLATE, zlib, or gzip.
    public let format: DeflateFormat
    /// The most segments decoded at once.
    var laneCount: Int { lanes.count &- 1 }
    /// How the last stream was decoded: how many segments decoded in parallel were accepted (1 if
    /// sequentially).
    public private(set) var lastSegmentCount = 0
    /// How many segments the last stream was split into (1 if none), for tests: more than
    /// ``lastSegmentCount`` when a split wasn't a block boundary or a segment's region was decoded again.
    package private(set) var lastSplitCount = 0
    /// How many times the last stream's join decoded a failed segment's region again, sequentially.
    package private(set) var lastRepairCount = 0

    /// Each lane's decoder state, raw DEFLATE; then one that reads the container's header (segment 0 starts
    /// after it).
    private var lanes: UniqueArray<InflateLane>
    private var segments: UniqueArray<InflateSegment>
    private var sequential: DeflateDecoder
    /// What the segment workers share during a call (the segment counter, the budget, what's delivered): made once, so
    /// a call allocates nothing for it.
    private let scheduler = InflateScheduler()

    /// The smallest window a stream is cut into for its segments, in compressed bytes.
    static var minimumSegment: Int { 16 << 10 }

    /// The most segments per lane: enough that the lanes finish close together, few enough that each
    /// segment's fixed costs (a reset, a checksum to combine, a copy to start) stay small.
    static var segmentsPerLane: Int { 4 }

    /// Creates a decoder.
    ///
    /// - Parameters:
    ///   - format: The container.
    ///   - lanes: How many segments to decode at once, at least 1: usually every core (with several segments a
    ///     lane, efficiency cores add their share).
    public init(format: DeflateFormat = .raw, lanes: Int) {
        self.format = format
        let laneCount = max(lanes, 1)
        var lanes = UniqueArray<InflateLane>(capacity: laneCount &+ 1)
        for index in 0...laneCount {
            // The last reads the container's header; the others start inside the DEFLATE data.
            lanes.append(InflateLane(format: index == laneCount ? format : .raw))
        }
        self.lanes = lanes
        let segmentCount = laneCount &* Self.segmentsPerLane
        var segments = UniqueArray<InflateSegment>(capacity: segmentCount)
        for _ in 0..<segmentCount {
            segments.append(InflateSegment())
        }
        self.segments = segments
        sequential = DeflateDecoder(format: format)
    }

    // MARK: - Synchronous

    /// Decompresses one whole stream from `input` into `output`, in parallel if the stream allows it.
    /// Blocks the calling thread until done.
    ///
    /// Every call starts a new stream (nothing carries over from the last). A gzip stream's members are all
    /// decoded, as ``DeflateDecoder/decompressAll(_:into:)`` decodes them: the first in parallel if it allows it
    /// (``lastSegmentCount`` describes it), the rest sequentially, since where a member ends is known only once
    /// it's decoded.
    ///
    /// - Returns: The bytes of `input` the stream took (raw and zlib: bytes after it are left alone; gzip: all of
    ///   them, the input ending after a member).
    /// - Throws: As ``DeflateDecoder/decompressAll(_:into:)``: ``BytesError/invalidValue`` for a corrupt
    ///   stream, ``BytesError/insufficientData`` for a truncated one, ``BytesError/insufficientCapacity``
    ///   if `output` is too small, ``BytesError/checksumMismatch`` for a wrong checksum, ``BytesError/mismatch`` for a
    ///   wrong gzip length.
    public mutating func decompressAll(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        // Never stops without a flag.
        try decompressAll(input, into: &output, stopping: nil)!
    }

    /// Decompresses as ``decompressAll(_:into:)`` does, stopping early when `stop` is set (from any thread: an
    /// async call's cancellation handler). The lanes check it as they take each segment, and the call checks it
    /// between its steps: before the join, a sequential decode, or gzip's later members; a step, once started, runs to
    /// the end.
    ///
    /// - Returns: The bytes of `input` the stream took, or `nil` if `stop` was set (the output is incomplete: nothing
    ///   appended if the segments weren't joined, though the lanes may have copied segments into its free capacity).
    /// - Throws: As ``decompressAll(_:into:)``.
    package mutating func decompressAll(
        _ input: RawSpan, into output: inout OutputRawSpan, stopping stop: StopFlag?
    ) throws(BytesError) -> Int? {
        var consumed: Int?
        var stopped = false
        if let plan = plan(input) {
            // Unsafe: the output's free capacity lent to the workers, which copy accepted segments into it as they
            // finish. Safe: `concurrentPerform` returns before this closure does, and only the bytes the join
            // reports are counted (none if it throws, or for a sequential decode after it).
            _ = try unsafe output.withLentFreeCapacity { target throws(BytesError) -> Int in
                // Unsafe: the lanes' and segments' storage as pointers. Safe: `self` stays borrowed through this call.
                let (lanes, segments) = unsafe startSegments(plan, outputCount: target.buffer.count)
                let scheduler = scheduler, format = format
                // Unsafe: as `InflateScheduler.work` says. Safe: `concurrentPerform` returns only when every worker has.
                DispatchQueue.concurrentPerform(iterations: plan.workerCount) { w in
                    unsafe scheduler.work(w, input, points: plan.points, format: format, lanes: lanes, segments: segments, into: target, stop: stop)
                }
                if stop?.isStopped == true {
                    stopped = true
                    return 0
                }
                // Unsafe: the lent output, joined into. Safe: the workers are done, and the lending outlasts the call.
                guard let joined = try unsafe joinSegments(input, plan: plan, into: target) else { return 0 }
                consumed = joined.consumed
                return joined.produced
            }
        }
        if stopped { return nil }
        let streamEnd: Int
        if let consumed {
            streamEnd = consumed
        } else {
            if stop?.isStopped == true { return nil }
            streamEnd = try decompressSequentially(input, into: &output)
        }
        if membersFollow(input, after: streamEnd), stop?.isStopped == true { return nil }
        return try decompressMembers(input, after: streamEnd, into: &output)
    }

    // MARK: - The steps of a call (for the synchronous call above and `BytesCompressionAsync`'s task group)

    /// Where a stream's segments start and end, and how many workers decode them: a parallel decode's plan.
    package struct Plan: Sendable {
        let points: SplitPoints
        /// One per lane, at most one per segment.
        package let workerCount: Int
    }

    /// Starts a new stream at the start of `input`: reads its container's header and cuts it into segments, if it
    /// decodes in parallel: if there's a split point past the first window (if not, the scan from there found none).
    /// Every segment then decodes raw DEFLATE, segment 0 from the first block.
    ///
    /// - Returns: The plan, or `nil` to decode the stream sequentially (``decompressSequentially(_:into:)``): too
    ///   short for two segments, no split point, or a header that's bad, cut short, or reaches the first window's end
    ///   (the sequential decode throws the right error).
    package mutating func plan(_ input: RawSpan) -> Plan? {
        let segmentCount = min(segments.count, input.byteCount / Self.minimumSegment)
        guard segmentCount > 1, let blocks = try? lanes[laneCount].stream.readHeader(input) else {
            lastSplitCount = 1
            return nil
        }
        let points = SplitPoints(first: blocks, count: segmentCount, end: input.byteCount)
        guard blocks < points.target(1), SplitPoints.firstBlockStart(input, in: points.target(1)..<input.byteCount) != nil else {
            lastSplitCount = 1
            return nil
        }
        return Plan(points: points, workerCount: min(laneCount, segmentCount))
    }

    /// The plan's segment workers over lent input and output (the output's free capacity: segments are copied to its
    /// start as they're accepted), for a task group: run ``SegmentBatch/work(_:)`` once for each worker, then
    /// ``joinSegments(_:plan:into:)`` unless `stop` is set. The workers take no more segments once it is.
    ///
    /// Unsafe: the batch holds pointers to the decoder's lanes and segments. Safe if the decoder stays borrowed (its
    /// storage doesn't move) until every worker has returned, and the input and output stay lent.
    @unsafe
    package mutating func segmentBatch(_ plan: Plan, input: LentBytes, output: LentMutableBytes, stop: StopFlag) -> SegmentBatch {
        let (lanes, segments) = unsafe startSegments(plan, outputCount: output.buffer.count)
        let scheduler = scheduler, format = format, points = plan.points
        return SegmentBatch(workerCount: plan.workerCount) { w in
            unsafe scheduler.work(w, input.span, points: points, format: format, lanes: lanes, segments: segments, into: output, stop: stop)
        }
    }

    /// After the workers: the segments joined into `output`'s start, after those the workers delivered (failed
    /// regions decoded again in place), and the container's trailer checked.
    ///
    /// A call that can stop checks its flag first: once started, the join decodes every region the workers didn't
    /// accept again, in place (a stopped batch's skipped segments included).
    ///
    /// - Returns: The input the stream took and the output it produced; `nil` if segment 0 failed (decode the stream
    ///   sequentially instead, which throws the stream's own error).
    /// - Throws: As ``decompressAll(_:into:)``.
    package mutating func joinSegments(
        _ input: RawSpan, plan: Plan, into output: LentMutableBytes
    ) throws(BytesError) -> (consumed: Int, produced: Int)? {
        lastSplitCount = 0
        for j in 0..<plan.points.count where segments[j].exists {
            lastSplitCount &+= 1
        }
        let delivered = scheduler.delivery.withLock { $0 }
        // Unsafe: a span over the lent output. Safe: the workers are done; it ends with this call.
        var span = unsafe MutableRawSpan(_unsafeBytes: output.buffer)
        guard let joined = try join(input, points: plan.points, delivered: delivered, into: &span) else { return nil }
        lastSegmentCount = joined.accepted
        lastRepairCount = joined.repairs
        return (joined.consumed, joined.produced)
    }

    /// Decodes the stream at the start of `input` sequentially, into `output`: when there's no plan, or segment 0
    /// failed. For gzip, every member.
    ///
    /// - Returns: The bytes of `input` the stream took.
    /// - Throws: As ``DeflateDecoder/decompressAll(_:into:)``.
    package mutating func decompressSequentially(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        lastSegmentCount = 1
        lastRepairCount = 0
        return try sequential.decompressAll(input, into: &output)
    }

    /// After the first stream: gzip's members after the first, sequentially, into `output`. Where a member ends is
    /// known only once it's decoded, so a parallel decode of each would split (and decode) the whole rest of the
    /// input again, member after member.
    ///
    /// - Parameter consumed: Where the first stream ended in `input`.
    /// - Returns: The bytes of `input` the stream took, all of its members.
    /// - Throws: As ``DeflateDecoder/decompressAll(_:into:)``.
    package mutating func decompressMembers(
        _ input: RawSpan, after consumed: Int, into output: inout OutputRawSpan
    ) throws(BytesError) -> Int {
        guard membersFollow(input, after: consumed) else { return consumed }
        let rest = input.extracting(consumed...)
        if rest.load(fromByteOffset: 0, as: UInt8.self) == 0 {
            try InflateStream.checkPadding(rest)
            return input.byteCount
        }
        return try consumed &+ sequential.decompressAll(input.extracting(consumed...), into: &output)
    }

    /// Whether ``decompressMembers(_:after:into:)`` has members to decode after `consumed`: a call that can stop checks
    /// its flag before them only then.
    package func membersFollow(_ input: RawSpan, after consumed: Int) -> Bool {
        format == .gzip && consumed < input.byteCount
    }

    // MARK: - Engine

    /// Prepares the segments and the scheduler for a call: no segment decoded, the budget the output's room.
    ///
    /// Unsafe: returns pointers to the lanes' and segments' storage. Safe while the decoder is borrowed by the call
    /// (their storage keeps its size after initialization).
    @unsafe
    private mutating func startSegments(_ plan: Plan, outputCount: Int) -> (UnsafeLanes<InflateLane>, UnsafeLanes<InflateSegment>) {
        let lanes = unsafe laneBuffer()
        let segments = unsafe segmentBuffer()
        for j in 0..<plan.points.count {
            // Unsafe: writes the segments. Safe: no worker is running.
            unsafe segments.buffer[j].isDecoded = false
        }
        scheduler.start(budget: outputCount, checksum: format.initialChecksum)
        return unsafe (lanes, segments)
    }

    /// Joins the segments into `output` in stream order, after those the workers delivered: each segment whose
    /// start is proven and that ended between blocks at a split (or with the final block) is copied; a failed
    /// one's region is decoded again sequentially, straight into `output` after the bytes joined so far (its
    /// real history), until that decode is between blocks at a later split. Then checks the container's trailer.
    ///
    /// - Returns: The input consumed, the output produced, the segments accepted, and the regions decoded
    ///   again; or `nil` if segment 0 failed (decode sequentially instead, which throws the stream's own error).
    /// - Throws: ``BytesError/insufficientCapacity`` if `output` is too small, ``BytesError/checksumMismatch`` or
    ///   ``BytesError/mismatch`` for a trailer that doesn't match (its checksum, gzip's length),
    ///   ``BytesError/insufficientData`` for a missing one; a region decoded again
    ///   throws as ``DeflateDecoder/decompressAll(_:into:)`` would at that point of the stream.
    private mutating func join(
        _ input: RawSpan, points: SplitPoints, delivered: InflateDelivery, into span: inout MutableRawSpan
    ) throws(BytesError) -> (consumed: Int, produced: Int, accepted: Int, repairs: Int)? {
        if case .failed = segments[0].outcome { return nil }
        let format = format
        var total = delivered.produced
        var checksum = delivered.checksum
        var accepted = delivered.accepted
        var repairs = 0
        var j = delivered.next
        // Where the trailer starts, once the final block is joined.
        var trailer = delivered.trailer
        if trailer < 0 {
            while true {
                let start = total
                let outcome: SegmentOutcome
                let segmentChecksum: UInt32
                if case .failed = segments[j].outcome {
                    // Segment `j`'s start is proven; its from-scratch decode failed. Decode its region again,
                    // after the true history. (The repairs use lane 0's stream, raw DEFLATE: the workers are done.)
                    (total, outcome) = try Self.repair(
                        input, segment: j, from: segments[j].start, points: points, stream: &lanes[0].stream, into: &span, at: total
                    )
                    segmentChecksum = format.checksum(span.bytes.extracting(start..<total))
                    repairs &+= 1
                } else {
                    let length = segments[j].produced
                    guard length <= span.byteCount &- total else { throw .insufficientCapacity }
                    segments[j].copy(into: &span, at: total)
                    total &+= length
                    outcome = segments[j].outcome
                    segmentChecksum = segments[j].checksum
                    accepted &+= 1
                }
                checksum = format.combine(checksum, segmentChecksum, secondLength: total &- start)
                switch outcome {
                case let .boundary(next):
                    j = next
                    continue
                case let .finished(end):
                    trailer = end
                case .failed:
                    preconditionFailure("Joined a failed segment")
                }
                break
            }
        }
        // The last segment was decoded as raw DEFLATE: the trailer follows its final block.
        var reader = try AlignedBytesReader(input, atByteOffset: trailer)
        let bytes = try reader.read(byteCount: format.trailerSize)
        try format.checkTrailer(bytes, checksum: checksum, length: UInt32(truncatingIfNeeded: total))
        return (reader.byteOffset, total, max(accepted, 1), repairs)
    }

    /// Decodes sequentially from segment `j`'s start, `start`, a proven block boundary, into `output` at `offset`
    /// (the bytes before it the stream's real output), until the decode is between blocks exactly at a later
    /// split or the stream ends.
    ///
    /// - Returns: The output's new end, and where the decode stopped: `.boundary(k)` at split `k`, or
    ///   `.finished` with the trailer's offset.
    /// - Throws: ``BytesError/insufficientCapacity`` if `output` fills, ``BytesError/insufficientData`` if the
    ///   input ends inside the stream; corrupt data as ``DeflateDecoder``.
    static func repair(
        _ input: RawSpan, segment j: Int, from start: Int, points: SplitPoints, stream: inout InflateStream,
        into output: inout MutableRawSpan, at offset: Int
    ) throws(BytesError) -> (end: Int, outcome: SegmentOutcome) {
        stream.reset()
        var position = start &<< 3
        var end = offset
        var (k, stop) = points.split(after: j, input)
        while true {
            let result = try stream.run(input.extracting(0..<stop), from: position, into: &output, at: end)
            position = result.position
            end = result.end
            switch result.stop {
            case .outputFull:
                throw .insufficientCapacity
            case .finished:
                return (end, .finished((position &+ 7) &>> 3))
            case .needsInput:
                guard k < points.count else { throw .insufficientData }
                if position == stop &<< 3 && stream.isBetweenBlocks { return (end, .boundary(k)) }
                (k, stop) = points.split(after: k, input)
            }
        }
    }

    /// The bytes the segments' buffers hold now: what a decode left allocated (tests check it stays near the output's
    /// room).
    package var segmentBufferBytes: Int {
        var total = 0
        for j in 0..<segments.count {
            total &+= segments[j].buffer.count
        }
        return total
    }

    private mutating func laneBuffer() -> UnsafeLanes<InflateLane> {
        var span = lanes.mutableSpan
        // Unsafe: the lanes' storage as a pointer that outlives the closure. Safe: `lanes` never changes size
        // after initialization, and callers use the pointer only within the method that took it.
        return span.withUnsafeMutableBufferPointer { unsafe UnsafeLanes(buffer: $0) }
    }

    private mutating func segmentBuffer() -> UnsafeLanes<InflateSegment> {
        var span = segments.mutableSpan
        // Unsafe and safe as `laneBuffer()`.
        return span.withUnsafeMutableBufferPointer { unsafe UnsafeLanes(buffer: $0) }
    }
}

/// Where a parallel decode's segments start: segment 0 where the first block does, segment *j* just after the
/// first `00 00 FF FF` in its window, `target(j) ..< target(j + 1)`, that can start a block (``canStartBlock``),
/// if there is one; then the input's end, as split `count`. A window without one has no segment: the one before
/// runs on to the next split.
///
/// Each split depends only on its own window, so the worker that takes a segment finds its start and end itself,
/// in parallel with the others, instead of one thread scanning for all of them before any starts (0.23 ms of a
/// 3.8 ms decode, Silesia's mozilla on 32 lanes).
struct SplitPoints {
    /// Where the first block starts, after the container's header.
    let first: Int
    /// How many windows: the most segments.
    let count: Int
    /// The input's size.
    let end: Int

    /// The start of segment `j`'s window: evenly spread.
    @inline(__always)
    func target(_ j: Int) -> Int { j &* end / count }

    /// Segment `j`'s start, or `nil` if its window has no split point.
    func split(_ j: Int, _ input: RawSpan) -> Int? {
        if j == 0 { return first }
        if j >= count { return end }
        return Self.firstBlockStart(input, in: target(j)..<target(j &+ 1))
    }

    /// The first split point after split `j`: its index (`count` for the input's end) and offset.
    func split(after j: Int, _ input: RawSpan) -> (index: Int, offset: Int) {
        var k = j &+ 1
        while true {
            if let offset = split(k, input) { return (k, offset) }
            k &+= 1
        }
    }

    /// The offset just after the first `00 00 FF FF` starting in `range` that a block can start after (and that
    /// isn't the input's end), or `nil`.
    static func firstBlockStart(_ input: RawSpan, in range: Range<Int>) -> Int? {
        let window = input.extracting(0..<min(range.upperBound &+ 3, input.byteCount))
        var position = range.lowerBound
        while true {
            // A sync flush's empty stored block: `00 00 FF FF`.
            guard let marker = window.firstByteOffset(of: [0x00, 0x00, 0xFF, 0xFF] as Byte4, from: position) else { return nil }
            let start = marker &+ 4
            guard start < input.byteCount else { return nil }
            // Most `00 00 FF FF`s inside blocks are followed by bits no block header can start with.
            if canStartBlock(input, at: start) { return start }
            position = marker &+ 1
        }
    }

    /// Whether the bytes at `offset` can begin a block, by what every valid header obeys: not the reserved
    /// type; for a stored block, a length and its complement; for a dynamic one, at most 286 literal/length
    /// and 30 distance codes. Rejects about half of the false `00 00 FF FF`s inside blocks (in Silesia's
    /// mozilla at level 1, the one splits landed on), and no real block.
    static func canStartBlock(_ input: RawSpan, at offset: Int) -> Bool {
        // Too near the end to tell: the decode will.
        guard var reader = try? AlignedBytesReader(input, atByteOffset: offset),
              let bytes = try? reader.read(Byte5.self, .littleEndian) else { return true }
        switch (bytes &>> 1) & 3 {
        case 0: // Stored: LEN, then NLEN, from the next byte.
            return (bytes &>> 8) & 0xFFFF == ~(bytes &>> 24) & 0xFFFF
        case 2: // Dynamic: HLIT (5 bits) + 257, then HDIST (5 bits) + 1.
            return (bytes &>> 3) & 0x1F <= 29 && (bytes &>> 8) & 0x1F <= 29
        case 3:
            return false
        default:
            return true
        }
    }
}

/// How a segment's decoding ended.
enum SegmentOutcome: Equatable {
    /// Between blocks exactly at split *k* (the segment's own end, or a later split when the ones between
    /// weren't block boundaries): proven if the segment's start was.
    case boundary(Int)
    /// With the stream's final block, at this byte offset (the trailer's start, for a raw lane).
    case finished(Int)
    /// Otherwise: a match reaching before the segment, an invalid block, or the input's end inside a block.
    case failed
}

/// The segments a parallel decode has accepted so far, in stream order: each decoded from a proven start, given its
/// place in the output, and counted in the checksum, as is every one before it, so the join starts after them.
///
/// Accepting is in order and under the lock; copying isn't. A segment's place is the sum of the sizes of those
/// accepted before it, known as it's accepted, so the worker that accepts it copies it outside the lock while other
/// workers accept and copy the segments after it into their own places: the copies run at once, to disjoint ranges.
/// (One copier at a time left the segments decoded last waiting for it after every decode was done: 90 µs of a
/// 1.05 ms call at 24 lanes.) The output is read only by the join, after every worker, and so every copy, is done.
struct InflateDelivery {
    /// The next segment to accept: its start is proven.
    var next = 0
    /// Output bytes accepted (copied once every worker is done).
    var produced = 0
    /// The accepted bytes' container checksum.
    var checksum: UInt32
    /// Segments accepted.
    var accepted = 0
    /// Where the trailer starts, once the segment with the final block is accepted; -1 before.
    var trailer = -1

    /// Accepts segments in order while the next one is decoded and fits, copying each to `target` at its place;
    /// stops at one that failed (the join decodes its region again) or doesn't fit (the join throws).
    ///
    /// Unsafe: segments and target are shared pointers. Safe: a segment is read only after its worker published it
    /// under the lock, and copied only by the worker that accepted it (once: `next` moves past it), into the range
    /// accepting it reserved, `offset..<offset + produced`, which is within the target (checked) and no other
    /// segment's (each starts where the one accepted before it ends).
    static func deliverReady(
        _ state: borrowing Mutex<InflateDelivery>, segments: UnsafeLanes<InflateSegment>, count segmentCount: Int,
        format: DeflateFormat, into target: LentMutableBytes, publishing published: Int? = nil
    ) {
        var published = published
        while true {
            let publishing = published
            published = nil
            let claimed: (segment: Int, offset: Int)? = state.withLock { state in
                // The worker's own segment, decoded, published in the critical section of its first claim (one lock for
                // what was two: R8, 2026-12-11).
                if let publishing { unsafe segments.buffer[publishing].isDecoded = true }
                let j = state.next
                guard state.trailer < 0, j < segmentCount, unsafe segments.buffer[j].isDecoded else { return nil }
                let length = unsafe segments.buffer[j].produced
                guard unsafe segments.buffer[j].outcome != .failed, unsafe length <= target.buffer.count &- state.produced else { return nil }
                let offset = state.produced
                state.produced &+= length
                state.accepted &+= 1
                state.checksum = unsafe format.combine(state.checksum, segments.buffer[j].checksum, shift: segments.buffer[j].shift, secondLength: length)
                switch unsafe segments.buffer[j].outcome {
                case let .boundary(k): state.next = k
                case let .finished(end): state.trailer = end
                case .failed: break
                }
                return (j, offset)
            }
            guard let claimed else { return }
            // Unsafe: a span over the lent target. Safe: this worker writes only the range it reserved (above).
            var span = unsafe MutableRawSpan(_unsafeBytes: target.buffer)
            unsafe segments.buffer[claimed.segment].copy(into: &span, at: claimed.offset)
        }
    }
}

/// What a parallel decode's segment workers share during a call, made once with the decoder (a class: the workers run
/// on other threads, and the async form's escaping closures capture it): the counter they take segments from, the
/// call's budget of decoded bytes, and what's been delivered.
@usableFromInline
final class InflateScheduler: Sendable {
    /// The next segment to take.
    let next = Atomic(0)
    /// The call's budget of decoded bytes: the output's room. Segments decode from guessed split points, so their
    /// buffers grew with whatever a segment decoded: 4 MB of flushed zeros into 16 MiB of output took 10 GB before the
    /// join found it didn't fit. A segment pays for what it decoded before each growth; once the budget is spent it
    /// stops, failed, and the join decodes its region again in place (into the output, which then fits or throws
    /// `insufficientCapacity` as a sequential decode would).
    let budget = Atomic(0)
    /// The segments delivered so far.
    let delivery = Mutex(InflateDelivery(checksum: 0))

    init() {}

    /// Prepares for a call: no segment taken or delivered, a budget of `budget` bytes.
    func start(budget: Int, checksum: UInt32) {
        next.store(0, ordering: .relaxed)
        self.budget.store(budget, ordering: .relaxed)
        delivery.withLock { $0 = InflateDelivery(checksum: checksum) }
    }

    /// Worker `w`'s loop: take the next segment not yet taken, decode it in lane `w`, publish it, and accept and copy
    /// to `target` every segment now ready in order (``InflateDelivery/deliverReady(_:segments:count:format:into:)``),
    /// one at a time, while other workers decode, or accept and copy the segments after. Stops when no segment is left,
    /// or once `stop` is set.
    ///
    /// Unsafe: lanes, segments, and the target shared between threads. Safe: lane `w` is only worker `w`'s; each
    /// segment is decoded by one worker (the counter hands each index out once), and read by others only after it's
    /// published under the lock; the target is written by the workers that accept segments, each segment's bytes in
    /// the range accepting it reserved; the caller runs every worker to its end before it reads the segments or the
    /// target.
    func work(
        _ w: Int, _ input: RawSpan, points: SplitPoints, format: DeflateFormat, lanes: UnsafeLanes<InflateLane>,
        segments: UnsafeLanes<InflateSegment>, into target: LentMutableBytes, stop: StopFlag?
    ) {
        while true {
            let j = next.wrappingAdd(1, ordering: .relaxed).oldValue
            guard j < points.count, stop?.isStopped != true else { break }
            unsafe segments.buffer[j].decode(input, segment: j, points: points, checksum: format, budget: budget, with: &lanes.buffer[w].stream)
            unsafe InflateDelivery.deliverReady(delivery, segments: segments, count: points.count, format: format, into: target, publishing: j)
        }
    }
}

/// One call's segment workers, ready to run over lent input and output (``ParallelDeflateDecoder/segmentBatch(_:input:output:stop:)``):
/// `BytesCompressionAsync` runs ``work(_:)`` once for each, as child tasks, then joins the segments. Each worker takes
/// the next segment as it finishes the last, so any number of threads can run them; the decoder must stay borrowed,
/// and the input and output lent, until the last worker returns.
package struct SegmentBatch: Sendable {
    /// The workers to run, one each.
    package let workerCount: Int
    let worker: @Sendable (Int) -> Void

    init(workerCount: Int, worker: @escaping @Sendable (Int) -> Void) {
        self.workerCount = workerCount
        self.worker = worker
    }

    /// Runs worker `index`, 0 through ``workerCount`` - 1: segments until none are left.
    package func work(_ index: Int) {
        worker(index)
    }
}

/// One lane of a parallel decoder: its decoder state, which decodes one segment after another.
///
/// `@usableFromInline`: clients inline the decoder's destructor, which references this type's metadata (see
/// `BrotliCommand`).
@usableFromInline
struct InflateLane: ~Copyable {
    var stream: InflateStream

    init(format: DeflateFormat) {
        stream = InflateStream(format: format)
    }
}

/// One segment of a parallel decode: its output buffer and how its decoding went.
///
/// `@usableFromInline` as ``InflateLane``.
@usableFromInline
struct InflateSegment: ~Copyable {
    var buffer: UniqueArray<UInt8>
    var produced = 0
    var outcome = SegmentOutcome.failed
    var checksum: UInt32 = 0
    /// Its length's checksum shift (`DeflateFormat.shift(forLength:)`), computed by its worker outside the delivery lock.
    var shift: UInt32 = 0
    /// Whether the segment's decode is done: set and read under a decode's delivery lock.
    var isDecoded = false
    /// Whether the segment's window had a split point, and where it is.
    var exists = false
    var start = 0

    /// The smallest buffer a segment starts with, or grows to.
    static var minimumCapacity: Int { 64 << 10 }

    init() {
        buffer = UniqueArray()
    }

    /// Decodes segment `j` with `stream` from nothing, if its window has a split point: from there until the
    /// decode is between blocks exactly at a later split (the next, unless that one was a false marker) or the
    /// stream ends, growing the buffer as needed; then checksums what it decoded in the container's way.
    mutating func decode(
        _ input: RawSpan, segment j: Int, points: SplitPoints, checksum format: DeflateFormat, budget: borrowing Atomic<Int>,
        with stream: inout InflateStream
    ) {
        produced = 0
        outcome = .failed
        guard let start = points.split(j, input) else {
            exists = false
            return
        }
        exists = true
        self.start = start
        stream.reset()
        // The split the decode runs to.
        var (k, end) = points.split(after: j, input)
        // A first guess at the output, from DEFLATE's typical ratios: allocated without copying while empty.
        let estimate = max(Self.minimumCapacity, (end &- start) &* 4)
        if buffer.count < estimate {
            buffer = Self.uninitialized(count: estimate)
        }
        var position = start &<< 3
        // What this decode has paid from the budget.
        var charged = 0
        while true {
            let result: (position: Int, end: Int, stop: InflateStream.Stop)
            do throws(BytesError) {
                var span = buffer.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                result = try stream.run(input.extracting(0..<end), from: position, into: &raw, at: produced)
            } catch {
                return
            }
            position = result.position
            produced = result.end
            switch result.stop {
            case .outputFull:
                // Pay for what was decoded since the last growth; with nothing left, stop (failed: repaired in place).
                let left = budget.subtract(produced &- charged, ordering: .relaxed).newValue
                charged = produced
                guard left > 0 else { return }
                grow(by: left)
                continue
            case .needsInput:
                guard k < points.count else { return } // The input ends inside the stream.
                if position == end &<< 3 && stream.isBetweenBlocks {
                    outcome = .boundary(k)
                } else {
                    // Inside a block at split `k`: its `00 00 FF FF` wasn't a sync flush. On to the next.
                    (k, end) = points.split(after: k, input)
                    continue
                }
            case .finished:
                outcome = .finished((position &+ 7) &>> 3)
            }
            break
        }
        checksum = format.checksum(buffer.span.bytes.extracting(0..<produced))
        shift = format.shift(forLength: produced)
    }

    /// Copies the segment's bytes into `output` at `offset`.
    func copy(into output: inout MutableRawSpan, at offset: Int) {
        output.copyBytes(from: buffer.span.bytes.extracting(0..<produced), toByteOffset: offset)
    }

    /// Doubles the buffer (by at most `limit` bytes: what's left of the budget), keeping what's decoded.
    private mutating func grow(by limit: Int) {
        let count = buffer.count &+ max(1, min(max(buffer.count, Self.minimumCapacity), limit))
        var bigger = Self.uninitialized(count: count)
        var target = bigger.mutableSpan
        target.copyBytes(from: buffer.span.bytes.extracting(0..<produced), toByteOffset: 0)
        buffer = bigger
    }

    /// A buffer of `count` bytes not zeroed first (zeroing a segment's buffer cost as much as writing it again; the
    /// pages are touched only as the decode writes them).
    ///
    /// Read only where written: the decode writes from offset `produced` on, and its matches reach back only into what
    /// it wrote (none reaches before the segment's start: the decode fails there); copies, the checksum, and ``grow(by:)``
    /// read `0..<produced`.
    static func uninitialized(count: Int) -> UniqueArray<UInt8> {
        UniqueArray(capacity: count) { output in
            // Unsafe: counts the capacity as initialized without writing it. Safe: `UInt8` has no invalid values and
            // needs no initialization beyond its bytes, the buffer holds `count` (its capacity), and no byte is read
            // before the decode writes it (above).
            unsafe output.withUnsafeMutableBufferPointer { buffer, initializedCount in
                precondition(buffer.count >= count, "a buffer smaller than its capacity")
                initializedCount = count
            }
        }
    }
}
