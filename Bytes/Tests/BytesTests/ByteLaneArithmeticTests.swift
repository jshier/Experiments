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
}
