import Bytes
import Testing

/// `mutableBytes`: the owner's own memory, whoever else has a copy.
struct MutableBytesTests {
    @_lifetime(bytes: copy bytes)
    private static func count(_ bytes: inout MutableRawSpan) {
        for offset in bytes.byteOffsets { bytes.storeBytes(of: UInt8(truncatingIfNeeded: offset &+ 1), toByteOffset: offset, as: UInt8.self) }
    }

    @Test(arguments: [0, 1, 15, 16, 1000]) func arrays(_ count: Int) {
        let zeros = [UInt8](repeating: 0, count: count), expected = (0..<count).map { UInt8(truncatingIfNeeded: $0 &+ 1) }
        var array = zeros, contiguous = ContiguousArray(zeros)
        do {
            var bytes = array.mutableBytes
            #expect(bytes.byteCount == count)
            Self.count(&bytes)
        }
        do {
            var bytes = contiguous.mutableBytes
            Self.count(&bytes)
        }
        // The copy it was made from has its own memory.
        #expect(array == expected && Array(contiguous) == expected && zeros.allSatisfy { $0 == 0 })
        array.append(7)
        #expect(array == expected + [7])
    }

    /// Only the slice's part, and not its base's.
    @Test func slices() {
        let base = [UInt8](repeating: 9, count: 10)
        var slice = base[3..<7]
        do {
            var bytes = slice.mutableBytes
            #expect(bytes.byteCount == 4)
            Self.count(&bytes)
        }
        #expect(slice == [1, 2, 3, 4] && slice.startIndex == 3 && base.allSatisfy { $0 == 9 })
    }

    @Test func inlineArrays() {
        var array = InlineArray<20, UInt8>(repeating: 0)
        let copy = array
        do {
            var bytes = array.mutableBytes
            #expect(bytes.byteCount == 20)
            Self.count(&bytes)
        }
        for index in array.indices { #expect(array[index] == UInt8(index + 1) && copy[index] == 0) }
        // One after another, from the same owner.
        do {
            var bytes = array.mutableBytes
            bytes.storeBytes(of: 0xFF, toByteOffset: 0, as: UInt8.self)
        }
        #expect(array[0] == 0xFF && array[1] == 2)
    }
}
