//
//  Orientation.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes

/// How an image is to be turned and mirrored to be upright, numbered as in Exif: where its first row and first column belong.
public enum Orientation: UInt8, Hashable, Sendable, CaseIterable {
    /// As it's stored.
    case up = 1
    /// Mirrored, left to right.
    case upMirrored = 2
    /// Turned by half.
    case down = 3
    /// Mirrored, top to bottom.
    case downMirrored = 4
    /// Mirrored along the diagonal from the top left: rows are columns.
    case leftMirrored = 5
    /// To be turned clockwise by a quarter: the first row is the right column.
    case right = 6
    /// Mirrored along the diagonal from the top right.
    case rightMirrored = 7
    /// To be turned counterclockwise by a quarter: the first row is the left column.
    case left = 8

    /// Whether width and height change places.
    public var isQuarterTurn: Bool { rawValue >= 5 }

    /// Whether going right in the file goes left (or up) in the output, and whether going down goes up (or left).
    var isColumnReversed: Bool { self == .upMirrored || self == .down || self == .rightMirrored || self == .left }
    var isRowReversed: Bool { self == .down || self == .downMirrored || self == .right || self == .rightMirrored }
}

extension Orientation {
    /// The orientation in Exif data: a TIFF header, and a directory with the tag 0x0112 in it.
    ///
    /// - Returns: `nil` if it says nothing, or nothing that can be right. Nothing beyond the first directory is looked at.
    init?(exif: RawSpan) {
        guard let order = try? PNGChunk.word(exif, at: 0), order == 0x4949_2A00 || order == 0x4D4D_002A else { return nil }
        let isLittle = order == 0x4949_2A00
        func half(_ position: Int) -> Int? {
            guard let first = try? PNGChunk.byte(exif, at: position), let second = try? PNGChunk.byte(exif, at: position &+ 1) else { return nil }
            return isLittle ? Int(second) << 8 | Int(first) : Int(first) << 8 | Int(second)
        }
        guard let word = try? PNGChunk.word(exif, at: 4) else { return nil }
        // 32 bits: nothing below overflows.
        let directory = Int(isLittle ? word.byteSwapped : word)
        guard directory >= 8, let count = half(directory) else { return nil }
        for index in 0..<min(count, exif.byteCount / 12) {
            let entry = directory + 2 + index * 12
            guard let tag = half(entry) else { return nil }
            guard tag == 0x0112 else { continue }
            // One number of 16 bits: it's in the entry itself.
            guard half(entry + 2) == 3, half(entry + (isLittle ? 4 : 6)) == 1, half(entry + (isLittle ? 6 : 4)) == 0, let value = half(entry + 8), value <= 8, let orientation = Self(rawValue: UInt8(value)) else { return nil }
            self = orientation
            return
        }
        return nil
    }
}

public extension PNGInfo {
    /// How the image is to be turned, by its Exif data (`eXIf`): ``Orientation/up`` if it has none that says so.
    ///
    /// The specification has programs that turn images update or remove this; the ones that don't are why nothing is turned unless `decode` is told to.
    ///
    /// - Parameter file: The file this was read from.
    func orientation(of file: RawSpan) -> Orientation {
        guard let exif, exif.upperBound <= file.byteCount else { return .up }
        return Orientation(exif: file.extracting(exif)) ?? .up
    }

    /// The image's size when it's upright: pixels in a row, and rows.
    func size(_ orientation: Orientation) -> (width: Int, height: Int) { orientation.isQuarterTurn ? (height, width) : (width, height) }
}

/// Where a file's pixels go in the output, in bytes from its start.
struct Placement {
    /// The file's first pixel's place.
    var origin: Int
    /// From a pixel to the one on its right in the file, and from a row to the next.
    var column: Int
    var row: Int

    init(_ info: PNGInfo, _ orientation: Orientation, pixelByteCount: Int, stride: Int) {
        let (across, down) = orientation.isQuarterTurn ? (stride, pixelByteCount) : (pixelByteCount, stride)
        column = orientation.isColumnReversed ? -across : across
        row = orientation.isRowReversed ? -down : down
        origin = (orientation.isColumnReversed ? (info.width &- 1) &* across : 0) &+ (orientation.isRowReversed ? (info.height &- 1) &* down : 0)
    }

