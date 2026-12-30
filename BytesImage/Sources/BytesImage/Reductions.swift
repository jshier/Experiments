//
//  Reductions.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes

/// What a file can do without and still have the same pixels: found in a pass over all of them, before anything is written.
///
/// Unsafe throughout: addresses without bounds. ``PNGEncoder`` checks that the rows are there.
struct Reduction {
    /// What the file will have.
    var type: PNGInfo.ColorType
    var depth: Int
    /// Colors of a palette.
    var colorCount = 0
    var isOpaque: Bool

    init(_ layout: PixelLayout) {
        type = switch layout.channels {
        case .gray: .gray
        case .grayAlpha: .grayAlpha
        case .rgb: .rgb
        case .rgba, .bgra: .rgba
        }
        depth = layout.depth.rawValue
        isOpaque = !layout.channels.hasAlpha
    }

    /// Bytes for ``findColors(_:width:height:stride:layout:storage:)``: the places, the colors, and the same as the file has them, with room after both.
    static var storageByteCount: Int { RowReader.Colors.byteCount &+ 2 &* (1024 &+ 64) }
    static var listOffset: Int { RowReader.Colors.byteCount }
    static var plainOffset: Int { listOffset &+ 1024 &+ 64 }

    /// How far from its first place a color may be, before there's no palette for an image: the 256 that a palette has fill a quarter of the places, so they're a few away, unless somebody chose them to be in each other's way.
    private static var mostSteps: Int { 32 }

    /// Looks for what `wanted` allows: alpha that's opaque everywhere, colors that are all grays, and 16 bits that are 8 bits times 257.
    ///
    /// - Throws: ``BytesError/insufficientData`` if the signal said to stop.
    @unsafe @inline(never)
    mutating func find(
        _ wanted: PNGEncoder.Reductions, _ pixels: UnsafeRawPointer, width: Int, height: Int, stride: Int, layout: PixelLayout, stopping signal: StopSignal?
    ) throws(BytesError) {
        let size = layout.bytesPerPixel, channels = layout.channels.count, sample = layout.depth.rawValue / 8
        let step = 16 / size &* size
        // Which bytes are alphas, and colors; and for each its green's, and the other half of its sample.
        var alphaMask = SIMD16<UInt8>.zero, colorMask = SIMD16<UInt8>.zero
        var greens = SIMD16<UInt8>.zero, halves = SIMD16<UInt8>.zero
        for byte in 0..<step {
            let (pixel, inside) = (byte / size, byte % size)
            let isAlpha = layout.channels.hasAlpha && inside / sample == channels &- 1
            if isAlpha { alphaMask[byte] = 255 } else { colorMask[byte] = 255 }
            greens[byte] = UInt8(pixel &* size &+ (channels > 2 ? sample : 0) &+ inside % sample)
            halves[byte] = UInt8(sample == 2 ? byte ^ 1 : byte)
        }
        var mayBeOpaque = layout.channels.hasAlpha && wanted.contains(.opaqueAlpha)
        var mayBeGray = channels > 2 && wanted.contains(.gray)
        var mayBeShallow = sample == 2 && wanted.contains(.depth)
        var notOpaque = SIMD16<UInt8>.zero, colored = SIMD16<UInt8>.zero, deep = SIMD16<UInt8>.zero
        @inline(__always)
        func add(_ bytes: SIMD16<UInt8>, _ mask: SIMD16<UInt8>, _ notOpaque: inout SIMD16<UInt8>, _ colored: inout SIMD16<UInt8>, _ deep: inout SIMD16<UInt8>) {
            notOpaque |= ~bytes & alphaMask & mask
            colored |= (bytes ^ ByteLanes(greens).lookup(in: bytes)) & colorMask & mask
            deep |= (bytes ^ ByteLanes(halves).lookup(in: bytes)) & (colorMask | alphaMask) & mask
        }
        var row = 0
        // Premultiplied samples say nothing of the depth unless they're opaque: that's needed to the end.
        while row < height, mayBeOpaque || mayBeGray || mayBeShallow {
            if row & 15 == 0, let signal, signal.isStopped { throw .insufficientData }
            // Unsafe and safe as the type says: 16 bytes are read where the row has them.
            var from = unsafe pixels + row &* stride
            var remaining = width &* size
            let ones = SIMD16<UInt8>(repeating: 255)
            while remaining >= 16 {
                unsafe add(from.loadUnaligned(as: SIMD16<UInt8>.self), ones, &notOpaque, &colored, &deep)
                unsafe from += step
                remaining &-= step
            }
            if remaining > 0 {
                let places = SIMD16<UInt8>(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)
                let mask = ByteLanes(places).isAtMost(ByteLanes(SIMD16(repeating: UInt8(remaining)))).vector
                unsafe add(RowReader.partial(from, remaining), mask, &notOpaque, &colored, &deep)
            }
            if notOpaque != .zero { mayBeOpaque = false }
            if colored != .zero { mayBeGray = false }
            if deep != .zero || layout.isPremultiplied && notOpaque != .zero { mayBeShallow = false }
            row &+= 1
        }
        if mayBeOpaque { isOpaque = true }
        if mayBeShallow { depth = 8 }
        type = switch (channels > 2 && !mayBeGray, isOpaque) {
        case (true, true): .rgb
        case (true, false): .rgba
        case (false, true): .gray
        case (false, false): .grayAlpha
        }
    }

