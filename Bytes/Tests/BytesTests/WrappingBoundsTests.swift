import Bytes
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Bounds checks whose sums could wrap: a count, offset, or length near `Int.max` must fail the check, never pass it
/// with a wrapped sum (review 2026-12-05).
@Suite struct WrappingBoundsTests {
    /// The overrunning copy with a count whose sum with the overrun wraps: refused, nothing written (it wrote past the
    /// buffer, for distances of 16 or more and under 16 both).
    @Test(arguments: [16, 3])
    func overrunningCopyOfAHugeCountThrows(distance: Int) throws {
        var storage = [UInt8](repeating: 0x41, count: 64)
        var failure: BytesError?
        var offset = 0
        do {
            var span = storage.mutableSpan
            var writer = AlignedBytesWriter(&span)
            try writer.write(repeating: Byte(0x07), count: 16)
            do throws(BytesError) {
                try writer.copy(fromDistance: distance, count: Int.max &- 20, allowingOverrun: true)
            } catch {
                failure = error
            }
            offset = writer.byteOffset
        }
        #expect(failure == .insufficientCapacity)
        #expect(offset == 16)
        #expect(storage[16...].allSatisfy { $0 == 0x41 })
    }

    /// A match length and an offset that together pass `byteCount + 2^63`: the precondition traps (it read past the
    /// span: a bus error, not a trap).
    @Test func commonPrefixLengthPastTheSpanTraps() async {
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let bytes = [UInt8](repeating: 0x41, count: 64)
            _ = bytes.span.bytes.commonPrefixLength(at: 0, and: 1 << 62, maxLength: (1 << 62) &+ 65)
        }
    }

    /// A field offset near `Int.max`: the precondition traps (the wrapped sum passed it, and the shift read nothing).
    @Test func fieldOffsetsNearIntMaxTrap() async {
        await #expect(processExitsWith: .failure) {
            _ = UInt32(0xFFFF_FFFF)[Bits<4>.self, at: Int.max &- 1]
        }
        await #expect(processExitsWith: .failure) {
            _ = Bits<16>(truncatingIfNeeded: 0x7FFF)[Bits<4>.self, at: Int.max &- 1]
        }
        await #expect(processExitsWith: .failure) {
            _ = BitField<Int>(offset: Int.max &- 1, width: 4)
        }
    }
}
