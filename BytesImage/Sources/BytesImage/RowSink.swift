//
//  RowSink.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes

extension PNGDecoder {
    /// Where inflated data goes: a group of rows at a time is unfiltered, converted, and written to the image, pass by pass.
    ///
    /// Unsafe to make: it holds the output's address. Whoever makes it keeps the output for itself as long as it's used.
    @safe
    struct RowSink: ~Copyable {
        private let info: PNGInfo
        private let layout: Layout
        private let rows: RawStorage
        private let conversion: PixelConversion
        private let table: UnsafeMutablePointer<UInt32>
        private let format: PixelFormat
        private let output: UnsafeMutableRawPointer
        private let outputStride: Int
        /// Where the file's pixels go, and whether a row of them stays a row in its order.
        private let placement: Placement
        private let isInOrder: Bool
        /// Whether rows become columns, and how many of them wait for that in the band.
        private let isTurned: Bool
        private var bandCount = 0
        private let pixelByteCount: Int
        private let passes: InlineArray<7, Pass>
        private var index = -1
        private var pass = Pass()
        /// A row's bytes in the pass, without its filter's.
        private var rowByteCount = 0
        /// Whether the pass has every pixel of its rows, as the last one does. (Below 8 bits they'd bring the bits after the last one.)
        private var isWholePass = false
        /// The pass' next row.
        private var y = 0

        /// - Parameters:
        ///   - rows: `layout`'s storage.
        ///   - table: The conversion's, in it.
        ///   - output: The image's first row, with room for all of them, `outputStride` bytes apart.
        @unsafe
        init(
            _ info: PNGInfo, _ layout: Layout, _ rows: RawStorage, _ conversion: PixelConversion, _ table: UnsafeMutablePointer<UInt32>, _ format: PixelFormat,
            to output: UnsafeMutableRawPointer, stride outputStride: Int, orientation: Orientation
        ) {
            self.info = info
            self.layout = layout
            self.rows = rows
            self.conversion = conversion
            unsafe self.table = table
            self.format = format
            unsafe self.output = output
            self.outputStride = outputStride
            pixelByteCount = max(info.bitsPerPixel &>> 3, 1)
            placement = Placement(info, orientation, pixelByteCount: conversion.pixelByteCount, stride: outputStride)
            isInOrder = orientation == .up || orientation == .downMirrored
            isTurned = orientation.isQuarterTurn
            passes = Pass.all(of: info)
            if info.isInterlaced, format == .native, info.bitsPerPixel < 8 {
                // The passes fill in pixels; what's left of a row's last byte is zeros.
                let used = info.rowByteCount(as: format)
                for y in 0..<info.height {
                    // Unsafe: an address in the output. Safe: it has room for every row (the caller's rule).
                    unsafe output.storeBytes(of: 0, toByteOffset: y &* outputStride &+ used &- 1, as: UInt8.self)
                }
            }
            beginPass()
        }

        /// The bytes of all rows, and their filters.
        static func byteCount(_ info: PNGInfo) -> Int {
            let passes = Pass.all(of: info)
            var total = 0
            for index in passes.indices where passes[index].width > 0 {
                total &+= passes[index].height &* (PNGInfo.packedByteCount(passes[index].width, info.bitsPerPixel) &+ 1)
            }
            return total
        }

        var isComplete: Bool { index == 7 }
        /// How many of the image's rows are whole, from the first on.
        var completeRowCount: Int { isComplete ? info.height : info.isInterlaced ? 0 : y }
        /// From a row to the next, in inflated data.
        var step: Int { rowByteCount &+ 1 }
        /// The rows that are best taken next: a group, or fewer at a pass' end.
        var wantedRowCount: Int { min(layout.groupCount, pass.height &- y) }

