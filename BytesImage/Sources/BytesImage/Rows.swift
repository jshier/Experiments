//
//  Rows.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes

/// Unfiltering a row by itself: for None, Sub, and Up, which are as fast alone as in a group, and for an Average or Paeth row
/// among them.
///
/// Unsafe throughout, as ``RowGroups``: they read and write up to a register or four past the row's end.
enum Rows {
    /// - Parameters:
    ///   - filter: The row's filter byte, at most 4.
    ///   - filtered: The row's bytes, after its filter byte.
    ///   - target: Where the row goes; other memory than `filtered`.
    ///   - above: The row above.
    ///   - byteCount: Bytes in a row.
    static func unfilter(
        _ filter: UInt8, pixelByteCount: Int, _ filtered: UnsafeRawPointer, to target: UnsafeMutableRawPointer, above: UnsafeRawPointer, byteCount: Int
    ) {
        // Unsafe and safe as the type says.
        switch filter {
        case 0: unsafe target.copyMemory(from: filtered, byteCount: byteCount)
        case 1:
            switch pixelByteCount {
            case 1: unsafe sub1(filtered, target, byteCount)
            case 2: unsafe sub2(filtered, target, byteCount)
            case 3: unsafe sub3(filtered, target, byteCount)
            case 4: unsafe sub4(filtered, target, byteCount)
            case 6: unsafe sub6(filtered, target, byteCount)
            default: unsafe sub8(filtered, target, byteCount)
            }
        case 2: unsafe up(filtered, target, above, byteCount)
        case 3: unsafe averageOrPaeth(isPaeth: false, pixelByteCount, filtered, target, above, byteCount)
        default: unsafe averageOrPaeth(isPaeth: true, pixelByteCount, filtered, target, above, byteCount)
        }
    }

    @inline(never)
    private static func up(_ filtered: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ above: UnsafeRawPointer, _ byteCount: Int) {
        var offset = 0
        while offset < byteCount {
            var part = 0
            while part < 64 {
                // Unsafe and safe as the type says.
                let sum = unsafe filtered.loadUnaligned(fromByteOffset: offset &+ part, as: SIMD16<UInt8>.self)
                    &+ above.loadUnaligned(fromByteOffset: offset &+ part, as: SIMD16<UInt8>.self)
                unsafe target.storeBytes(of: sum, toByteOffset: offset &+ part, as: SIMD16<UInt8>.self)
                part &+= 16
            }
            offset &+= 64
        }
    }

    // MARK: Sub

    /// Lanes moved up by `count`, zeros below.
    @inline(__always)
    private static func moved(_ lanes: SIMD16<UInt8>, by count: UInt8) -> SIMD16<UInt8> {
        let index = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15) &- SIMD16(repeating: count)
        return ByteLanes(index).lookup(in: lanes)
    }

    /// Each pixel of a register plus all before it in the register.
    @inline(__always)
    private static func sums(_ lanes: SIMD16<UInt8>, _ pixelByteCount: Int) -> SIMD16<UInt8> {
        var result = lanes
        var distance = pixelByteCount
        while distance < 16 {
            result = result &+ moved(result, by: UInt8(truncatingIfNeeded: distance))
            distance &*= 2
        }
        return result
    }

    /// Sub's sums, two registers a step. Each one's sum is made by itself, so what's carried from step to step waits for one
    /// addition only.
    @inline(__always)
    private static func sub(_ pixelByteCount: Int, _ filtered: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ byteCount: Int) {
        // The bytes of whole pixels in a register, and the last of them in every pixel's place.
        let used = 16 / pixelByteCount &* pixelByteCount
        var last = SIMD16<UInt8>()
        for lane in 0..<16 {
            last[lane] = UInt8(truncatingIfNeeded: used &- pixelByteCount &+ lane % pixelByteCount)
        }
        var carried = SIMD16<UInt8>.zero
        var offset = 0
        while offset < byteCount {
            // Unsafe and safe as the type says.
            let first = unsafe sums(filtered.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self), pixelByteCount)
            var second = unsafe sums(filtered.loadUnaligned(fromByteOffset: offset &+ used, as: SIMD16<UInt8>.self), pixelByteCount)
            second = second &+ ByteLanes(last).lookup(in: first)
            unsafe target.storeBytes(of: first &+ carried, toByteOffset: offset, as: SIMD16<UInt8>.self)
            unsafe target.storeBytes(of: second &+ carried, toByteOffset: offset &+ used, as: SIMD16<UInt8>.self)
            carried = carried &+ ByteLanes(last).lookup(in: second)
            offset &+= 2 &* used
        }
    }

    // MARK: Average and Paeth

    @inline(never)
    private static func averageOrPaeth(
        isPaeth: Bool, _ pixelByteCount: Int, _ filtered: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ above: UnsafeRawPointer, _ byteCount: Int
    ) {
        var left = ByteLanes(.zero)
        var corner = ByteLanes(.zero)
        var offset = 0
        @inline(__always)
        func pixel(_ source: UnsafeRawPointer) -> ByteLanes {
            // Unsafe and safe as the type says; one vector's bits as another's, 16 bytes both.
            unsafe ByteLanes(unsafeBitCast(SIMD2(source.loadUnaligned(fromByteOffset: offset, as: UInt64.self), 0), to: SIMD16<UInt8>.self))
        }
        while offset < byteCount {
            let up = unsafe pixel(above)
            let predicted = isPaeth ? RowGroups.paeth(left, up, corner) : left.average(with: up)
            left = unsafe ByteLanes(predicted.vector &+ pixel(filtered).vector)
            corner = up
            unsafe target.storeBytes(of: unsafeBitCast(left.vector, to: SIMD2<UInt64>.self)[0], toByteOffset: offset, as: UInt64.self)
            offset &+= pixelByteCount
        }
    }

    @inline(never)
    private static func sub1(_ filtered: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ byteCount: Int) {
        // Unsafe and safe as the type says.
        unsafe sub(1, filtered, target, byteCount)
    }

    @inline(never)
    private static func sub2(_ filtered: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ byteCount: Int) {
        // Unsafe and safe as the type says.
        unsafe sub(2, filtered, target, byteCount)
    }

    @inline(never)
    private static func sub3(_ filtered: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ byteCount: Int) {
        // Unsafe and safe as the type says.
        unsafe sub(3, filtered, target, byteCount)
    }

    @inline(never)
    private static func sub4(_ filtered: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ byteCount: Int) {
        // Unsafe and safe as the type says.
        unsafe sub(4, filtered, target, byteCount)
    }

    @inline(never)
    private static func sub6(_ filtered: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ byteCount: Int) {
        // Unsafe and safe as the type says.
        unsafe sub(6, filtered, target, byteCount)
    }

    @inline(never)
    private static func sub8(_ filtered: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ byteCount: Int) {
        // Unsafe and safe as the type says.
        unsafe sub(8, filtered, target, byteCount)
    }
}