    /// Puts pixels that follow each other at places `step` bytes apart.
    ///
    /// Unsafe: addresses without bounds. `line` has `count` pixels of `size` bytes, `target` room at each place.
    static func scatter(_ line: UnsafeRawPointer, to target: UnsafeMutableRawPointer, count: Int, size: Int, step: Int) {
        // Unsafe and safe as said above, all of it.
        switch size {
        case 1: unsafe scatter(line, target, count, step, UInt8.self)
        case 2: unsafe scatter(line, target, count, step, UInt16.self)
        case 4: unsafe scatter(line, target, count, step, UInt32.self)
        case 8: unsafe scatter(line, target, count, step, UInt64.self)
        case 3: unsafe scatter(line, target, count, step, UInt16.self, UInt8.self)
        default: unsafe scatter(line, target, count, step, UInt32.self, UInt16.self)
        }
    }

    @inline(__always)
    private static func scatter<T: BitwiseCopyable>(_ line: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ count: Int, _ step: Int, _: T.Type) {
        let size = MemoryLayout<T>.size
        for pixel in 0..<count {
            // Unsafe and safe as above.
            unsafe target.storeBytes(of: line.loadUnaligned(fromByteOffset: pixel &* size, as: T.self), toByteOffset: pixel &* step, as: T.self)
        }
    }

    /// Pixels of an odd size, in two parts.
    @inline(__always)
    private static func scatter<First: BitwiseCopyable, Second: BitwiseCopyable>(
        _ line: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ count: Int, _ step: Int, _: First.Type, _: Second.Type
    ) {
        let (first, size) = (MemoryLayout<First>.size, MemoryLayout<First>.size &+ MemoryLayout<Second>.size)
        for pixel in 0..<count {
            // Unsafe and safe as above.
            unsafe target.storeBytes(of: line.loadUnaligned(fromByteOffset: pixel &* size, as: First.self), toByteOffset: pixel &* step, as: First.self)
            unsafe target.storeBytes(
                of: line.loadUnaligned(fromByteOffset: pixel &* size &+ first, as: Second.self), toByteOffset: pixel &* step &+ first, as: Second.self
            )
        }
    }

    /// Rows that become columns: `rows` of them, `stride` bytes apart, to the output from the place of the first one's first pixel.
    ///
    /// Unsafe: addresses without bounds. Each row has `width` pixels, `target` room for them by ``column`` and ``row``, which is `size` or less than nothing by that.
    @inline(never)
    func transpose(_ band: UnsafeRawPointer, stride: Int, to target: UnsafeMutableRawPointer, width: Int, rows: Int, size: Int) {
        // Unsafe and safe as said above, all of it.
        var x = 0
        if size == 4 {
            // Squares of 4: a register for each row, and one for each column.
            let isReversed = row < 0
            while x &+ 4 <= width {
                var y = 0
                while y &+ 4 <= rows {
                    let from = unsafe band + y &* stride + x &* 4
                    @inline(__always)
                    func load(_ row: Int) -> SIMD4<UInt32> { unsafe from.loadUnaligned(fromByteOffset: row &* stride, as: SIMD4<UInt32>.self) }
                    let (a, b, c, d) = (load(0), load(1), load(2), load(3))
                    let (lowAC, highAC) = (SIMD4(a.x, c.x, a.y, c.y), SIMD4(a.z, c.z, a.w, c.w))
                    let (lowBD, highBD) = (SIMD4(b.x, d.x, b.y, d.y), SIMD4(b.z, d.z, b.w, d.w))
                    let to = unsafe target + x &* column + (isReversed ? y &+ 3 : y) &* row
                    @inline(__always)
                    func store(_ index: Int, _ pixels: SIMD4<UInt32>) {
                        let pixels = isReversed ? SIMD4(pixels.w, pixels.z, pixels.y, pixels.x) : pixels
                        unsafe to.storeBytes(of: pixels, toByteOffset: index &* column, as: SIMD4<UInt32>.self)
                    }
                    store(0, SIMD4(lowAC.x, lowBD.x, lowAC.y, lowBD.y))
                    store(1, SIMD4(lowAC.z, lowBD.z, lowAC.w, lowBD.w))
                    store(2, SIMD4(highAC.x, highBD.x, highAC.y, highBD.y))
                    store(3, SIMD4(highAC.z, highBD.z, highAC.w, highBD.w))
                    y &+= 4
                }
                while y < rows {
                    unsafe Self.scatter(band + y &* stride + x &* 4, to: target + x &* column + y &* row, count: 4, size: 4, step: column)
                    y &+= 1
                }
                x &+= 4
            }
        }
        // By columns of 16: as many of the output's rows at a time.
        while x < width {
            let count = min(16, width &- x)
            for y in 0..<rows {
                unsafe Self.scatter(band + y &* stride + x &* size, to: target + x &* column + y &* row, count: count, size: size, step: column)
            }
            x &+= count
        }
    }
}
