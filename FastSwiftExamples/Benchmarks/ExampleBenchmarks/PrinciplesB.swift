import Benchmark
import Examples

// Benchmarks for the principles slides' examples (principles 6 to 10). Names start "Principle N, ".
// One iteration is one pass over the fixture; each row's setup checks the answer once.
func registerPrinciplesB() {
    let metrics: [BenchmarkMetric] = [.wallClock, .cpuTotal, .instructions, .cycles, .mallocCountTotal, .throughput]
    func configuration(iterations: Int = 500) -> Benchmark.Configuration {
        .init(metrics: metrics, warmupIterations: 3, scalingFactor: .one, maxDuration: .seconds(1), maxIterations: iterations)
    }

    // MARK: Principle 6: a check per field, or one for the record. One iteration: 2,000 headers.

    let directory = Lazy { makeHeaderDirectory(count: 2000) }
    let expectedHeaders = Lazy { () -> Int in let bytes = directory.value; return sumHeadersFieldByField(bytes.span) }
    register("Principle 6, 2,000 ZIP headers: a check per field", configuration(), directory,
             check: { _, total in total == expectedHeaders.value && total > 0 }) { sumHeadersFieldByField($0.span) }
    register("Principle 6, 2,000 ZIP headers: one check per record", configuration(), directory,
             check: { _, total in total == expectedHeaders.value && total > 0 }) { sumHeadersAsRecord($0.span) }

    // MARK: Principle 7: a branch per byte or arithmetic. One iteration: 64 KiB of Latin-1.

    let mixed = Lazy { makeLatin1Text(count: 1 << 16) }
    let expectedUTF8 = Lazy { () -> [UInt8] in let bytes = mixed.value; return latin1ToUTF8Arithmetic(bytes.span) }
    register("Principle 7, 64 KiB of Latin-1, half non-ASCII: branches", configuration(), mixed,
             check: { _, output in output == expectedUTF8.value }) { latin1ToUTF8Branches($0.span) }
    register("Principle 7, 64 KiB of Latin-1, half non-ASCII: arithmetic", configuration(), mixed,
             check: { _, output in output == expectedUTF8.value }) { latin1ToUTF8Arithmetic($0.span) }
    let plain = Lazy { makeASCIIText(count: 1 << 16) }
    let expectedPlain = Lazy { () -> [UInt8] in let bytes = plain.value; return latin1ToUTF8Arithmetic(bytes.span) }
    register("Principle 7, 64 KiB of Latin-1, all ASCII: branches", configuration(), plain,
             check: { _, output in output == expectedPlain.value }) { latin1ToUTF8Branches($0.span) }
    register("Principle 7, 64 KiB of Latin-1, all ASCII: arithmetic", configuration(), plain,
             check: { _, output in output == expectedPlain.value }) { latin1ToUTF8Arithmetic($0.span) }

    // MARK: Principle 8: an early exit or an accumulator. One iteration: 64 KiB of ASCII.

    let ascii = Lazy { [UInt8](repeating: 0x61, count: 1 << 16) }
    register("Principle 8, 64 KiB ASCII check: early exit", configuration(), ascii,
             check: { _, valid in valid }) { isASCIIEarlyExit($0.span) }
    register("Principle 8, 64 KiB ASCII check: accumulate", configuration(), ascii,
             check: { _, valid in valid }) { isASCIIAccumulating($0.span) }

    // MARK: Principle 9: a table or the instruction. One iteration: the CRC-32 of 1 MiB.

    let data = Lazy { (0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) } }
    let expectedCRC = Lazy { () -> UInt32 in let bytes = data.value; return crc32ByTable(bytes.span) }
    register("Principle 9, CRC-32 of 1 MiB: table", configuration(), data,
             check: { _, crc in crc == expectedCRC.value }) { crc32ByTable($0.span) }
    register("Principle 9, CRC-32 of 1 MiB: crc32x", configuration(), data,
             check: { _, crc in crc == expectedCRC.value }) { crc32ByInstruction($0.span) }

    // MARK: Principle 10: one chain or four. One iteration: the OR of 64 KiB.

    register("Principle 10, OR of 64 KiB: one accumulator", configuration(), ascii,
             check: { _, bits in bits == 0x61 }) { orOneAccumulator($0.span) }
    register("Principle 10, OR of 64 KiB: four blocks, one accumulator", configuration(), ascii,
             check: { _, bits in bits == 0x61 }) { orFourBlocksOneAccumulator($0.span) }
    register("Principle 10, OR of 64 KiB: four accumulators", configuration(), ascii,
             check: { _, bits in bits == 0x61 }) { orFourAccumulators($0.span) }
}
