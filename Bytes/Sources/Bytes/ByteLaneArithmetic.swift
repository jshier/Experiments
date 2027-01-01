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

    /// Lane by lane, `self` shifted by as many bits as the lane of `counts` says as a signed number: to the left, or to the right if it's negative. Shifts of
    /// 8 and more either way leave 0 (`ushl`).
    @inlinable @inline(__always)
    func shifted(by counts: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_ushl(vector, counts.vector))
        #else
        Self.map(self, counts) { $0 << Int(Int8(bitPattern: $1)) }
        #endif
    }

    /// As ``shifted(by:)`` with eight words of 16 bits, each by what the lowest byte of the word of `counts` says.
    @inlinable @inline(__always)
    func shiftedHalfWords(by counts: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_ushl_halfwords(vector, counts.vector))
        #else
        // Unsafe: the bits of one vector as another's, there and back. Safe: both are 16 bytes, of which every pattern is valid.
        var words = unsafe unsafeBitCast(vector, to: SIMD8<UInt16>.self)
        for lane in 0..<8 { words[lane] = words[lane] << Int(Int8(bitPattern: counts.vector[lane &* 2])) }
        return unsafe Self(unsafeBitCast(words, to: SIMD16<UInt8>.self))
        #endif
    }

    /// As ``shifted(by:)`` with four words of 32 bits, each by what the lowest byte of the word of `counts` says.
    @inlinable @inline(__always)
    func shiftedWords(by counts: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_ushl_words(vector, counts.vector))
        #else
        var words = Self.words(self)
        for lane in 0..<4 { words[lane] = words[lane] << Int(Int8(bitPattern: counts.vector[lane &* 4])) }
        return Self(Self.bytes(words))
        #endif
    }

    /// As ``shifted(by:)`` with two words of 64 bits, each by what the lowest byte of the word of `counts` says.
    @inlinable @inline(__always)
    func shiftedDoubleWords(by counts: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_ushl_doublewords(vector, counts.vector))
        #else
        // Unsafe: the bits of one vector as another's, there and back. Safe: both are 16 bytes, of which every pattern is valid.
        var words = unsafe unsafeBitCast(vector, to: SIMD2<UInt64>.self)
        for lane in 0..<2 { words[lane] = words[lane] << Int(Int8(bitPattern: counts.vector[lane &* 8])) }
        return unsafe Self(unsafeBitCast(words, to: SIMD16<UInt8>.self))
        #endif
    }

    /// Lane by lane, the bits in the opposite order (`rbit`).
    @inlinable @inline(__always)
    var bitsReversed: Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_rbit(vector))
        #else
        Self.map(self, self) { lane, _ in
            let pairs = (lane &>> 1 & 0x55) | (lane & 0x55) &<< 1
            let fours = (pairs &>> 2 & 0x33) | (pairs & 0x33) &<< 2
            return fours &>> 4 | fours &<< 4
        }
        #endif
    }

    /// The bytes of two vectors in turn, `self`'s first: of their first halves, and of their second halves (`zip1`, `zip2`).
    @inlinable @inline(__always)
    func interleaved(with other: Self) -> (Self, Self) {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        (Self(bytes_zip1(vector, other.vector)), Self(bytes_zip2(vector, other.vector)))
        #else
        var (first, second) = (SIMD16<UInt8>(), SIMD16<UInt8>())
        for lane in 0..<8 {
            (first[lane &* 2], first[lane &* 2 &+ 1]) = (vector[lane], other.vector[lane])
            (second[lane &* 2], second[lane &* 2 &+ 1]) = (vector[lane &+ 8], other.vector[lane &+ 8])
        }
        return (Self(first), Self(second))
        #endif
    }

    /// The sums of neighbouring lanes, without a carry: `self`'s eight, then `other`'s (`addp`).
    @inlinable @inline(__always)
    func pairSums(with other: Self) -> Self {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        Self(bytes_addp(vector, other.vector))
        #else
        var result = SIMD16<UInt8>()
        for lane in 0..<8 {
            result[lane] = vector[lane &* 2] &+ vector[lane &* 2 &+ 1]
            result[lane &+ 8] = other.vector[lane &* 2] &+ other.vector[lane &* 2 &+ 1]
        }
        return Self(result)
        #endif
    }

    /// Eight sums of 16 bits with two neighbouring lanes added to each, wrapping (`uadalp`): 128 steps of any bytes fit.
    @inlinable @inline(__always)
    func pairSums(addedTo sums: SIMD8<UInt16>) -> SIMD8<UInt16> {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        // Unsafe: the bits of one vector as another's, there and back. Safe: both are 16 bytes, of which every pattern is valid.
        return unsafe unsafeBitCast(bytes_uadalp(unsafeBitCast(sums, to: SIMD16<UInt8>.self), vector), to: SIMD8<UInt16>.self)
        #else
        // Unsafe and safe as above.
        let pairs = unsafe unsafeBitCast(vector, to: SIMD8<UInt16>.self)
        return sums &+ (pairs & SIMD8(repeating: 255)) &+ (pairs &>> SIMD8(repeating: 8))
        #endif
    }

    /// The upper halves of twice the products of two numbers of 32 bits in each lane (`sqdmulh`), for numbers below 2^31: `a * b / 2^31`. With the right `b`, that's
    /// `a` divided by a constant.
    @inlinable @inline(__always)
    static func doubledProductsHigh(_ a: SIMD4<UInt32>, _ b: SIMD4<UInt32>) -> SIMD4<UInt32> {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        // Unsafe: the bits of one vector as another's, there and back. Safe: both are 16 bytes, of which every pattern is valid.
        unsafe unsafeBitCast(bytes_sqdmulh_words(unsafeBitCast(a, to: SIMD16<UInt8>.self), unsafeBitCast(b, to: SIMD16<UInt8>.self)), to: SIMD4<UInt32>.self)
        #else
        SIMD4<UInt32>(truncatingIfNeeded: (SIMD4<UInt64>(truncatingIfNeeded: a) &* SIMD4<UInt64>(truncatingIfNeeded: b)) &>> SIMD4<UInt64>(repeating: 31))
        #endif
    }

    /// As ``doubledProductsHigh(_:_:)-(SIMD4<UInt32>,_)`` with numbers of 16 bits below 2^15: `a * b / 2^15`.
    @inlinable @inline(__always)
    static func doubledProductsHigh(_ a: SIMD8<UInt16>, _ b: SIMD8<UInt16>) -> SIMD8<UInt16> {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        // Unsafe and safe as above.
        unsafe unsafeBitCast(bytes_sqdmulh_halfwords(unsafeBitCast(a, to: SIMD16<UInt8>.self), unsafeBitCast(b, to: SIMD16<UInt8>.self)), to: SIMD8<UInt16>.self)
        #else
        SIMD8<UInt16>(truncatingIfNeeded: (SIMD8<UInt32>(truncatingIfNeeded: a) &* SIMD8<UInt32>(truncatingIfNeeded: b)) &>> SIMD8<UInt32>(repeating: 15))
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
