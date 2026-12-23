#if HardwareCRC && arch(arm64) && !Portable
internal import CBytesCRC
#endif

public extension RawSpan {
    /// The sum of the bytes, each 0 through 255: what formats with a plain sum for a checksum keep the low bits of.
    ///
    /// ```swift
    /// guard UInt16(truncatingIfNeeded: attribute.byteSum()) == checksum else { … }   // TNEF
    /// ```
    ///
    /// UDOT against ones, 64 bytes a step in four accumulators; without it, 32 bytes a step widened to 16-bit lanes.
    func byteSum() -> UInt64 {
        var total: UInt64 = 0
        var offset = 0
        let count = byteCount
        #if HardwareCRC && arch(arm64) && !Portable
        let ones = SIMD16<UInt8>(repeating: 1)
        while count &- offset >= 64 {
            // A step adds at most 4 · 255 to a lane, so 2^20 steps stay below 2^32, the four accumulators' lanes summed too.
            let steps = min((count &- offset) &>> 6, 1 << 18)
            var sum0 = SIMD4<UInt32>(), sum1 = SIMD4<UInt32>(), sum2 = SIMD4<UInt32>(), sum3 = SIMD4<UInt32>()
            for _ in 0..<steps {
                // Unsafe: unchecked loads. Safe: `steps` 64-byte steps remain from `offset`, checked above.
                let data0 = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
                let data1 = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ 16, as: SIMD16<UInt8>.self)
                let data2 = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ 32, as: SIMD16<UInt8>.self)
                let data3 = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ 48, as: SIMD16<UInt8>.self)
                sum0 = bytes_crc_udot(sum0, data0, ones)
                sum1 = bytes_crc_udot(sum1, data1, ones)
                sum2 = bytes_crc_udot(sum2, data2, ones)
                sum3 = bytes_crc_udot(sum3, data3, ones)
                offset &+= 64
            }
            total &+= UInt64(((sum0 &+ sum1) &+ (sum2 &+ sum3)).wrappedSum())
        }
        #endif
        let byteMask = SIMD8<UInt16>(repeating: 0xFF), byteShift = SIMD8<UInt16>(repeating: 8)
        let halfMask = SIMD4<UInt32>(repeating: 0xFFFF), halfShift = SIMD4<UInt32>(repeating: 16)
        while count &- offset >= 32 {
            // Each 16-bit lane takes four bytes a block: 64 blocks stay below 2^16.
            let blocks = min((count &- offset) &>> 5, 64)
            var lanes = SIMD8<UInt16>()
            for _ in 0..<blocks {
                // Unsafe: unchecked loads. Safe: `blocks` 32-byte blocks remain from `offset`, checked above.
                let first = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD8<UInt16>.self)
                let second = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ 16, as: SIMD8<UInt16>.self)
                lanes &+= ((first & byteMask) &+ (first &>> byteShift)) &+ ((second & byteMask) &+ (second &>> byteShift))
                offset &+= 32
            }
            let pairs = bitCast(lanes, to: SIMD4<UInt32>.self)
            total &+= UInt64(((pairs & halfMask) &+ (pairs &>> halfShift)).wrappedSum())
        }
        while offset < count {
            total &+= UInt64(byte(at: offset))
            offset &+= 1
        }
        return total
    }
}

public extension OutputRawSpan {
    /// Appends `source`'s bytes up to the first `byte`, or as many as fit: the literals before an escape, copied by the same
    /// pass that finds it.
    ///
    /// ```swift
    /// input = input.extracting(droppingFirst: output.append(copying: input, upTo: 0x90))   // BinHex's marker, or the end
    /// ```
    ///
    /// Sixteen bytes a step, stored before they're looked at; what's past the end returned is then written over.
    ///
    /// - Returns: The bytes appended. Fewer than `source` holds: `byte` is next there, or the output is full.
    @inlinable
    mutating func append(copying source: RawSpan, upTo byte: UInt8) -> Int {
        let limit = min(source.byteCount, freeCapacity)
        return withFreeCapacity(byteCount: limit) { room, written in
            var offset = 0
            while limit &- offset >= 16 {
                // Unsafe: an unchecked load and store. Safe: 16 bytes remain from `offset` in both, checked above.
                let block = unsafe source.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
                unsafe room.storeBytes(of: block, toUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
                if let lane = ByteLanes(block).matching(byte).firstIndex {
                    written = offset &+ lane
                    return written
                }
                offset &+= 16
            }
            while offset < limit, source.byte(at: offset) != byte {
                room.storeBytes(of: source.byte(at: offset), toByteOffset: offset, as: UInt8.self)
                offset &+= 1
            }
            written = offset
            return offset
        }
    }
}
