//
//  RowFilters.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes

/// PNG's five filters the way an encoder uses them: every neighbour is known, so 16 bytes go at once whatever a pixel's size is, which only says where the left ones are.
///
/// Unsafe throughout: addresses without bounds. ``PNGEncoder``'s lines have ``lead`` bytes of 0 before them and `RowReader.slack` after, and its filtered rows room for 16 bytes more.
enum RowFilters {
    static var lead: Int { 16 }

    /// Writes a row filtered. Up to 15 bytes after it are written too.
    @unsafe
    static func apply(_ filter: Filter, _ row: UnsafeRawPointer, above: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int, pixelByteCount: Int) {
        // Unsafe and safe as the type says, all of it.
        switch filter {
        case .none: unsafe target.copyMemory(from: row, byteCount: count)
        case .sub: unsafe sub(row, to: target, count: count, pixelByteCount)
        case .up: unsafe up(row, above: above, to: target, count: count)
        case .average: unsafe average(row, above: above, to: target, count: count, pixelByteCount)
        case .paeth: unsafe paeth(row, above: above, to: target, count: count, pixelByteCount)
        }
    }

    enum Filter: UInt8, CaseIterable, Sendable { case none, sub, up, average, paeth }

    @unsafe @inline(__always)
    private static func load(_ address: UnsafeRawPointer, _ offset: Int) -> ByteLanes {
        // Unsafe and safe as the type says.
        unsafe ByteLanes(address.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self))
    }

    @unsafe @inline(never)
    static func sub(_ row: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int, _ size: Int) {
        // Unsafe and safe as the type says (so the next three).
        for x in stride(from: 0, to: count, by: 16) {
            unsafe target.storeBytes(of: load(row, x).vector &- load(row, x &- size).vector, toByteOffset: x, as: SIMD16<UInt8>.self)
        }
    }

    @unsafe @inline(never)
    static func up(_ row: UnsafeRawPointer, above: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int) {
        for x in stride(from: 0, to: count, by: 16) {
            unsafe target.storeBytes(of: load(row, x).vector &- load(above, x).vector, toByteOffset: x, as: SIMD16<UInt8>.self)
        }
    }

    @unsafe @inline(never)
    static func average(_ row: UnsafeRawPointer, above: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int, _ size: Int) {
        for x in stride(from: 0, to: count, by: 16) {
            let predicted = unsafe load(row, x &- size).average(with: load(above, x))
            unsafe target.storeBytes(of: load(row, x).vector &- predicted.vector, toByteOffset: x, as: SIMD16<UInt8>.self)
        }
    }

    @unsafe @inline(never)
    static func paeth(_ row: UnsafeRawPointer, above: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int, _ size: Int) {
        for x in stride(from: 0, to: count, by: 16) {
            let predicted = unsafe RowGroups.paeth(load(row, x &- size), load(above, x), load(above, x &- size))
            unsafe target.storeBytes(of: load(row, x).vector &- predicted.vector, toByteOffset: x, as: SIMD16<UInt8>.self)
        }
    }

    // MARK: Which one

    /// For each filter, eight sums of the distances from 0 of what it leaves: of up to 128 steps.
    private struct Sums {
        var none = SIMD8<UInt16>.zero, sub = SIMD8<UInt16>.zero, up = SIMD8<UInt16>.zero, average = SIMD8<UInt16>.zero, paeth = SIMD8<UInt16>.zero

        @inline(__always)
        mutating func add(_ row: ByteLanes, left: ByteLanes, above: ByteLanes, corner: ByteLanes, _ mask: SIMD16<UInt8>) {
            @inline(__always)
            func distance(_ predicted: ByteLanes) -> ByteLanes {
                let rest = (row.vector &- predicted.vector) & mask
                return ByteLanes(rest).least(ByteLanes(SIMD16<UInt8>.zero &- rest))
            }
            none = distance(ByteLanes(.zero)).pairSums(addedTo: none)
            sub = distance(left).pairSums(addedTo: sub)
            up = distance(above).pairSums(addedTo: up)
            average = distance(left.average(with: above)).pairSums(addedTo: average)
            paeth = distance(RowGroups.paeth(left, above, corner)).pairSums(addedTo: paeth)
        }

        @inline(__always)
        static func total(_ sums: SIMD8<UInt16>) -> Int {
            // Unsafe: one vector's bits as another's. Safe: both have 16 bytes.
            let pairs = unsafe unsafeBitCast(sums, to: SIMD4<UInt32>.self)
            return Int(((pairs & SIMD4(repeating: 0xFFFF)) &+ (pairs &>> SIMD4(repeating: 16))).wrappedSum())
        }
    }

    /// The filter that leaves the least: the sum of what's left, each byte as its distance from 0, is a good guess of how well it compresses. All five in one pass.
    @unsafe @inline(never)
    static func best(_ row: UnsafeRawPointer, above: UnsafeRawPointer, count: Int, pixelByteCount size: Int) -> Filter {
        var totals = SIMD8<Int>.zero
        var x = 0
        while x < count {
            var sums = Sums()
            // 128 steps of two bytes of at most 128 each fit into 16 bits.
            let end = min(count, x &+ 128 &* 16)
            while x &+ 16 <= end {
                // Unsafe and safe as the type says.
                unsafe sums.add(load(row, x), left: load(row, x &- size), above: load(above, x), corner: load(above, x &- size), SIMD16(repeating: 255))
                x &+= 16
            }
            if x < end {
                // What's after the row doesn't count.
                let places = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
                let mask = ByteLanes(places &+ SIMD16(repeating: 1)).isAtMost(ByteLanes(SIMD16(repeating: UInt8(truncatingIfNeeded: end &- x)))).vector
                unsafe sums.add(load(row, x), left: load(row, x &- size), above: load(above, x), corner: load(above, x &- size), mask)
                x = end
            }
            totals[0] &+= Sums.total(sums.none)
            totals[1] &+= Sums.total(sums.sub)
            totals[2] &+= Sums.total(sums.up)
            totals[3] &+= Sums.total(sums.average)
            totals[4] &+= Sums.total(sums.paeth)
        }
        var best = 0
        for filter in 1..<5 where totals[filter] < totals[best] { best = filter }
        return Filter(rawValue: UInt8(best)) ?? .none
    }
}
