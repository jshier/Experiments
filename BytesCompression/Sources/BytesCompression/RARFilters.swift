internal import Bytes

// RAR5's filters, applied to a block copied out of the window (unrar's `ApplyFilter`, `unpack50.cpp`). The unRAR
// licence: "UnRAR source code may be used in any software to handle RAR archives without limitations free of charge,
// but cannot be used to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is
// proprietary. Distribution of modified UnRAR source code in separate form or as a part of other software is
// permitted, provided that full text of this paragraph, starting from "UnRAR source code" words, is included in
// license, or in documentation if license is not available, and in source code comments of resulting package."
package enum RARFilters {
    // The filters on memory that carries its size: what each touches is checked once here, and the bodies below
    // (`…Unchecked`, the loops the codegen gates name) run on its pointer. A filter of 0 bytes touches nothing (an
    // empty span may have no address).

    /// ``e8Unchecked(_:count:fileOffset:e9:offsetMask:)`` on the first `count` bytes of `memory`, which it reads and
    /// writes in place.
    ///
    /// - Precondition: `0 <= count <= memory.byteCount`.
    @inline(__always)
    static func e8(_ memory: inout MutableRawSpan, count: Int, fileOffset: UInt32, e9: Bool, offsetMask: UInt32 = 0xFF_FFFF) {
        precondition(count >= 0 && count <= memory.byteCount, "A filter's block past its memory")
        memory.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            // Unsafe: the filter's pointer. Safe: it touches only the first `count` bytes, inside the span (checked).
            unsafe e8Unchecked(base, count: count, fileOffset: fileOffset, e9: e9, offsetMask: offsetMask)
        }
    }

    /// ``armUnchecked(_:count:fileOffset:)`` on the first `count` bytes of `memory`, in place.
    ///
    /// - Precondition: `0 <= count <= memory.byteCount`.
    @inline(__always)
    static func arm(_ memory: inout MutableRawSpan, count: Int, fileOffset: UInt32) {
        precondition(count >= 0 && count <= memory.byteCount, "A filter's block past its memory")
        memory.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            // Unsafe: the filter's pointer. Safe: it touches only the first `count` bytes, inside the span (checked).
            unsafe armUnchecked(base, count: count, fileOffset: fileOffset)
        }
    }

    /// ``deltaUnchecked(_:into:count:channels:)`` from the first `count` bytes of `memory` into the `count` bytes at
    /// `outputAt`.
    ///
    /// - Precondition: `0 <= count <= outputAt` and `outputAt + count <= memory.byteCount` (the block and the output
    ///   don't overlap).
    @inline(__always)
    package static func delta(_ memory: inout MutableRawSpan, count: Int, outputAt: Int, channels: Int) {
        precondition(
            count >= 0 && count <= outputAt && outputAt <= memory.byteCount && count <= memory.byteCount - outputAt,
            "A filter's block or output past its memory"
        )
        memory.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            // Unsafe: the filter's pointers. Safe: it reads `0..<count` and writes `outputAt..<(outputAt + count)`, apart
            // and inside the span (checked).
            unsafe deltaUnchecked(base, into: base + outputAt, count: count, channels: channels)
        }
    }

    /// x86 calls (and jumps, with `e9`): each 0xE8 (or 0xE9) byte's following 32-bit address is made relative again.
    /// Offsets are taken modulo 2^24 (RAR5's: `offsetMask` 0xFFFFFF); RAR 2.9's E8 filter has no modulus (0xFFFFFFFF).
    ///
    /// The candidates are found 16 bytes at a time; each one consumes its 4 address bytes, so they're visited in order.
    /// Reads and writes only `data[0..<count]`.
    @unsafe
    static func e8Unchecked(_ data: UnsafeMutableRawPointer, count: Int, fileOffset: UInt32, e9: Bool, offsetMask: UInt32) {
        let fileSize: UInt32 = 0x100_0000
        var position = 0
        // A byte at `position` is examined while `position + 4 < count` (unrar's `CurPos + 4 < DataSize`).
        while position &+ 4 < count {
            if position &+ 20 <= count {
                // Unsafe: a 16-byte load. Safe: `position + 16 <= count`.
                let lanes = ByteLanes(unsafe data.loadUnaligned(fromByteOffset: position, as: SIMD16<UInt8>.self))
                let matches = e9 ? lanes.matching(0xE8) | lanes.matching(0xE9) : lanes.matching(0xE8)
                guard matches.any else {
                    position &+= 16
                    continue
                }
                position &+= matches.bitmask.trailingZeroBitCount
            } else {
                // Unsafe: a byte load. Safe: `position < count`.
                let byte = unsafe data.load(fromByteOffset: position, as: UInt8.self)
                guard byte == 0xE8 || e9 && byte == 0xE9 else {
                    position &+= 1
                    continue
                }
            }
            let offset = (UInt32(truncatingIfNeeded: position &+ 1) &+ fileOffset) & offsetMask
            // Unsafe: the 4 address bytes. Safe: `position + 4 < count`.
            let address = UInt32(littleEndian: unsafe data.loadUnaligned(fromByteOffset: position &+ 1, as: UInt32.self))
            if address & 0x8000_0000 != 0 {
                if (address &+ offset) & 0x8000_0000 == 0 {
                    unsafe data.storeBytes(of: (address &+ fileSize).littleEndian, toByteOffset: position &+ 1, as: UInt32.self)
                }
            } else if (address &- fileSize) & 0x8000_0000 != 0 {
                unsafe data.storeBytes(of: (address &- offset).littleEndian, toByteOffset: position &+ 1, as: UInt32.self)
            }
            position &+= 5
        }
    }

    /// ARM `BL` instructions: each 32-bit word whose top byte is 0xEB has its 24-bit target made relative again.
    /// Four words a vector, adjusted where they match. Reads and writes only `data[0..<count]`.
    @unsafe
    private static func armUnchecked(_ data: UnsafeMutableRawPointer, count: Int, fileOffset: UInt32) {
        var position = 0
        let laneOffsets = SIMD4<UInt32>(0, 4, 8, 12)
        let top = SIMD4<UInt32>(repeating: 0xEB00_0000), lowMask = SIMD4<UInt32>(repeating: 0x00FF_FFFF)
        // Four little-endian words a vector: on a big-endian host the scalar loop below does all of it.
        #if _endian(little)
        while position &+ 16 <= count {
            // Unsafe: a 16-byte load and store. Safe: `position + 16 <= count`.
            let words = unsafe data.loadUnaligned(fromByteOffset: position, as: SIMD4<UInt32>.self)
            let matches = (words & ~lowMask) .== top
            // The word's file offset over 4, with unrar's 32-bit wrapping.
            let base = (SIMD4(repeating: fileOffset &+ UInt32(truncatingIfNeeded: position)) &+ laneOffsets) &>> SIMD4(repeating: 2)
            let adjusted = ((words &- base) & lowMask) | top
            let result = words.replacing(with: adjusted, where: matches)
            unsafe data.storeBytes(of: result, toByteOffset: position, as: SIMD4<UInt32>.self)
            position &+= 16
        }
        #endif
        // The last whole words (unrar's `CurPos + 3 < DataSize`).
        while position &+ 3 < count {
            // Unsafe: a word's bytes. Safe: `position + 3 < count`.
            if unsafe data.load(fromByteOffset: position &+ 3, as: UInt8.self) == 0xEB {
                var target = unsafe UInt32(data.load(fromByteOffset: position, as: UInt8.self))
                    | UInt32(data.load(fromByteOffset: position &+ 1, as: UInt8.self)) &<< 8
                    | UInt32(data.load(fromByteOffset: position &+ 2, as: UInt8.self)) &<< 16
                target &-= (fileOffset &+ UInt32(truncatingIfNeeded: position)) &>> 2
                unsafe data.storeBytes(of: UInt8(truncatingIfNeeded: target), toByteOffset: position, as: UInt8.self)
                unsafe data.storeBytes(of: UInt8(truncatingIfNeeded: target &>> 8), toByteOffset: position &+ 1, as: UInt8.self)
                unsafe data.storeBytes(of: UInt8(truncatingIfNeeded: target &>> 16), toByteOffset: position &+ 2, as: UInt8.self)
            }
            position &+= 4
        }
    }

    /// Delta: the block holds each channel's bytes together, each the difference from the channel's previous byte;
    /// the output interleaves them again.
    ///
    /// Each channel's bytes are a running difference: `previous -= byte`, stored every `channels` bytes. For 1–4
    /// channels, 16 rows at a time: each channel's 16 differences summed in a vector (four lane shifts and adds),
    /// subtracted from the channel's previous byte, and the channels' vectors interleaved into the output (`zip`s, or
    /// lookups for 2 and 3). Rows past the last 16 and wider blocks a byte at a time. Reads `source[0..<count]`, writes
    /// `destination[0..<count]`.
    @unsafe
    static func deltaUnchecked(_ source: UnsafeRawPointer, into destination: UnsafeMutableRawPointer, count: Int, channels: Int) {
        // The rows every channel has: channel c has `(count - c + channels - 1) / channels` bytes, the first ones `rows`
        // or one more.
        let rows = count / channels
        var vectorRows = 0
        var previous = (UInt8(0), UInt8(0), UInt8(0), UInt8(0))
        if channels <= 4 && rows >= 16 {
            vectorRows = rows & ~15
            // Unsafe: 16-byte loads from each channel's part of the source and stores of whole rows. Safe: each
            // channel has at least `vectorRows` bytes, and the stores cover rows below `vectorRows`.
            previous = unsafe deltaRows(source, into: destination, count: count, channels: channels, rows: vectorRows)
        }
        var start = 0
        for channel in 0..<channels {
            var last: UInt8 = switch channel {
            case 0: previous.0
            case 1: previous.1
            case 2: previous.2
            case 3: previous.3
            default: 0
            }
            var sourcePosition = start &+ vectorRows
            var target = channel &+ vectorRows &* channels
            while target < count {
                // Unsafe: byte moves. Safe: `sourcePosition` < `count` (one per target), `target` < `count`.
                last &-= unsafe source.load(fromByteOffset: sourcePosition, as: UInt8.self)
                unsafe destination.storeBytes(of: last, toByteOffset: target, as: UInt8.self)
                sourcePosition &+= 1
                target &+= channels
            }
            // The next channel's bytes start after this one's.
            start &+= (count &- channel &+ channels &- 1) / channels
        }
    }

    /// Rows 0 to `rows` (a multiple of 16) of a delta block of 1–4 channels; returns each channel's last byte.
    @unsafe
    private static func deltaRows(
        _ source: UnsafeRawPointer, into destination: UnsafeMutableRawPointer, count: Int, channels: Int, rows: Int
    ) -> (UInt8, UInt8, UInt8, UInt8) {
        // Where each channel's bytes start in the source.
        let size0 = (count &+ channels &- 1) / channels
        let size1 = (count &+ channels &- 2) / channels
        let size2 = (count &+ channels &- 3) / channels
        let start1 = size0, start2 = size0 &+ size1, start3 = size0 &+ size1 &+ size2
        var last0 = SIMD16<UInt8>(), last1 = SIMD16<UInt8>(), last2 = SIMD16<UInt8>(), last3 = SIMD16<UInt8>()
        var row = 0
        switch channels {
        case 1:
            while row < rows {
                // Unsafe: as `delta`'s.
                last0 = runningDifference(unsafe source.loadUnaligned(fromByteOffset: row, as: SIMD16<UInt8>.self), last0)
                unsafe destination.storeBytes(of: last0, toByteOffset: row, as: SIMD16<UInt8>.self)
                row &+= 16
            }
        case 2:
            // Output byte p of 32 is row p / 2 of channel p % 2: index 16 · (p % 2) + p / 2 in a table of both.
            let first: Byte16 = 0x00_10_01_11_02_12_03_13_04_14_05_15_06_16_07_17
            let second: Byte16 = 0x08_18_09_19_0A_1A_0B_1B_0C_1C_0D_1D_0E_1E_0F_1F
            while row < rows {
                // Unsafe: as `delta`'s.
                last0 = runningDifference(unsafe source.loadUnaligned(fromByteOffset: row, as: SIMD16<UInt8>.self), last0)
                last1 = runningDifference(unsafe source.loadUnaligned(fromByteOffset: start1 &+ row, as: SIMD16<UInt8>.self), last1)
                let table = (last0, last1, SIMD16<UInt8>())
                let output = row &* 2
                unsafe destination.storeBytes(of: ByteLanes(first.vector).lookup(in: table), toByteOffset: output, as: SIMD16<UInt8>.self)
                unsafe destination.storeBytes(of: ByteLanes(second.vector).lookup(in: table), toByteOffset: output &+ 16, as: SIMD16<UInt8>.self)
                row &+= 16
            }
        case 3:
            while row < rows {
                // Unsafe: as `delta`'s.
                last0 = runningDifference(unsafe source.loadUnaligned(fromByteOffset: row, as: SIMD16<UInt8>.self), last0)
                last1 = runningDifference(unsafe source.loadUnaligned(fromByteOffset: start1 &+ row, as: SIMD16<UInt8>.self), last1)
                last2 = runningDifference(unsafe source.loadUnaligned(fromByteOffset: start2 &+ row, as: SIMD16<UInt8>.self), last2)
                let output = ByteLanes.interleave(last0, last1, last2)
                let at = row &* 3
                unsafe destination.storeBytes(of: output.0, toByteOffset: at, as: SIMD16<UInt8>.self)
                unsafe destination.storeBytes(of: output.1, toByteOffset: at &+ 16, as: SIMD16<UInt8>.self)
                unsafe destination.storeBytes(of: output.2, toByteOffset: at &+ 32, as: SIMD16<UInt8>.self)
                row &+= 16
            }
        default:
            while row < rows {
                // Unsafe: as `delta`'s.
                last0 = runningDifference(unsafe source.loadUnaligned(fromByteOffset: row, as: SIMD16<UInt8>.self), last0)
                last1 = runningDifference(unsafe source.loadUnaligned(fromByteOffset: start1 &+ row, as: SIMD16<UInt8>.self), last1)
                last2 = runningDifference(unsafe source.loadUnaligned(fromByteOffset: start2 &+ row, as: SIMD16<UInt8>.self), last2)
                last3 = runningDifference(unsafe source.loadUnaligned(fromByteOffset: start3 &+ row, as: SIMD16<UInt8>.self), last3)
                let output = ByteLanes.interleave(last0, last1, last2, last3)
                let at = row &* 4
                unsafe destination.storeBytes(of: output.0, toByteOffset: at, as: SIMD16<UInt8>.self)
                unsafe destination.storeBytes(of: output.1, toByteOffset: at &+ 16, as: SIMD16<UInt8>.self)
                unsafe destination.storeBytes(of: output.2, toByteOffset: at &+ 32, as: SIMD16<UInt8>.self)
                unsafe destination.storeBytes(of: output.3, toByteOffset: at &+ 48, as: SIMD16<UInt8>.self)
                row &+= 16
            }
        }
        return (last0[15], last1[15], last2[15], last3[15])
    }

    /// 16 bytes of a channel: `previous`'s last lane less each running sum of `differences`.
    @inline(__always)
    private static func runningDifference(_ differences: SIMD16<UInt8>, _ previous: SIMD16<UInt8>) -> SIMD16<UInt8> {
        // Lane shifts by 1, 2, 4, 8 (indices past the vector give zeros), and the last lane splatted.
        let shift1: Byte16 = 0xFF_00_01_02_03_04_05_06_07_08_09_0A_0B_0C_0D_0E
        let shift2: Byte16 = 0xFF_FF_00_01_02_03_04_05_06_07_08_09_0A_0B_0C_0D
        let shift4: Byte16 = 0xFF_FF_FF_FF_00_01_02_03_04_05_06_07_08_09_0A_0B
        let shift8: Byte16 = 0xFF_FF_FF_FF_FF_FF_FF_FF_00_01_02_03_04_05_06_07
        let last: Byte16 = 0x0F_0F_0F_0F_0F_0F_0F_0F_0F_0F_0F_0F_0F_0F_0F_0F
        var sums = differences
        sums &+= ByteLanes(shift1.vector).lookup(in: sums)
        sums &+= ByteLanes(shift2.vector).lookup(in: sums)
        sums &+= ByteLanes(shift4.vector).lookup(in: sums)
        sums &+= ByteLanes(shift8.vector).lookup(in: sums)
        return ByteLanes(last.vector).lookup(in: previous) &- sums
    }
}
