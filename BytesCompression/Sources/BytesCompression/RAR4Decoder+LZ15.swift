internal import Bytes

// RAR 1.5 (unpack version 15): literals, lengths, and distances coded by fixed prefix tables chosen by running
// averages, with symbols ranked by adaptive lists (unrar's `Unpack15`: `ShortLZ`, `LongLZ`, `HuffDecode`,
// `GetFlagsBuf`, `CorrHuff`), flags choosing between them. A solid file continues where the last one's write-out ended.
//
// Derived from unrar's `unpack15.cpp`. The unRAR licence: "UnRAR source code may be used in any software to handle RAR
// archives without limitations free of charge, but cannot be used to develop RAR (WinRAR) compatible archiver and to
// re-create RAR compression algorithm, which is proprietary. Distribution of modified UnRAR source code in separate
// form or as a part of other software is permitted, provided that full text of this paragraph, starting from "UnRAR
// source code" words, is included in license, or in documentation if license is not available, and in source code
// comments of resulting package."

/// unrar's 1.5 decoding tables: each one's first length, its limits (`Dec…`), and its positions (`Pos…`).
struct RAR15Table {
    let start: Int
    let limits: [Int]
    let positions: [Int]

    static let l1 = RAR15Table(
        start: 2, limits: [0x8000, 0xA000, 0xC000, 0xD000, 0xE000, 0xEA00, 0xEE00, 0xF000, 0xF200, 0xF200, 0xFFFF],
        positions: [0, 0, 0, 2, 3, 5, 7, 11, 16, 20, 24, 32, 32]
    )
    static let l2 = RAR15Table(
        start: 3, limits: [0xA000, 0xC000, 0xD000, 0xE000, 0xEA00, 0xEE00, 0xF000, 0xF200, 0xF240, 0xFFFF],
        positions: [0, 0, 0, 0, 5, 7, 9, 13, 18, 22, 26, 34, 36]
    )
    static let hf0 = RAR15Table(
        start: 4, limits: [0x8000, 0xC000, 0xE000, 0xF200, 0xF200, 0xF200, 0xF200, 0xF200, 0xFFFF],
        positions: [0, 0, 0, 0, 0, 8, 16, 24, 33, 33, 33, 33, 33]
    )
    static let hf1 = RAR15Table(
        start: 5, limits: [0x2000, 0xC000, 0xE000, 0xF000, 0xF200, 0xF200, 0xF7E0, 0xFFFF],
        positions: [0, 0, 0, 0, 0, 0, 4, 44, 60, 76, 80, 80, 127]
    )
    static let hf2 = RAR15Table(
        start: 5, limits: [0x1000, 0x2400, 0x8000, 0xC000, 0xFA00, 0xFFFF, 0xFFFF, 0xFFFF],
        positions: [0, 0, 0, 0, 0, 0, 2, 7, 53, 117, 233, 0, 0]
    )
    static let hf3 = RAR15Table(
        start: 6, limits: [0x800, 0x2400, 0xEE00, 0xFE80, 0xFFFF, 0xFFFF, 0xFFFF],
        positions: [0, 0, 0, 0, 0, 0, 0, 2, 16, 218, 251, 0, 0]
    )
    static let hf4 = RAR15Table(
        start: 8, limits: [0xFF00, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF], positions: [0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 0, 0, 0]
    )
    /// `ShortLZ`'s codes: lengths and patterns, for short averages (1) and long (2).
    static let shortLengths1 = [1, 3, 4, 4, 5, 6, 7, 8, 8, 4, 4, 5, 6, 6, 4, 0]
    static let shortXor1 = [0, 0xA0, 0xD0, 0xE0, 0xF0, 0xF8, 0xFC, 0xFE, 0xFF, 0xC0, 0x80, 0x90, 0x98, 0x9C, 0xB0, 0]
    static let shortLengths2 = [2, 3, 3, 3, 4, 4, 5, 6, 6, 4, 4, 5, 6, 6, 4, 0]
    static let shortXor2 = [0, 0x40, 0x60, 0xA0, 0xD0, 0xE0, 0xF0, 0xF8, 0xFC, 0xC0, 0x80, 0x90, 0x98, 0x9C, 0xB0, 0]
}

