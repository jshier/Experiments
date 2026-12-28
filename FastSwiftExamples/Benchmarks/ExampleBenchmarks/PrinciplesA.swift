import Benchmark
import Examples

// Benchmarks for the principles slides' examples (principles 1 to 5). Names start "Principle N, ".

/// The loops of principle 4. They live here, in a module of their own, because the point is what a client of a
/// library can do with the library's reader: call it, or see through it.
@inline(never)
func sumRecordsPlain(_ bytes: [UInt8]) -> Int {
    var reader = PlainReader(ArraySource(bytes))
    var total = 0
    while let id = reader.readUInt32(), let field = reader.readField() {
        total &+= Int(id) &+ field.count
    }
    return total
}

@inline(never)
func sumRecordsInlinable(_ bytes: [UInt8]) -> Int {
    var reader = InlinableReader(ArraySource(bytes))
    var total = 0
    while let id = reader.readUInt32(), let field = reader.readField() {
        total &+= Int(id) &+ field.count
    }
    return total
}

struct Directory { var bytes: [UInt8]; var count: Int }

func registerPrinciplesA() {
    func configuration(scale: BenchmarkScalingFactor = .kilo, iterations: Int = 1000) -> Benchmark.Configuration {
        .init(
            metrics: [.wallClock, .cpuTotal, .instructions, .cycles, .mallocCountTotal, .throughput], warmupIterations: 3,
            scalingFactor: scale, maxDuration: .seconds(1), maxIterations: iterations
        )
    }

    // MARK: Principle 1. One iteration: the Content-Length of a 747-byte request head (the 8th header).

    let head = Lazy { Array(sampleRequestHead.utf8) }
    register("Principle 1, Content-Length: String, lowercased", configuration(), head,
             check: { _, length in length == 348 }) { contentLengthString($0) }
    register("Principle 1, Content-Length: bytes, case folded", configuration(), head,
             check: { _, length in length == 348 }) { contentLengthBytes($0.span) }

    // MARK: Principle 2. One iteration: parse 1,000 central directory entries and total the .swift sizes.

    let directory = Lazy { Directory(bytes: makeCentralDirectory(count: 1000), count: 1000) }
    let expectedSize = Lazy { swiftSizeCopied(entriesCopied(directory.value.bytes, count: 1000)) }
    register("Principle 2, 1,000 ZIP entries: names and fields copied out", configuration(scale: .one, iterations: 500),
             directory, check: { _, total in total == expectedSize.value && total > 0 }) {
        swiftSizeCopied(entriesCopied($0.bytes, count: $0.count))
    }
    register("Principle 2, 1,000 ZIP entries: ranges into the directory", configuration(scale: .one, iterations: 500),
             directory, check: { _, total in total == expectedSize.value }) {
        swiftSizeRanges(entriesRanges($0.bytes.span, count: $0.count), in: $0.bytes.span)
    }

    // MARK: Principle 3. One iteration: decode 100 blocks.

    let blocks = Lazy { makeHuffmanBlocks(count: 100) }
    let expectedBlocks = Lazy { decodeBlocksReusing(blocks.value) }
    register("Principle 3, 100 Huffman blocks: tables made per block", configuration(scale: .one, iterations: 1000), blocks,
             check: { _, sum in sum == expectedBlocks.value && sum != 0 }) { decodeBlocksAllocating($0) }
    register("Principle 3, 100 Huffman blocks: tables made once", configuration(scale: .one, iterations: 1000), blocks,
             check: { _, sum in sum == expectedBlocks.value }) { decodeBlocksReusing($0) }

    // MARK: Principle 4. One iteration: read 10,000 records (id, then a length-prefixed field).

    let records = Lazy { makeRecords(count: 10_000) }
    let expectedRecords = Lazy { recordsTotal(records.value) }
    register("Principle 4, 10,000 records: generic reader, not inlined", configuration(scale: .one, iterations: 500), records,
             check: { _, total in total == expectedRecords.value }) { sumRecordsPlain($0) }
    register("Principle 4, 10,000 records: inlinable reader, specialized", configuration(scale: .one, iterations: 500), records,
             check: { _, total in total == expectedRecords.value }) { sumRecordsInlinable($0) }

    // MARK: Principle 5. One iteration: sum every 5-bit field of 100,000 bytes.

    let input = Lazy { (0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) } }
    let expectedFields = Lazy { let bytes = input.value; return sumFieldsValues(bytes.span) }
    register("Principle 5, 160,000 bit fields: refill borrows the reader", configuration(scale: .one, iterations: 500), input,
             check: { _, total in total == expectedFields.value && total != 0 }) { sumFieldsBorrowing($0.span) }
    register("Principle 5, 160,000 bit fields: refill takes values", configuration(scale: .one, iterations: 500), input,
             check: { _, total in total == expectedFields.value }) { sumFieldsValues($0.span) }
}