        /// The next pass that has pixels.
        private mutating func beginPass() {
            repeat { index &+= 1 } while index < 7 && (passes[index].width == 0 || passes[index].height == 0)
            guard index < 7 else { return }
            pass = passes[index]
            rowByteCount = PNGInfo.packedByteCount(pass.width, info.bitsPerPixel)
            isWholePass = isInOrder && pass.dx == 1 && (!info.isInterlaced || format != .native || info.bitsPerPixel >= 8)
            y = 0
            // Above the first row there are zeros.
            // Unsafe: an address in the storage. Safe: a row of the layout's, with its lead and slack.
            unsafe (rows.pointer(layout.row(0) &- RowGroups.lead)).initializeMemory(as: UInt8.self, repeating: 0, count: layout.stride)
        }

        /// Takes the next rows: inflated data, ``step`` bytes each.
        ///
        /// Unsafe: an address without bounds.
        ///
        /// - Parameters:
        ///   - filtered: Where the first one's filter is. After it there have to be a whole group's bytes and `RowGroups.slack`, which may be anything after `count` rows.
        ///   - count: How many: ``wantedRowCount`` at most.
        /// - Throws: ``BytesError/invalidValue`` for a filter over 4.
        @unsafe
        mutating func take(_ filtered: UnsafeRawPointer, _ count: Int) throws(BytesError) {
            let first = try unsafe unfilter(filtered, count)
            // (All in locals: `self` is in memory, and read again for each row.)
            let (width, conversion) = (pass.width, conversion)
            let (indexes, pixels, table) = unsafe (rows.pointer(layout.indexes), rows.pointer(layout.pixels), table)
            let rowStride = pass.dy &* placement.row
            // Unsafe: addresses in the storage and the output. Safe: the rows are there with their slack, `indexes`, `pixels`, and `line` have room for a row
            // and a register's overrun; the output has room for row `y` (the initializer's rule), of which exactly the pixels are written.
            var start = unsafe output + placement.origin + pass.y &* placement.row + y &* rowStride
            var from = unsafe first.address
            if isWholePass {
                for _ in 0..<count {
                    unsafe conversion.convert(from, to: start, width: width, table: table, indexes: indexes, pixels: pixels)
                    unsafe from += first.stride
                    unsafe start += rowStride
                }
            } else if !isInOrder {
                unsafe takeTurned(from, stride: first.stride, count, table: table, indexes: indexes, pixels: pixels)
            } else {
                let line = unsafe rows.pointer(layout.line)
                let bitsPerPixel = format == .native ? info.bitsPerPixel : conversion.pixelByteCount &* 8
                for _ in 0..<count {
                    unsafe conversion.convert(from, to: line, width: width, table: table, indexes: indexes, pixels: pixels)
                    unsafe pass.scatter(line, to: start, bitsPerPixel: bitsPerPixel)
                    unsafe from += first.stride
                    unsafe start += rowStride
                }
            }
            y &+= count
            if y == pass.height { beginPass() }
        }

        /// Converts rows whose pixels go elsewhere than one after the other: to `line` and from there to their places; or, those that become columns, to a band of rows, which is turned when it's full.
        ///
        /// Unsafe as ``take(_:_:)``: `source` has `count` rows, `stride` bytes apart.
        @inline(never)
        private mutating func takeTurned(
            _ source: UnsafeRawPointer, stride: Int, _ count: Int, table: UnsafePointer<UInt32>, indexes: UnsafeMutableRawPointer, pixels: UnsafeMutableRawPointer
        ) {
            // Unsafe: addresses in the storage and the output. Safe: `line` has room for a row and a register's overrun, and the band for `bandRowCount` of them; the placement has each pixel at
            // a place of its own in the output, which has room for all.
            let size = conversion.pixelByteCount
            for row in 0..<count {
                let from = unsafe source + row &* stride
                let place = placement.origin &+ (pass.y &+ (y &+ row) &* pass.dy) &* placement.row &+ pass.x &* placement.column
                if isTurned, !info.isInterlaced {
                    unsafe conversion.convert(from, to: rows.pointer(layout.band &+ bandCount &* layout.bandStride), width: pass.width, table: table, indexes: indexes, pixels: pixels)
                    bandCount &+= 1
                    if bandCount == Layout.bandRowCount || y &+ row &+ 1 == pass.height { turnBand(end: y &+ row &+ 1) }
                } else {
                    let line = unsafe rows.pointer(layout.line)
                    unsafe conversion.convert(from, to: line, width: pass.width, table: table, indexes: indexes, pixels: pixels)
                    unsafe Placement.scatter(line, to: output + place, count: pass.width, size: size, step: pass.dx &* placement.column)
                }
            }
        }