    /// Looks up what has few colors: makes a palette if there are at most 256, and the file would be smaller with it before it's compressed: those that aren't opaque first, as `tRNS` ends with the last of them.
    /// Grays of 1, 2, or 4 bits need none.
    ///
    /// Pixels of less than 8 bits are in no filter's way, nor in a run's: ``RunCoder`` makes larger files of grays so (drawings half as large again), and only DEFLATE's levels get them.
    ///
    /// - Parameter storage: ``storageByteCount`` bytes: the colors' places for ``RowReader``, and at ``plainOffset`` the palette as red, green, blue, and alpha.
    /// - Throws: ``BytesError/insufficientData`` if the signal said to stop.
    @unsafe
    mutating func findColors(
        _ wanted: PNGEncoder.Reductions, _ pixels: UnsafeRawPointer, width: Int, height: Int, stride: Int, layout: PixelLayout, compression: PNGEncoder.Compression,
        storage: UnsafeMutableRawPointer, stopping signal: StopSignal?
    ) throws(BytesError) {
        let isColor = type == .rgb || type == .rgba
        // An image that's given as grays stays one, for those who read it as grays.
        let mayHavePalette = wanted.contains(.palette) && layout.channels.count > 2
        let mayBeShallow = type == .gray && wanted.contains(.depth)
        guard depth == 8, layout.depth == .eight, mayHavePalette || mayBeShallow else { return }
        if !isColor { guard case .level = compression else { return } }
        // (Grays gain only below 8 bits.)
        let most = type == .gray ? 16 : 256
        // Unsafe and safe as the type says, and the storage has room for 256 colors.
        let places = unsafe RowReader.Colors(storage)
        unsafe places.entries.update(repeating: 0, count: RowReader.Colors.placeCount)
        let list = unsafe storage + Self.listOffset, plain = unsafe storage + Self.plainOffset
        let size = layout.bytesPerPixel
        var count = 0
        for row in 0..<height {
            if row & 15 == 0, let signal, signal.isStopped { throw .insufficientData }
            let from = unsafe pixels + row &* stride
            var last: UInt32?
            for pixel in 0..<width {
                let color = unsafe RowReader.color(from + pixel &* size, size)
                if color == last { continue }
                last = color
                let place = places.place(of: color)
                guard unsafe places.entries[place] == 0 else { continue }
                guard count < most, (place &- RowReader.Colors.firstPlace(of: color)) & (RowReader.Colors.placeCount &- 1) <= Self.mostSteps else { return }
                unsafe places.keys[place] = color
                count &+= 1
                unsafe places.entries[place] = UInt32(count)
                withUnsafeBytes(of: color.littleEndian) { unsafe (list + (count &- 1) &* size).copyMemory(from: $0.baseAddress.unsafelyUnwrapped, byteCount: size) }
            }
        }
        if mayBeShallow {
            // Grays whose bits say the same thing again and again: 0 and 255 have 1, all that are 85 times something 2, and 17 times 4.
            let green = layout.channels.count > 2 ? 1 : 0
            let grays = (0..<count).lazy.map { unsafe Int(list.load(fromByteOffset: $0 &* size &+ green, as: UInt8.self)) }
            if let bits = [1, 2, 4].first(where: { bits in grays.allSatisfy { $0 % (255 / (1 &<< bits &- 1)) == 0 } }) {
                for place in 0..<RowReader.Colors.placeCount {
                    let entry = unsafe Int(places.entries[place])
                    if entry != 0 { unsafe places.entries[place] = UInt32(grays[entry &- 1] / (255 / (1 &<< bits &- 1))) &+ 1 }
                }
                depth = bits
                return
            }
        }
        guard mayHavePalette else { return }
        let bits = count <= 2 ? 1 : count <= 4 ? 2 : count <= 16 ? 4 : 8
        let channels = type.channelCount
        guard PNGInfo.packedByteCount(width, bits) &* height &+ 3 &* count &+ 24 < width &* height &* channels else { return }

        // As red, green, blue, and alpha; those of an image without alpha are opaque.
        if layout.channels.hasAlpha {
            // (Divided, if it has to be, beside the list: 256 colors of 4 bytes, and the slack.)
            let reader = RowReader(layout, width: count, to: .rgba, depth: 8)
            unsafe reader.read(list, to: plain, plain: list, colors: nil)
        } else {
            for color in 0..<count {
                let pixel = unsafe RowReader.color(list + color &* size, size) | 0xFF00_0000
                unsafe plain.storeBytes(of: pixel.littleEndian, toByteOffset: color &* 4, as: UInt32.self)
            }
        }
        // Those that aren't opaque go to the front: each changes places with the first that is.
        var front = 0
        let colors = unsafe plain.assumingMemoryBound(to: UInt32.self)
        var order = InlineArray<256, UInt8>(repeating: 0)
        for color in 0..<count { order[color] = UInt8(color) }
        for color in 0..<count where unsafe UInt32(littleEndian: colors[color]) &>> 24 != 255 {
            unsafe swap(&colors[color], &colors[front])
            order.swapAt(color, front)
            front &+= 1
        }
        var indexes = InlineArray<256, UInt8>(repeating: 0)
        for place in 0..<count { indexes[Int(order[place])] = UInt8(place) }
        for place in 0..<RowReader.Colors.placeCount {
            let entry = unsafe places.entries[place]
            if entry != 0 { unsafe places.entries[place] = UInt32(indexes[Int(entry) &- 1]) &+ 1 }
        }
        (type, depth, colorCount) = (.palette, bits, count)
    }
}
