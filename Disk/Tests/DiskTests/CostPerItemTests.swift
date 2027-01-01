#if canImport(Darwin) && DEBUG
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Testing

/// Decisions about cost that nothing else shows, each said once, here, and loosely: how much an item of some kind may cost, never how many
/// calls Disk makes for it or which. (Times, allocations, and exact counts are the benchmarks' and their thresholds.)
@Suite(.diskLifetimes) struct CostPerItemTests {
    /// The calls an extraction makes.
    private static func calls(_ body: () async throws -> Void) async throws -> Int {
        // Counts them, and cancels at none.
        let faults = SyscallFaults(cancelAtCall: .max)
        try await faults.run(body)
        return faults.callCount
    }

    /// A hole in a file costs about a call, or none: twice as many holes, no more than a call and a quarter for each.
    @Test func aHoleCostsACall() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var calls: [Int] = []
        for count in [128, 256] {
            let layout = SparseFileTests.Layout(name: "", regions: (0..<count).map { ($0 * 65_536 + 16_384)..<($0 * 65_536 + 20_480) }, size: count * 65_536)
            let source = ArraySource([], pieces: SparseFileTests.pieces(layout, 4 << 20))
            let destination = try Destination(directory.filePath("\(count)"))
            defer { destination.close() }
            try await calls.append(Self.calls {
                _ = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                    _ = try await SparseFileTests.plan(layout, "sparse", &planner, source)
                }
            })
        }
        #expect(calls[1] - calls[0] <= 128 * 5 / 4, "\(calls)")
    }

    /// Extended attributes given with their files cost less than those added to them afterwards: no file is opened again for them.
    @Test(.needs(.extendedAttributes)) func attributesKnownInTimeCostNoSecondOpen() async throws {
        let count = 40
        let files = (0..<count).map { WriterAttributeTests.File(path: "f\($0)", contents: 0, blob: WriterAttributeTests.blobs[1]) }
        var calls: [WriterAttributeTests.Way: Int] = [:]
        for way in WriterAttributeTests.Way.allCases {
            calls[way] = try await Self.calls { try await WriterAttributeTests.run(files, contents: [[1, 2, 3]], way) }
        }
        #expect(calls[.afterwards]! - calls[.withFile]! >= count, "\(calls)")
    }
}
#endif