        /// Writes the band's rows, the last of which is the one before `end`, as columns.
        private mutating func turnBand(end: Int) {
            guard bandCount > 0 else { return }
            // Unsafe and safe as `takeTurned` says.
            unsafe placement.transpose(
                rows.pointer(layout.band), stride: layout.bandStride, to: output + placement.origin + (end &- bandCount) &* placement.row, width: info.width, rows: bandCount,
                size: conversion.pixelByteCount
            )
            bandCount = 0
        }

        /// Writes what waits, if the image ends before its last row.
        mutating func finish() {
            if bandCount > 0 { turnBand(end: y) }
        }

        /// Unfilters the next `count` rows, at most a group.
        ///
        /// Unsafe as ``take(_:_:)``.
        ///
        /// - Returns: Where they are.
        /// - Throws: ``BytesError/invalidValue`` for a filter over 4.
        // (`mutating`, though it changes nothing: for a method that only reads, the compiler copied all 840 bytes of `self` at each call.)
        @unsafe
        private mutating func unfilter(_ filtered: UnsafeRawPointer, _ count: Int) throws(BytesError) -> (address: UnsafeRawPointer, stride: Int) {
            // Unsafe: addresses in data and storage. Safe: `count` rows are there, and room for a whole group and the kernels' slack (the caller's rule); the layout has a
            // group's rows, each with its lead and slack.
            var filters = SIMD16<UInt8>.zero
            var (paethCount, averageCount) = (0, 0)
            var all: UInt8 = 0
            for row in 0..<count {
                let filter = unsafe filtered.load(fromByteOffset: row &* step, as: UInt8.self)
                guard filter <= 4 else { throw .invalidValue }
                filters[row] = filter
                all |= filter
                paethCount &+= filter == 4 ? 1 : 0
                averageCount &+= filter == 3 ? 1 : 0
            }
            // The last row stays for the group after this one: in place 0 if they're done alone, where the kernel looks too.
            let above = unsafe rows.pointer(layout.row(0))
            if all == 0 {
                // None at all: they're samples already.
                unsafe above.copyMemory(from: filtered + (count &- 1) &* step + 1, byteCount: rowByteCount)
                return unsafe (filtered + 1, step)
            }
            let first = unsafe rows.pointer(layout.row(1))
            let width = rowByteCount / pixelByteCount
            let prediction = RowGroups.prediction(
                paethCount: paethCount, averageCount: averageCount, of: count, pixelByteCount: pixelByteCount, width: width
            )
            if let prediction {
                unsafe RowGroups.unfilter(
                    prediction, pixelByteCount: pixelByteCount, filtered + 1, stride: step, to: first, stride: layout.stride,
                    above: above, width: width, filters: filters
                )
            } else {
                var last = UnsafeRawPointer(above)
                for row in 0..<count {
                    let target = unsafe first + row &* layout.stride
                    unsafe Rows.unfilter(
                        filters[row], pixelByteCount: pixelByteCount, filtered + row &* step + 1, to: target, above: last, byteCount: rowByteCount
                    )
                    unsafe last = UnsafeRawPointer(target)
                }
            }
            unsafe above.copyMemory(from: first + (count &- 1) &* layout.stride, byteCount: rowByteCount)
            return (UnsafeRawPointer(first), layout.stride)
        }
    }
}