extension RAR4Decoder {
    /// unrar's `UnpInitData15` (and `InitHuff` for a new stream).
    mutating func resetLegacy15(solid: Bool) {
        if !solid {
            legacy.averagePlaceB = 0
            legacy.averageLength1 = 0
            legacy.averageLength2 = 0
            legacy.averageLength3 = 0
            legacy.huffmanCount = 0
            legacy.buffer60 = 0
            legacy.averagePlace = 0x3500
            legacy.maximumDistance3 = 0x2001
            legacy.huffmanBias = 0x80
            legacy.lzBias = 0x80
            for index in 0..<256 {
                legacy.set[index] = UInt16(index &<< 8)
                legacy.setB[index] = UInt16(index &<< 8)
                legacy.setA[index] = UInt16(index)
                legacy.setC[index] = UInt16(((~index &+ 1) & 0xFF) &<< 8)
            }
            legacy.place = InlineArray(repeating: 0)
            legacy.placeB = InlineArray(repeating: 0)
            legacy.placeC = InlineArray(repeating: 0)
            Self.correct(&legacy.setB, &legacy.placeB)
        }
        legacy.flagCount = 0
        legacy.flags = 0
        legacy.stMode = false
        legacy.lengthCount = 0
        // unrar reads the first flags before its loop, if the file isn't empty.
        legacy.flagsPending = legacy.left >= 0
    }

    /// unrar's `CorrHuff`.
    static func correct(_ set: inout InlineArray<256, UInt16>, _ place: inout InlineArray<256, UInt8>) {
        var index = 0
        for rank in (0...7).reversed() {
            for _ in 0..<32 {
                set[index] = (set[index] & ~0xFF) | UInt16(rank)
                index &+= 1
            }
        }
        place = InlineArray(repeating: 0)
        for rank in (0...6).reversed() {
            place[rank] = UInt8((7 &- rank) &* 32)
        }
    }

    /// unrar's `fgetbits`: the next 16 bits.
    @inline(__always)
    mutating func peek15() -> Int {
        // Unsafe: the staging area. Safe: the reader stays before the read border plus the staging slack.
        unsafe bits.refill(from: staging)
        return Int(bits.peek(bitCount: 16))
    }

    /// unrar's `DecodeNum` on the next 16 bits.
    mutating func number15(_ table: RAR15Table) -> Int {
        let value = peek15() & 0xFFF0
        var start = table.start, index = 0
        while table.limits[index] <= value {
            start &+= 1
            index &+= 1
        }
        bits.consume(bitCount: start)
        return ((value &- (index > 0 ? table.limits[index &- 1] : 0)) >> (16 &- start)) &+ table.positions[start]
    }

    /// One 1.5 step: unrar's loop body after its borders.
    mutating func decode15() throws(BytesError) {
        if legacy.flagsPending {
            legacy.flagsPending = false
            readFlags15()
            legacy.flagCount = 8
            return
        }
        if legacy.stMode {
            huffman15()
            return
        }
        legacy.flagCount &-= 1
        if legacy.flagCount < 0 {
            readFlags15()
            legacy.flagCount = 7
        }
        if legacy.flags & 0x80 != 0 {
            legacy.flags &<<= 1
            if legacy.lzBias > legacy.huffmanBias { long15() } else { huffman15() }
        } else {
            legacy.flags &<<= 1
            legacy.flagCount &-= 1
            if legacy.flagCount < 0 {
                readFlags15()
                legacy.flagCount = 7
            }
            if legacy.flags & 0x80 != 0 {
                legacy.flags &<<= 1
                if legacy.lzBias > legacy.huffmanBias { huffman15() } else { long15() }
            } else {
                legacy.flags &<<= 1
                short15()
            }
        }
    }

    /// unrar's `CopyString15`: a distance of 0, past the window, or before the stream's start gives zeros.
    mutating func copy15(distance: Int, length: Int) {
        legacy.left &-= length
        // unrar's distances are unsigned: -1 (none yet) is past any window.
        let distance = Int(UInt32(truncatingIfNeeded: distance))
        copyString(length: length, distance: distance == 0 ? Int.max : distance)
    }

    /// The distance into the ring, and the last match.
    @inline(__always)
    mutating func remember15(distance: Int, length: Int) {
        legacy.oldDistances[legacy.oldPointer] = distance
        legacy.oldPointer = (legacy.oldPointer &+ 1) & 3
        legacy.lastLength = length
        legacy.lastDistance = distance
    }

