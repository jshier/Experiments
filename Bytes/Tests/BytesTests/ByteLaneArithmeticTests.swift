//
//  ByteLaneArithmeticTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import Testing

/// Arithmetic and moves on 16 bytes against their definitions.
struct ByteLaneArithmeticTests {
    /// Every pair of bytes, 16 at a time: the lanes hold different first ones.
    @Test func everyPair() {
        for second in 0..<256 {
            for start in stride(from: 0, to: 256, by: 16) {
                var first = SIMD16<UInt8>()
                for lane in 0..<16 {
                    first[lane] = UInt8(start + lane)
                }
                let (a, b) = (ByteLanes(first), ByteLanes(SIMD16(repeating: UInt8(second))))
                let results = [a.distance(to: b), a.average(with: b), a.least(b), a.isAtMost(b), a.isEqual(to: b)].map(\.vector)
                var expected = [SIMD16<UInt8>](repeating: .zero, count: 5)
                for lane in 0..<16 {
                    let value = start + lane
                    expected[0][lane] = UInt8(abs(value - second))
                    expected[1][lane] = UInt8((value + second) / 2)
                    expected[2][lane] = UInt8(min(value, second))
                    expected[3][lane] = value <= second ? 255 : 0
                    expected[4][lane] = value == second ? 255 : 0
                }
                guard results == expected else {
                    Issue.record("\(first) and \(second): \(results), not \(expected)")
                    return
                }
            }
        }
    }

    @Test func selectsBits() {
        let mask = SIMD16<UInt8>(0, 255, 0xF0, 0x0F, 0xAA, 0x55, 1, 128, 0, 255, 0xF0, 0x0F, 0xAA, 0x55, 1, 128)
        let selected = ByteLanes(mask).select(ByteLanes(SIMD16(repeating: 0xC3)), ByteLanes(SIMD16(repeating: 0x5A)))
        #expect(selected.vector == (mask & SIMD16(repeating: 0xC3)) | (~mask & SIMD16(repeating: 0x5A)))
    }

    /// Bytes that are all different, so that each says where it came from.
    private func numbered(from first: UInt8) -> ByteLanes {
        var lanes = SIMD16<UInt8>()
        for lane in 0..<16 {
            lanes[lane] = first + UInt8(lane)
        }
        return ByteLanes(lanes)
    }

    @Test func moves() {
        let (previous, lanes) = (numbered(from: 0), numbered(from: 16))
        for (count, moved) in [(4, lanes.movedUp(by: 4, after: previous)), (8, lanes.movedUp(by: 8, after: previous)), (12, lanes.movedUp(by: 12, after: previous))] {
            #expect(moved.vector == numbered(from: UInt8(16 - count)).vector, "by \(count)")
        }
    }

    @Test func transposes() {
        let rows = [numbered(from: 0), numbered(from: 16), numbered(from: 32), numbered(from: 48)]
        let words = ByteLanes.transposingWords(rows[0], rows[1], rows[2], rows[3])
        for (column, result) in [words.0, words.1, words.2, words.3].enumerated() {
            for lane in 0..<16 {
                #expect(result.vector[lane] == rows[lane / 4].vector[column * 4 + lane % 4])
            }
        }
        let doubleWords = ByteLanes.transposingDoubleWords(rows[0], rows[1])
        for (column, result) in [doubleWords.0, doubleWords.1].enumerated() {
            for lane in 0..<16 {
                #expect(result.vector[lane] == rows[lane / 8].vector[column * 8 + lane % 8])
            }
        }
    }

    /// Divisions by constants, and products at the lanes' limits.
    @Test func doubledProducts() {
        for first in stride(from: UInt32(0), through: 99_999_999, by: 99_991) {
            let numbers = SIMD4<UInt32>(first, 99_999_999 - first, first / 7, .max >> 1), by = SIMD4<UInt32>(109_951_163, 109_951_163, 3, .max >> 1)
            let high = ByteLanes.doubledProductsHigh(numbers, by)
            for lane in 0..<4 { #expect(high[lane] == UInt32((UInt64(numbers[lane]) * UInt64(by[lane])) >> 31)) }
        }
        for first in UInt16(0)..<100 {
            let numbers = SIMD8<UInt16>(first, 99 - first, first * 300, .max >> 1, 0, 1, 9, 10), by = SIMD8<UInt16>(3296, 3296, 77, .max >> 1, 3296, 3296, 3296, 3296)
            let high = ByteLanes.doubledProductsHigh(numbers, by)
            for lane in 0..<8 { #expect(high[lane] == UInt16((UInt32(numbers[lane]) * UInt32(by[lane])) >> 15)) }
            #expect(high[0] == first / 10)
        }
    }

    /// Shifts by every count, and what else is done to bits, against the same with integers.
    @Test func shiftsAndSums() {
        let lanes = ByteLanes(SIMD16<UInt8>(1, 0x80, 0xC3, 0x5A, 0xFF, 7, 0x10, 0x3C, 2, 0x81, 0x99, 0x66, 0xFE, 0, 0x7F, 0xE1))
        func value(_ from: Int, _ count: Int) -> UInt64 { (0..<count).reduce(0) { $0 | UInt64(lanes.vector[from + $1]) << UInt64(8 * $1) } }
        func bytes(_ value: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * $0)) } }
        for count in -70...70 {
            let counts = ByteLanes(SIMD16(repeating: UInt8(bitPattern: Int8(count))))
            #expect(lanes.shifted(by: counts).vector.indices.map { lanes.shifted(by: counts).vector[$0] } == (0..<16).flatMap { bytes(UInt64(UInt8(truncatingIfNeeded: value($0, 1) << count)), 1) })
            let halfWords = lanes.shiftedHalfWords(by: counts).vector
            #expect(halfWords.indices.map { halfWords[$0] } == (0..<8).flatMap { bytes(UInt64(UInt16(truncatingIfNeeded: value($0 * 2, 2) << count)), 2) })
            let words = lanes.shiftedWords(by: counts).vector
            #expect(words.indices.map { words[$0] } == (0..<4).flatMap { bytes(UInt64(UInt32(truncatingIfNeeded: value($0 * 4, 4) << count)), 4) })
            let doubleWords = lanes.shiftedDoubleWords(by: counts).vector
            #expect(doubleWords.indices.map { doubleWords[$0] } == (0..<2).flatMap { bytes(value($0 * 8, 8) << count, 8) })
        }
        let (low, high) = numbered(from: 0).interleaved(with: numbered(from: 16))
        let sums = lanes.pairSums(with: numbered(from: 100)).vector, wide = lanes.pairSums(addedTo: SIMD8(repeating: 1000))
        for lane in 0..<16 {
            #expect(lanes.bitsReversed.vector[lane] == UInt8((0..<8).reduce(0) { $0 | (Int(lanes.vector[lane]) >> $1 & 1) << (7 - $1) }))
            #expect(low.vector[lane] == UInt8(lane / 2 + lane % 2 * 16) && high.vector[lane] == UInt8(8 + lane / 2 + lane % 2 * 16))
        }
        for pair in 0..<8 {
            #expect(sums[pair] == lanes.vector[pair * 2] &+ lanes.vector[pair * 2 + 1] && sums[pair + 8] == UInt8(201 + pair * 4))
            #expect(wide[pair] == 1000 + UInt16(lanes.vector[pair * 2]) + UInt16(lanes.vector[pair * 2 + 1]))
        }
    }
}
