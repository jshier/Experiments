import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Synchronization
import Testing

/// Streams of files decoded by a worker and written by others, files anywhere in the stream.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct SolidStreamTableTests {
    enum Failure: Error, Equatable { case broken, stopped }
    typealias Table = SolidStreamTable<Failure>

    /// Byte `offset` of the test stream.
    static func byte(_ offset: Int) -> UInt8 { UInt8(truncatingIfNeeded: offset &* 31 ^ offset >> 7) }

    struct Outcome {
        /// Per file: its bytes, or why it failed.
        var files: [Result<[UInt8], Failure>?]
        /// Bytes decoded, over all passes.
        var decoded = 0
    }

    /// Decodes and writes `files` with `writers` writers taking them in the tables' order, as an extraction does.
    ///
    /// - Parameters:
    ///   - breaksAt: Where every pass's stream breaks.
    ///   - skipping: Files released unwritten.
    static func run(
        _ files: [Range<Int>], chunkSize: Int = 64, capacity: Int = 4, writers: Int = 2, breaksAt: Int = .max, skipping: Set<Int> = []
    ) async -> Outcome {
        let reservation = max(2, min(capacity, Table.maximumLiveChunks))
        let (passes, excess) = Table.passes(of: files, chunkSize: chunkSize, reservation: reservation)
        #expect(excess.isEmpty)
        let pool = AsyncSegmentBufferPool(segments: passes.count, bufferSize: chunkSize, capacity: capacity, maximumReservation: reservation)
        let budget = AsyncOrderedByteBudget(capacity: 100)
        let tables = passes.enumerated().map { index, pass in Table(segment: index, files: pass.map { files[$0] }, pool: pool) }
        // In the tables' order: (table, its file, the file).
        let queue = passes.enumerated().flatMap { table, pass in pass.enumerated().map { (table: table, place: $0, file: $1) } }
        let outcome = Mutex(Outcome(files: files.map { $0.isEmpty ? .success([]) : nil }))
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await forEachClaimed(tables.count, workers: 2, state: {}) { index, _ in
                    let position = Mutex(0)
                    await tables[index].decode(within: budget, bytes: 60, stopped: .stopped) { output throws(Failure) in
                        try position.withLock { position throws(Failure) in
                            while output.freeCapacity > 0 {
                                if position >= breaksAt { throw .broken }
                                output.append(byte(position), as: UInt8.self)
                                position += 1
                                outcome.withLock { $0.decoded += 1 }
                            }
                        }
                    }
                }
            }
            let next = Atomic(0)
            for _ in 0..<writers {
                group.addTask {
                    while true {
                        let item = next.wrappingAdd(1, ordering: .relaxed).oldValue
                        guard item < queue.count else { return }
                        let (index, place, file) = queue[item], table = tables[index]
                        defer { table.releaseAll(place) }
                        if skipping.contains(file) { continue }
                        var bytes: [UInt8] = [], failure: Failure?
                        for chunk in table.chunk(containing: files[file].lowerBound)...table.chunk(containing: files[file].upperBound - 1) {
                            switch await table.wait(for: chunk, file: place) {
                            case let .buffer(buffer):
                                bytes += [UInt8](copying: table.bytes(of: place, in: chunk, buffer))
                                table.release(place, through: chunk)
                            case let .failed(error): failure = error
                            }
                            if failure != nil { break }
                        }
                        outcome.withLock { $0.files[file] = failure.map { .failure($0) } ?? .success(bytes) }
                    }
                }
            }
        }
        return outcome.withLock { $0 }
    }

    static func check(_ files: [Range<Int>], chunkSize: Int = 64, capacity: Int = 4, writers: Int = 2, breaksAt: Int = .max) async {
        let outcome = await run(files, chunkSize: chunkSize, capacity: capacity, writers: writers, breaksAt: breaksAt)
        for (file, range) in files.enumerated() {
            let expected: Result<[UInt8], Failure> = range.upperBound <= breaksAt || range.isEmpty ? .success(range.map(byte)) : .failure(.broken)
            #expect(outcome.files[file] == expected, "file \(file), \(range)")
        }
    }

    static let arrangements: [[Range<Int>]] = [
        [0..<1000], [0..<10, 10..<20, 20..<500, 500..<500, 500..<501, 501..<1000],
        [0..<10, 700..<710], // A gap.
        [500..<1000, 0..<500], // Listed out of order.
        [0..<300, 0..<300], [0..<600, 200..<800, 400..<1000], // Over one another, further than a pool of 2 reaches.
        [0..<50, 10..<20, 20..<60, 0..<100], [0..<1000, 999..<1000, 0..<1], [100..<100], [],
    ]

    @Test(arguments: arrangements) func arrangement(_ files: [Range<Int>]) async {
        for capacity in [2, 3, 16] {
            for writers in [1, 2, 5] {
                await Self.check(files, capacity: capacity, writers: writers)
            }
        }
    }

    /// Files that end before the break are whole, in the chunk it's in too.
    @Test func breaks() async {
        for at in [0, 1, 63, 64, 65, 499, 500, 501, 999, 1000] {
            await Self.check([0..<10, 10..<20, 20..<500, 500..<501, 501..<1000], breaksAt: at)
            await Self.check([0..<600, 200..<800, 400..<1000], capacity: 2, writers: 1, breaksAt: at)
        }
    }

    /// Files nobody writes hold nothing back, and a stream isn't decoded past the last file anyone wants.
    @Test func skipped() async {
        let files = (0..<20).map { ($0 * 100)..<($0 * 100 + 100) }
        let outcome = await Self.run(files, capacity: 2, writers: 1, skipping: Set(files.indices).subtracting([3]))
        #expect(outcome.files[3] == .success(files[3].map(Self.byte)))
        #expect(outcome.files.count { $0 != nil } == 1)
    }

    /// A closed pool or budget fails every waiting file.
    @Test func stopped() async {
        let pool = AsyncSegmentBufferPool(segments: 1, bufferSize: 64, capacity: 2, maximumReservation: 2)
        let budget = AsyncOrderedByteBudget(capacity: 1)
        let table = Table(segment: 0, files: [0..<100, 100..<1000], pool: pool)
        budget.close()
        async let waited = table.wait(for: 0, file: 0)
        await table.decode(within: budget, bytes: 1, stopped: .stopped) { _ throws(Failure) in Issue.record("Decoded") }
        guard case .failed(.stopped) = await waited else { return #expect(Bool(false), "Not failed") }
    }

    @Test func passes() {
        func passes(_ files: [Range<Int>], _ maximum: Int = 16) -> ([[Int]], [Int]) {
            let result = Table.passes(of: files, chunkSize: 10, reservation: 3, maximumPasses: maximum)
            return (result.passes, result.excess)
        }
        #expect(passes([]) == ([], []))
        #expect(passes([5..<5, 0..<9]) == ([[1]], []))
        #expect(passes([50..<90, 0..<50]) == ([[1, 0]], []))
        // Three chunks between them: together. Four: apart.
        #expect(passes([0..<25, 5..<30]) == ([[0, 1]], []))
        #expect(passes([0..<25, 5..<31]) == ([[0], [1]], []))
        #expect(passes([0..<100, 0..<100, 0..<100], 2) == ([[0], [1]], [2]))
        // A large file under many small ones: they share the second pass.
        #expect(passes([0..<1000] + (0..<50).map { ($0 * 20)..<($0 * 20 + 5) }) == ([[0], Array(1...50)], []))
    }

    @Test func random() async {
        var random = SplitMix64(seed: 11)
        for _ in 0..<40 {
            let files = (0..<(1 + Int(random.next() % 12))).map { _ in
                let start = Int(random.next() % 900)
                return start..<(start + Int(random.next() % (random.next() % 3 == 0 ? 600 : 40)))
            }
            await Self.check(
                files, capacity: 2 + Int(random.next() % 4), writers: 1 + Int(random.next() % 3),
                breaksAt: random.next() % 3 == 0 ? Int(random.next() % 1000) : .max
            )
        }
    }
}