    /// `ShortLZ`'s code length at `index` (`GetShortLen1`/`GetShortLen2`: one entry is `Buf60 + 3`).
    static func shortLength(_ index: Int, low: Bool, buffer60: Int) -> Int {
        if index == (low ? 1 : 3) { return buffer60 &+ 3 }
        return low ? RAR15Table.shortLengths1[index] : RAR15Table.shortLengths2[index]
    }

    /// unrar's `ShortLZ`.
    mutating func short15() {
        legacy.huffmanCount = 0
        var field = peek15()
        if legacy.lengthCount == 2 {
            bits.consume(bitCount: 1)
            if field >= 0x8000 {
                copy15(distance: legacy.lastDistance, length: legacy.lastLength)
                return
            }
            field = (field &<< 1) & 0xFFFF
            legacy.lengthCount = 0
        }
        field >>= 8
        let low = legacy.averageLength1 < 37, buffer60 = legacy.buffer60
        var length = 0
        // unrar's search ends by 14 on its tables; 15 (a 0-bit code) stops one that doesn't.
        while length < 15 {
            let pattern = low ? RAR15Table.shortXor1[length] : RAR15Table.shortXor2[length]
            if (field ^ pattern) & ~(0xFF >> Self.shortLength(length, low: low, buffer60: buffer60)) & 0xFF == 0 { break }
            length &+= 1
        }
        bits.consume(bitCount: Self.shortLength(length, low: low, buffer60: buffer60))
        if length >= 9 {
            if length == 9 {
                legacy.lengthCount &+= 1
                copy15(distance: legacy.lastDistance, length: legacy.lastLength)
                return
            }
            if length == 14 {
                legacy.lengthCount = 0
                let longLength = number15(.l2) &+ 5
                let distance = (peek15() >> 1) | 0x8000
                bits.consume(bitCount: 15)
                legacy.lastLength = longLength
                legacy.lastDistance = distance
                copy15(distance: distance, length: longLength)
                return
            }
            legacy.lengthCount = 0
            let saved = length
            // unrar's `uint`: -1 (none yet) is 0xFFFFFFFF, which the length adjustments count as far.
            let distance = Int(UInt32(truncatingIfNeeded: legacy.oldDistances[(legacy.oldPointer &- (length &- 9)) & 3]))
            length = number15(.l1) &+ 2
            if length == 0x101 && saved == 10 {
                legacy.buffer60 ^= 1
                return
            }
            if distance > 256 { length &+= 1 }
            if distance >= legacy.maximumDistance3 { length &+= 1 }
            remember15(distance: distance, length: length)
            copy15(distance: distance, length: length)
            return
        }
        legacy.lengthCount = 0
        legacy.averageLength1 &+= length
        legacy.averageLength1 &-= legacy.averageLength1 >> 4
        var place = number15(.hf2) & 0xFF
        var distance = Int(legacy.setA[place])
        place &-= 1
        if place != -1 {
            legacy.setA[place &+ 1] = legacy.setA[place]
            legacy.setA[place] = UInt16(distance)
        }
        length &+= 2
        distance &+= 1
        remember15(distance: distance, length: length)
        copy15(distance: distance, length: length)
    }

    /// unrar's `LongLZ`.
    mutating func long15() {
        legacy.huffmanCount = 0
        legacy.lzBias &+= 16
        if legacy.lzBias > 0xFF {
            legacy.lzBias = 0x90
            legacy.huffmanBias >>= 1
        }
        let oldAverage2 = legacy.averageLength2
        var length: Int
        if legacy.averageLength2 >= 122 {
            length = number15(.l2)
        } else if legacy.averageLength2 >= 64 {
            length = number15(.l1)
        } else {
            let field = peek15()
            if field < 0x100 {
                length = field
                bits.consume(bitCount: 16)
            } else {
                length = 0
                while (field &<< length) & 0x8000 == 0 {
                    length &+= 1
                }
                bits.consume(bitCount: length &+ 1)
            }
        }
        legacy.averageLength2 &+= length
        legacy.averageLength2 &-= legacy.averageLength2 >> 5
        let place: Int = if legacy.averagePlaceB > 0x28FF {
            number15(.hf2)
        } else if legacy.averagePlaceB > 0x6FF {
            number15(.hf1)
        } else {
            number15(.hf0)
        }
        legacy.averagePlaceB &+= place
        legacy.averagePlaceB &-= legacy.averagePlaceB >> 8
        var distance: Int, newPlace: Int
        while true {
            distance = Int(legacy.setB[place & 0xFF])
            newPlace = Int(legacy.placeB[distance & 0xFF])
            legacy.placeB[distance & 0xFF] &+= 1
            distance &+= 1
            guard distance & 0xFF == 0 else { break }
            Self.correct(&legacy.setB, &legacy.placeB)
        }
        legacy.setB[place & 0xFF] = legacy.setB[newPlace]
        legacy.setB[newPlace] = UInt16(truncatingIfNeeded: distance)
        distance = ((distance & 0xFF00) | (peek15() >> 8)) >> 1
        bits.consume(bitCount: 7)
        let oldAverage3 = legacy.averageLength3
        if length != 1 && length != 4 {
            if length == 0 && distance <= legacy.maximumDistance3 {
                legacy.averageLength3 &+= 1
                legacy.averageLength3 &-= legacy.averageLength3 >> 8
            } else if legacy.averageLength3 > 0 {
                legacy.averageLength3 &-= 1
            }
        }
        length &+= 3
        if distance >= legacy.maximumDistance3 { length &+= 1 }
        if distance <= 256 { length &+= 8 }
        legacy.maximumDistance3 = oldAverage3 > 0xB0 || legacy.averagePlace >= 0x2A00 && oldAverage2 < 0x40 ? 0x7F00 : 0x2001
        remember15(distance: distance, length: length)
        copy15(distance: distance, length: length)
    }

