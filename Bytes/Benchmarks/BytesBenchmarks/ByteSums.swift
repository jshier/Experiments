import Benchmark
import Bytes
import BytesTestSupport

/// Bytes with an escape every 23: the short literals between BinHex's or Compact Pro's markers.
private let escaped = Lazy { (0..<(1 << 16)).map { $0 % 23 == 22 ? 0x90 : UInt8(truncatingIfNeeded: $0 & 0x7F) } }
private let megabyte = Lazy { SampleBytes.random(1 << 20 | 37) }

/// Copies what's between the escapes, dropping them.
@inline(never)
private func copyBetweenEscapes(_ bytes: [UInt8]) -> Int {
    withUnsafeTemporaryAllocation(byteCount: 64, alignment: 16) { room in
        var rest = bytes.span.bytes
        var total = 0
        while !rest.isEmpty {
            // Unsafe: the temporary room as an output span. Safe: its own, and dropped before the next pass.
            var output = unsafe OutputRawSpan(buffer: room, initializedCount: 0)
            let copied = output.append(copying: rest, upTo: 0x90)
            total &+= copied
            rest = rest.extracting(droppingFirst: min(copied &+ 1, rest.byteCount))
        }
        return total
    }
}

/// Byte sums (TNEF's checksums), and copying up to an escape.
func registerByteSumBenchmarks() {
    register("Byte sum: 1 MB", megabyte) { $0.span.bytes.byteSum() }
    register("Byte sum: 100 bytes", megabyte) { $0.span.bytes.extracting(first: 100).byteSum() }
    register("Copy up to an escape: 64 KB, one in 23", escaped) { copyBetweenEscapes($0) }
}
