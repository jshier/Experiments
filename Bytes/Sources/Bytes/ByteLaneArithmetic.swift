//
//  ByteLaneArithmetic.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

#if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
// Public: inlinable functions call the header's `static inline` functions.
public import CBytesNEON
#endif

// Arithmetic on 16 bytes at once that is one NEON instruction each, which Swift's SIMD types don't have, or compile to
// several (`pointwiseMin`, comparisons made into masks, `replacing(with:where:)`), and the moves of whole pixels, words, or
// double words between two vectors. Without NEON the same results come from Swift, a lane at a time.
public extension ByteLanes {
    /// Lane by lane, how far `self` and `other` are apart: `|a - b|`, without wrapping (`uabd`).
    @inlinable @inline(__always)
    func distance(to other: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_uabd(vector, other.vector))
        #else
        Self.map(self, other) { $0 > $1 ? $0 &- $1 : $1 &- $0 }
        #endif
    }

    /// Lane by lane, half the sum of `self` and `other`, rounded down, the sum in nine bits (`uhadd`).
    @inlinable @inline(__always)
    func average(with other: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_uhadd(vector, other.vector))
        #else
        Self.map(self, other) { ($0 & $1) &+ (($0 ^ $1) &>> 1) }
        #endif
    }

    /// Lane by lane, the smaller one (`umin`).
    @inlinable @inline(__always)
    func least(_ other: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_umin(vector, other.vector))
        #else
        Self.map(self, other) { min($0, $1) }
        #endif
    }

    /// 0xFF in the lanes where `self` is at most `other`, 0 in the others (`cmhs`).
    @inlinable @inline(__always)
    func isAtMost(_ other: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_cmhs(other.vector, vector))
        #else
        Self.map(self, other) { $0 <= $1 ? 0xFF : 0 }
        #endif
    }

    /// 0xFF in the lanes where `self` equals `other`, 0 in the others (`cmeq`).
    @inlinable @inline(__always)
    func isEqual(to other: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_cmeq(vector, other.vector))
        #else
        Self.map(self, other) { $0 == $1 ? 0xFF : 0 }
        #endif
    }

    /// Bit by bit, `first` where `self` has a one, `second` where it has none (`bsl`, or `bit` or `bif`).
    @inlinable @inline(__always)
    func select(_ first: Self, _ second: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_bsl(vector, first.vector, second.vector))
        #else
        Self((vector & first.vector) | (~vector & second.vector))
        #endif
    }

    /// The last `count` lanes of `previous`, then the first of `self` (`ext`): `self` moved up by `count` lanes.
    ///
    /// - Precondition: `count` is the constant 4, 8, or 12.
    @inlinable @inline(__always)
    func movedUp(by count: Int, after previous: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        switch count {
        case 4: return Self(bytes_ext_12_lanes(previous.vector, vector))
        case 8: return Self(bytes_ext_8_lanes(previous.vector, vector))
        default:
            assert(count == 12, "Lanes are moved up by 4, 8, or 12")
            return Self(bytes_ext_4_lanes(previous.vector, vector))
        }
        #else
        var result = SIMD16<UInt8>()
        for lane in 0..<16 {
            result[lane] = lane < count ? previous.vector[16 &- count &+ lane] : vector[lane &- count]
        }
        return Self(result)
        #endif
    }

    /// Four vectors of four words each, their rows and columns exchanged: word `i` of result `k` is word `k` of argument `i`.
    @inlinable @inline(__always)
    static func transposingWords(_ a: Self, _ b: Self, _ c: Self, _ d: Self) -> (Self, Self, Self, Self) {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        let low = bytes_zip1_words(a.vector, c.vector), high = bytes_zip2_words(a.vector, c.vector)
        let otherLow = bytes_zip1_words(b.vector, d.vector), otherHigh = bytes_zip2_words(b.vector, d.vector)
        return (
            Self(bytes_zip1_words(low, otherLow)), Self(bytes_zip2_words(low, otherLow)),
            Self(bytes_zip1_words(high, otherHigh)), Self(bytes_zip2_words(high, otherHigh))
        )
        #else
        let rows = (words(a), words(b), words(c), words(d))
        func column(_ k: Int) -> Self { Self(bytes(SIMD4<UInt32>(rows.0[k], rows.1[k], rows.2[k], rows.3[k]))) }
        return (column(0), column(1), column(2), column(3))
        #endif
    }

    /// Two vectors of two double words each, their rows and columns exchanged (`zip1`, `zip2`).
    @inlinable @inline(__always)
    static func transposingDoubleWords(_ a: Self, _ b: Self) -> (Self, Self) {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        (Self(bytes_zip1_doublewords(a.vector, b.vector)), Self(bytes_zip2_doublewords(a.vector, b.vector)))
        #else
        (
            Self(SIMD16(lowHalf: a.vector.lowHalf, highHalf: b.vector.lowHalf)),
            Self(SIMD16(lowHalf: a.vector.highHalf, highHalf: b.vector.highHalf))
        )
        #endif
    }

    #if !(NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable)
    /// `operation` on each pair of lanes: a loop that LLVM turns into vector instructions where it knows some.
    @inlinable @inline(__always)
    internal static func map(_ a: Self, _ b: Self, _ operation: (UInt8, UInt8) -> UInt8) -> Self {
        var result = SIMD16<UInt8>()
        for lane in 0..<16 {
            result[lane] = operation(a.vector[lane], b.vector[lane])
        }
        return Self(result)
    }

    @inlinable @inline(__always)
    internal static func bytes(_ words: SIMD4<UInt32>) -> SIMD16<UInt8> {
        // Unsafe and safe as `words(_:)`.
        unsafe unsafeBitCast(words, to: SIMD16<UInt8>.self)
    }

    @inlinable @inline(__always)
    internal static func words(_ lanes: Self) -> SIMD4<UInt32> {
        // Unsafe: the bits of one vector as another's. Safe: both are 16 bytes, of which every pattern is valid.
        unsafe unsafeBitCast(lanes.vector, to: SIMD4<UInt32>.self)
    }
    #endif
}