    /// unrar's `HuffDecode`.
    mutating func huffman15() {
        let field = peek15()
        var place: Int = if legacy.averagePlace > 0x75FF {
            number15(.hf4)
        } else if legacy.averagePlace > 0x5DFF {
            number15(.hf3)
        } else if legacy.averagePlace > 0x35FF {
            number15(.hf2)
        } else if legacy.averagePlace > 0x0DFF {
            number15(.hf1)
        } else {
            number15(.hf0)
        }
        place &= 0xFF
        if legacy.stMode {
            if place == 0 && field > 0xFFF { place = 0x100 }
            place &-= 1
            if place == -1 {
                let next = peek15()
                bits.consume(bitCount: 1)
                if next & 0x8000 != 0 {
                    legacy.huffmanCount = 0
                    legacy.stMode = false
                    return
                }
                let length = next & 0x4000 != 0 ? 4 : 3
                bits.consume(bitCount: 1)
                var distance = number15(.hf2)
                distance = (distance &<< 5) | (peek15() >> 11)
                bits.consume(bitCount: 5)
                copy15(distance: distance, length: length)
                return
            }
        } else {
            let count = legacy.huffmanCount
            legacy.huffmanCount &+= 1
            if count >= 16 && legacy.flagCount == 0 { legacy.stMode = true }
        }
        legacy.averagePlace &+= place
        legacy.averagePlace &-= legacy.averagePlace >> 8
        legacy.huffmanBias &+= 16
        if legacy.huffmanBias > 0xFF {
            legacy.huffmanBias = 0x90
            legacy.lzBias >>= 1
        }
        // Unsafe: a byte into the window. Safe: `position` < `windowSize` (`decodeLegacy` wrapped it).
        unsafe windowBase.storeBytes(of: UInt8(truncatingIfNeeded: legacy.set[place] >> 8), toByteOffset: position, as: UInt8.self)
        position &+= 1
        legacy.left &-= 1
        var current: Int, newPlace: Int
        while true {
            current = Int(legacy.set[place])
            newPlace = Int(legacy.place[current & 0xFF])
            legacy.place[current & 0xFF] &+= 1
            current &+= 1
            guard current & 0xFF > 0xA1 else { break }
            Self.correct(&legacy.set, &legacy.place)
        }
        legacy.set[place] = legacy.set[newPlace]
        legacy.set[newPlace] = UInt16(truncatingIfNeeded: current)
    }

    /// unrar's `GetFlagsBuf`.
    mutating func readFlags15() {
        let place = number15(.hf2)
        // unrar: a place past the list keeps the last flags.
        guard place < 256 else { return }
        var flags: Int, newPlace: Int
        while true {
            flags = Int(legacy.setC[place])
            legacy.flags = flags >> 8
            newPlace = Int(legacy.placeC[flags & 0xFF])
            legacy.placeC[flags & 0xFF] &+= 1
            flags &+= 1
            if flags & 0xFF != 0 { break }
            Self.correct(&legacy.setC, &legacy.placeC)
        }
        legacy.setC[place] = legacy.setC[newPlace]
        legacy.setC[newPlace] = UInt16(truncatingIfNeeded: flags)
    }
}
