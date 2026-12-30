//
//  RowGroups.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

package import Bytes

// Average and Paeth predict a byte from the pixel to its left, which has to be finished first: 4 and some 16 cycles for every
// pixel, one after the other, while most of the core waits. Rows don't wait for each other as much: a row can follow the one
// above it a pixel behind. So 16 rows are decoded together (8 of the pixels of 6 and 8 bytes), one pixel of each in a lane:
//
//     row 0:  … x-1   x                      A lane's left neighbour is the lane's last result; the pixel above it is the last
//     row 1:      …  x-2  x-1                result of the lane below, and the one above to the left what that was a step earlier.
//     row 2:           …  x-3  x-2           The four rows of a register take one prediction, and the four registers' run beside
//     row 3:                …  x-4  x-3      each other, since each needs only what the one before it made a step earlier.
//
// In cycles for each pixel of 4 bytes on an M1 Max: Paeth 17.6 for a row alone, 1.3 with 16; Average 3.7 and 0.6.

/// What a group's kernel predicts with: the same for all rows, or by masks whatever each row's filter says.
enum Prediction {
    case paeth, average
    /// Any filters but Average.
    case paethOrSimple
    case any
}

/// Four registers.
struct Lanes4 {
    var a, b, c, d: ByteLanes

    @inline(__always)
    init(_ a: ByteLanes, _ b: ByteLanes, _ c: ByteLanes, _ d: ByteLanes) {
        (self.a, self.b, self.c, self.d) = (a, b, c, d)
    }

    @inline(__always)
    init(repeating lanes: ByteLanes) { self.init(lanes, lanes, lanes, lanes) }
}

/// Which lanes of a register belong to rows of each filter: all ones where a row has it. None in all four is the filter None.
struct FilterMasks {
    /// Where ``RowGroups/paeth(_:_:_:)`` gets to see each neighbour. With the others zero it predicts what Sub (the left one), Up (the one
    /// above), and None (none) do.
    var left, above, corner: ByteLanes
    var average: ByteLanes

    /// - Parameters:
    ///   - filters: The filter bytes of 16 rows.
    ///   - rows: For each lane of the register, its row.
    @inline(__always)
    init(_ filters: SIMD16<UInt8>, rows: SIMD16<UInt8>) {
        let lanes = ByteLanes(ByteLanes(rows).lookup(in: filters))
        corner = lanes.isEqual(to: ByteLanes(SIMD16(repeating: 4)))
        average = lanes.isEqual(to: ByteLanes(SIMD16(repeating: 3)))
        above = ByteLanes(corner.vector | lanes.isEqual(to: ByteLanes(SIMD16(repeating: 2))).vector)
        left = ByteLanes(corner.vector | lanes.isEqual(to: ByteLanes(SIMD16(repeating: 1))).vector)
    }
}

/// The kernels: rows of filtered bytes in, rows of samples out.
///
/// Unsafe throughout: addresses without bounds. Every caller goes through ``PNGDecoder``'s buffers, whose sizes have room for what
/// the kernels read and write beyond a row (`RowGroups.lead` before and `RowGroups.slack` after).
package enum RowGroups {
    /// Bytes that a kernel writes before a row: 15 rows' lag of 4 bytes, or 7 rows' of 8.
    static let lead = 64
    /// Bytes that a kernel reads or writes after a row, or after a group's last: the lag, a step of 4 pixels, and a register.
    static let slack = 128

    /// Paeth's predictor in 8 bits: the one of left, above and corner that's closest to `left + above - corner`, in this order
    /// where two are as close.
    ///
    /// Its distances are `|above - corner|`, `|left - corner|`, and `|left + above - 2 * corner|`. The last needs nine bits, but where
    /// the corner lies between the two it's the difference of the first two, and elsewhere their sum, which is never the smallest.
    /// The corner is the closest, then, if it's between the two and that difference is less than both distances. Where it isn't
    /// between, left and above are exactly the difference apart: so one comparison answers both, of the difference with the least of
    /// that and the two distances. (The tests compare all 2^24.)
    @inline(__always)
    package static func paeth(_ left: ByteLanes, _ above: ByteLanes, _ corner: ByteLanes) -> ByteLanes {
        let toLeft = above.distance(to: corner)
        let toAbove = left.distance(to: corner)
        let toCorner = toLeft.distance(to: toAbove)
        let closer = toLeft.isAtMost(toAbove).select(left, above)
        return left.distance(to: above).least(toLeft).least(toAbove).isAtMost(toCorner).select(closer, corner)
    }

    @inline(__always)
    static func predict(
        _ prediction: Prediction, _ masks: FilterMasks, left: ByteLanes, above: ByteLanes, corner: ByteLanes
    ) -> ByteLanes {
        switch prediction {
        case .paeth:
            return paeth(left, above, corner)
        case .average:
            return left.average(with: above)
        case .paethOrSimple, .any:
            let result = paeth(
                ByteLanes(left.vector & masks.left.vector), ByteLanes(above.vector & masks.above.vector), ByteLanes(corner.vector & masks.corner.vector)
            )
            return prediction == .any ? masks.average.select(left.average(with: above), result) : result
        }
    }

    // MARK: Pixels of 1 to 4 bytes: 4 rows a register

    /// A register's rows between two pixels: the last ones, and what was above them.
    ///
    /// The kernels keep these in locals and pass them on: captured by a local function they'd be on the heap, and every access checked.
    private struct Register {
        var left = ByteLanes(.zero)
        var corner = ByteLanes(.zero)

        /// The rows' next pixel.
        ///
        /// - Parameters:
        ///   - filtered: Its filtered bytes, for each row.
        ///   - above: A register whose last lane is the pixel of the row above the first.
        ///   - laneByteCount: 4 or 8.
        @inline(__always)
        mutating func next(_ prediction: Prediction, _ masks: FilterMasks, _ filtered: ByteLanes, above: ByteLanes, laneByteCount: Int) -> ByteLanes {
            let up = left.movedUp(by: laneByteCount, after: above)
            left = ByteLanes(predict(prediction, masks, left: left, above: up, corner: corner).vector &+ filtered.vector)
            corner = up
            return left
        }

        /// As ``next(_:_:_:above:laneByteCount:)``, with zeros for the rows that haven't begun: where `started` has none.
        @inline(__always)
        mutating func first(_ masks: FilterMasks, _ filtered: ByteLanes, above: ByteLanes, laneByteCount: Int, started: ByteLanes) -> ByteLanes {
            left = ByteLanes(next(.any, masks, filtered, above: above, laneByteCount: laneByteCount).vector & started.vector)
            return left
        }

        /// Four pixels of four rows.
        @inline(__always)
        mutating func step(_ prediction: Prediction, _ masks: FilterMasks, _ pixels: Lanes4, above: Lanes4, started: Lanes4?) -> Lanes4 {
            guard let started else {
                let a = next(prediction, masks, pixels.a, above: above.a, laneByteCount: 4)
                let b = next(prediction, masks, pixels.b, above: above.b, laneByteCount: 4)
                let c = next(prediction, masks, pixels.c, above: above.c, laneByteCount: 4)
                return Lanes4(a, b, c, next(prediction, masks, pixels.d, above: above.d, laneByteCount: 4))
            }
            let a = first(masks, pixels.a, above: above.a, laneByteCount: 4, started: started.a)
            let b = first(masks, pixels.b, above: above.b, laneByteCount: 4, started: started.b)
            let c = first(masks, pixels.c, above: above.c, laneByteCount: 4, started: started.c)
            return Lanes4(a, b, c, first(masks, pixels.d, above: above.d, laneByteCount: 4, started: started.d))
        }

        /// Two pixels of two rows.
        @inline(__always)
        mutating func step(
            _ prediction: Prediction, _ masks: FilterMasks, _ pixels: (ByteLanes, ByteLanes), above: (ByteLanes, ByteLanes), started: (ByteLanes, ByteLanes)?
        ) -> (ByteLanes, ByteLanes) {
            guard let started else {
                let a = next(prediction, masks, pixels.0, above: above.0, laneByteCount: 8)
                return (a, next(prediction, masks, pixels.1, above: above.1, laneByteCount: 8))
            }
            let a = first(masks, pixels.0, above: above.0, laneByteCount: 8, started: started.0)
            return (a, first(masks, pixels.1, above: above.1, laneByteCount: 8, started: started.1))
        }
    }

    /// A group between two steps, and the masks of its filters.
    private struct Group {
        var first = Register()
        var second = Register()
        var third = Register()
        var fourth = Register()
        let masks: (FilterMasks, FilterMasks, FilterMasks, FilterMasks)

        @inline(__always)
        init(masks: (FilterMasks, FilterMasks, FilterMasks, FilterMasks)) { self.masks = masks }
    }

    /// Where a group's rows are, for the pixel that row 0 is at: each a pixel less than a stride after the one before.
    @unsafe private struct Place {
        let source: UnsafeRawPointer
        let step: Int
        let target: UnsafeMutableRawPointer
        let targetStep: Int
        let above: UnsafeRawPointer
    }

    /// Where a pixel's bytes go in a lane of 4, for 4 pixels; beyond the pixel nothing.
    @inline(__always)
    private static func spread(_ pixelByteCount: Int) -> SIMD16<UInt8> {
        switch pixelByteCount {
        case 1: SIMD16(0, 255, 255, 255, 1, 255, 255, 255, 2, 255, 255, 255, 3, 255, 255, 255)
        case 2: SIMD16(0, 1, 255, 255, 2, 3, 255, 255, 4, 5, 255, 255, 6, 7, 255, 255)
        default: SIMD16(0, 1, 2, 255, 3, 4, 5, 255, 6, 7, 8, 255, 9, 10, 11, 255)
        }
    }

    /// The way back.
    @inline(__always)
    private static func gather(_ pixelByteCount: Int) -> SIMD16<UInt8> {
        switch pixelByteCount {
        case 1: SIMD16(0, 4, 8, 12, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255)
        case 2: SIMD16(0, 1, 4, 5, 8, 9, 12, 13, 255, 255, 255, 255, 255, 255, 255, 255)
        default: SIMD16(0, 1, 2, 4, 5, 6, 8, 9, 10, 12, 13, 14, 255, 255, 255, 255)
        }
    }

    /// Four pixels of four rows, each row `step` bytes after the one before: a pixel of all four in each register.
    @inline(__always)
    private static func load(_ source: UnsafeRawPointer, step: Int, _ pixelByteCount: Int) -> Lanes4 {
        @inline(__always)
        func row(_ index: Int) -> ByteLanes {
            // Unsafe and safe as the type says.
            let bytes = unsafe source.loadUnaligned(fromByteOffset: index &* step, as: SIMD16<UInt8>.self)
            return pixelByteCount == 4 ? ByteLanes(bytes) : ByteLanes(ByteLanes(spread(pixelByteCount)).lookup(in: bytes))
        }
        let columns = ByteLanes.transposingWords(row(0), row(1), row(2), row(3))
        return Lanes4(columns.0, columns.1, columns.2, columns.3)
    }

    @inline(__always)
    private static func store(_ pixels: Lanes4, _ target: UnsafeMutableRawPointer, step: Int, _ pixelByteCount: Int) {
        let rows = ByteLanes.transposingWords(pixels.a, pixels.b, pixels.c, pixels.d)
        @inline(__always)
        func put(_ row: ByteLanes, _ index: Int) {
            let bytes = pixelByteCount == 4 ? row.vector : ByteLanes(gather(pixelByteCount)).lookup(in: row.vector)
            // Unsafe and safe as the type says: beyond the pixels it writes what the next step, or nobody, needs.
            unsafe target.storeBytes(of: bytes, toByteOffset: index &* step, as: SIMD16<UInt8>.self)
        }
        put(rows.0, 0)
        put(rows.1, 1)
        put(rows.2, 2)
        put(rows.3, 3)
    }

    /// Ones for the rows that have begun when row 0 is at pixel `x`, for the four pixels from `x` on of the register with rows `first` to `first + 3`.
    @inline(__always)
    private static func started(at x: Int, first: Int) -> Lanes4 {
        @inline(__always)
        func mask(_ x: Int) -> ByteLanes {
            let lanes = SIMD4<Int32>(0, 1, 2, 3) &+ SIMD4(repeating: Int32(truncatingIfNeeded: first &- x))
            // Negative or zero: begun. All ones where `lane - 1` is negative.
            let ones = (lanes &- SIMD4(repeating: 1)) &>> SIMD4(repeating: 31)
            // Unsafe: the bits of one vector as another's. Safe: both have 16 bytes, of which every pattern is valid.
            return ByteLanes(unsafe unsafeBitCast(ones, to: SIMD16<UInt8>.self))
        }
        return Lanes4(mask(x), mask(x &+ 1), mask(x &+ 2), mask(x &+ 3))
    }

    /// The row above's next four pixels, each in all lanes (the last is the one used).
    @inline(__always)
    private static func aboveGroup(_ source: UnsafeRawPointer, _ pixelByteCount: Int) -> Lanes4 {
        @inline(__always)
        func pixel(_ index: Int) -> ByteLanes {
            // Unsafe: an address without bounds, and one vector's bits as another's. Safe: as the type says; both have 16 bytes.
            unsafe ByteLanes(unsafeBitCast(
                SIMD4(repeating: source.loadUnaligned(fromByteOffset: index &* pixelByteCount, as: UInt32.self)), to: SIMD16<UInt8>.self
            ))
        }
        return Lanes4(pixel(0), pixel(1), pixel(2), pixel(3))
    }

    /// Four pixels of all 16 rows, row 0's from `x` on.
    @inline(always)
    private static func advance16(_ prediction: Prediction, _ pixelByteCount: Int, _ place: Place, _ x: Int, _ group: inout Group, begins: Bool) {
        // Unsafe and safe as the type says, all of it.
        let offset = x &* pixelByteCount
        let source = unsafe place.source + offset
        let target = unsafe place.target + offset
        let step = unsafe place.step
        let targetStep = unsafe place.targetStep
        // What a register needs of the one before it is a pixel old: its last, and the first three of this step.
        let last0 = group.first.left
        let made0 = unsafe group.first.step(
            prediction, group.masks.0, load(source, step: step, pixelByteCount), above: aboveGroup(place.above + offset, pixelByteCount),
            started: begins ? started(at: x, first: 0) : nil
        )
        unsafe store(made0, target, step: targetStep, pixelByteCount)
        let last1 = group.second.left
        let made1 = unsafe group.second.step(
            prediction, group.masks.1, load(source + 4 &* step, step: step, pixelByteCount), above: Lanes4(last0, made0.a, made0.b, made0.c),
            started: begins ? started(at: x, first: 4) : nil
        )
        unsafe store(made1, target + 4 &* targetStep, step: targetStep, pixelByteCount)
        let last2 = group.third.left
        let made2 = unsafe group.third.step(
            prediction, group.masks.2, load(source + 8 &* step, step: step, pixelByteCount), above: Lanes4(last1, made1.a, made1.b, made1.c),
            started: begins ? started(at: x, first: 8) : nil
        )
        unsafe store(made2, target + 8 &* targetStep, step: targetStep, pixelByteCount)
        let made3 = unsafe group.fourth.step(
            prediction, group.masks.3, load(source + 12 &* step, step: step, pixelByteCount), above: Lanes4(last2, made2.a, made2.b, made2.c),
            started: begins ? started(at: x, first: 12) : nil
        )
        unsafe store(made3, target + 12 &* targetStep, step: targetStep, pixelByteCount)
    }

    /// Unfilters 16 rows of pixels of 1 to 4 bytes.
    ///
    /// - Parameters:
    ///   - filtered: The first row's first byte, after its filter byte.
    ///   - filteredStride: From a row to the next.
    ///   - target: Where the first row goes.
    ///   - targetStride: From a row to the next.
    ///   - above: The row above the first.
    ///   - width: Pixels in a row; below 8 bits a pixel, bytes.
    ///   - filters: The rows' filters.
    @inline(__always)
    private static func unfilter16(
        _ prediction: Prediction, _ pixelByteCount: Int,
        _ filtered: UnsafeRawPointer, stride filteredStride: Int, to target: UnsafeMutableRawPointer, stride targetStride: Int,
        above: UnsafeRawPointer, width: Int, filters: SIMD16<UInt8>
    ) {
        var group = Group(masks: (
            FilterMasks(filters, rows: SIMD16(0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3)),
            FilterMasks(filters, rows: SIMD16(4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7)),
            FilterMasks(filters, rows: SIMD16(8, 8, 8, 8, 9, 9, 9, 9, 10, 10, 10, 10, 11, 11, 11, 11)),
            FilterMasks(filters, rows: SIMD16(12, 12, 12, 12, 13, 13, 13, 13, 14, 14, 14, 14, 15, 15, 15, 15))
        ))
        // A row is a pixel behind the one above: so the next one's bytes are that much less than a stride away.
        let place = unsafe Place(
            source: filtered, step: filteredStride &- pixelByteCount, target: target, targetStep: targetStride &- pixelByteCount, above: above
        )
        // The first 16 pixels, in which the rows begin one after the other; then until the last row ends. The others go on past
        // their ends, into the bytes between the rows.
        let end = width &+ 15
        var x = 0
        while x < 16 {
            unsafe advance16(.any, pixelByteCount, place, x, &group, begins: true)
            x &+= 4
        }
        while x < end {
            unsafe advance16(prediction, pixelByteCount, place, x, &group, begins: false)
            x &+= 4
        }
    }

    // MARK: Pixels of 6 and 8 bytes: 2 rows a register

    @inline(__always)
    private static func load2(_ source: UnsafeRawPointer, step: Int, _ pixelByteCount: Int) -> (ByteLanes, ByteLanes) {
        @inline(__always)
        func row(_ offset: Int) -> ByteLanes {
            // Unsafe and safe as the type says.
            let bytes = unsafe source.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
            return pixelByteCount == 8 ? ByteLanes(bytes)
                : ByteLanes(ByteLanes(SIMD16(0, 1, 2, 3, 4, 5, 255, 255, 6, 7, 8, 9, 10, 11, 255, 255)).lookup(in: bytes))
        }
        return ByteLanes.transposingDoubleWords(row(0), row(step))
    }

    @inline(__always)
    private static func store2(_ pixels: (ByteLanes, ByteLanes), _ target: UnsafeMutableRawPointer, step: Int, _ pixelByteCount: Int) {
        let rows = ByteLanes.transposingDoubleWords(pixels.0, pixels.1)
        @inline(__always)
        func put(_ row: ByteLanes, _ offset: Int) {
            let bytes = pixelByteCount == 8 ? row.vector
                : ByteLanes(SIMD16(0, 1, 2, 3, 4, 5, 8, 9, 10, 11, 12, 13, 255, 255, 255, 255)).lookup(in: row.vector)
            // Unsafe and safe as the type says.
            unsafe target.storeBytes(of: bytes, toByteOffset: offset, as: SIMD16<UInt8>.self)
        }
        put(rows.0, 0)
        put(rows.1, step)
    }

    @inline(__always)
    private static func started2(at x: Int, first: Int) -> (ByteLanes, ByteLanes) {
        @inline(__always)
        func mask(_ x: Int) -> ByteLanes {
            let ones = SIMD2<UInt64>(first <= x ? .max : 0, first &+ 1 <= x ? .max : 0)
            // Unsafe: the bits of one vector as another's. Safe: both have 16 bytes, of which every pattern is valid.
            return ByteLanes(unsafe unsafeBitCast(ones, to: SIMD16<UInt8>.self))
        }
        return (mask(x), mask(x &+ 1))
    }

    /// The row above's next pixel, in both lanes.
    @inline(__always)
    private static func above8(_ source: UnsafeRawPointer) -> ByteLanes {
        // Unsafe: an address without bounds, and one vector's bits as another's. Safe: as the type says; both have 16 bytes.
        unsafe ByteLanes(unsafeBitCast(SIMD2(repeating: source.loadUnaligned(as: UInt64.self)), to: SIMD16<UInt8>.self))
    }

    /// Two pixels of all 8 rows, row 0's from `x` on.
    @inline(always)
    private static func advance8(_ prediction: Prediction, _ pixelByteCount: Int, _ place: Place, _ x: Int, _ group: inout Group, begins: Bool) {
        // Unsafe and safe as the type says, all of it.
        let offset = x &* pixelByteCount
        let source = unsafe place.source + offset
        let target = unsafe place.target + offset
        let step = unsafe place.step
        let targetStep = unsafe place.targetStep
        let last0 = group.first.left
        let made0 = unsafe group.first.step(
            prediction, group.masks.0, load2(source, step: step, pixelByteCount),
            above: (above8(place.above + offset), above8(place.above + offset + pixelByteCount)), started: begins ? started2(at: x, first: 0) : nil
        )
        unsafe store2(made0, target, step: targetStep, pixelByteCount)
        let last1 = group.second.left
        let made1 = unsafe group.second.step(
            prediction, group.masks.1, load2(source + 2 &* step, step: step, pixelByteCount), above: (last0, made0.0),
            started: begins ? started2(at: x, first: 2) : nil
        )
        unsafe store2(made1, target + 2 &* targetStep, step: targetStep, pixelByteCount)
        let last2 = group.third.left
        let made2 = unsafe group.third.step(
            prediction, group.masks.2, load2(source + 4 &* step, step: step, pixelByteCount), above: (last1, made1.0),
            started: begins ? started2(at: x, first: 4) : nil
        )
        unsafe store2(made2, target + 4 &* targetStep, step: targetStep, pixelByteCount)
        let made3 = unsafe group.fourth.step(
            prediction, group.masks.3, load2(source + 6 &* step, step: step, pixelByteCount), above: (last2, made2.0),
            started: begins ? started2(at: x, first: 6) : nil
        )
        unsafe store2(made3, target + 6 &* targetStep, step: targetStep, pixelByteCount)
    }

    /// Unfilters 8 rows of pixels of 6 or 8 bytes: as `unfilter16`.
    @inline(__always)
    private static func unfilter8(
        _ prediction: Prediction, _ pixelByteCount: Int,
        _ filtered: UnsafeRawPointer, stride filteredStride: Int, to target: UnsafeMutableRawPointer, stride targetStride: Int,
        above: UnsafeRawPointer, width: Int, filters: SIMD16<UInt8>
    ) {
        var group = Group(masks: (
            FilterMasks(filters, rows: SIMD16(0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1)),
            FilterMasks(filters, rows: SIMD16(2, 2, 2, 2, 2, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3, 3)),
            FilterMasks(filters, rows: SIMD16(4, 4, 4, 4, 4, 4, 4, 4, 5, 5, 5, 5, 5, 5, 5, 5)),
            FilterMasks(filters, rows: SIMD16(6, 6, 6, 6, 6, 6, 6, 6, 7, 7, 7, 7, 7, 7, 7, 7))
        ))
        let place = unsafe Place(
            source: filtered, step: filteredStride &- pixelByteCount, target: target, targetStep: targetStride &- pixelByteCount, above: above
        )
        let end = width &+ 7
        var x = 0
        while x < 8 {
            unsafe advance8(.any, pixelByteCount, place, x, &group, begins: true)
            x &+= 2
        }
        while x < end {
            unsafe advance8(prediction, pixelByteCount, place, x, &group, begins: false)
            x &+= 2
        }
    }

    // MARK: Entry points

    /// How many rows a group has.
    static func rowCount(pixelByteCount: Int) -> Int { pixelByteCount > 4 ? 8 : 16 }

    /// The fewest rows that ``prediction(paethCount:averageCount:of:pixelByteCount:width:)`` gives a kernel, which writes a whole group's: an image with
    /// fewer needs no room for them.
    static let leastCount = 4

    /// The kernel for a group's rows, or nil where they're faster one by one.
    ///
    /// By what each takes for a column of pixels, in tenths of a cycle on an M1 Max (`RESULTS.md`): a row alone with Paeth 132, with Average
    /// 38, with the others next to nothing; a group the same whatever it has, and 15 columns more than the row, for its rows' lag.
    ///
    /// - Parameters:
    ///   - paethCount: How many of the rows have Paeth's filter.
    ///   - averageCount: How many have Average's.
    ///   - count: The group's rows; fewer than ``rowCount(pixelByteCount:)`` in an image's last.
    static func prediction(paethCount: Int, averageCount: Int, of count: Int, pixelByteCount: Int, width: Int) -> Prediction? {
        guard count >= leastCount else { return nil }
        let hasEight = pixelByteCount > 4
        let (prediction, cost): (Prediction, Int) = if paethCount == count {
            (.paeth, hasEight ? 195 : 235)
        } else if averageCount == count {
            (.average, hasEight ? 88 : 108)
        } else if averageCount == 0 {
            (.paethOrSimple, hasEight ? 238 : 290)
        } else {
            (.any, hasEight ? 260 : 325)
        }
        return (paethCount &* 132 &+ averageCount &* 38) &* width > cost &* (width &+ 15) ? prediction : nil
    }

    /// Unfilters a group of ``rowCount(pixelByteCount:)`` rows. Parameters as `unfilter16`'s; `prediction` has to be right for `filters`,
    /// of which those of rows that aren't there may be anything.
    static func unfilter(
        _ prediction: Prediction, pixelByteCount: Int, _ filtered: UnsafeRawPointer, stride filteredStride: Int, to target: UnsafeMutableRawPointer, stride targetStride: Int,
        above: UnsafeRawPointer, width: Int, filters: SIMD16<UInt8>
    ) {
        // Unsafe and safe as the type says.
        switch pixelByteCount {
        case 1: unsafe unfilter1(prediction, filtered, filteredStride, target, targetStride, above, width, filters)
        case 2: unsafe unfilter2(prediction, filtered, filteredStride, target, targetStride, above, width, filters)
        case 3: unsafe unfilter3(prediction, filtered, filteredStride, target, targetStride, above, width, filters)
        case 4: unsafe unfilter4(prediction, filtered, filteredStride, target, targetStride, above, width, filters)
        case 6: unsafe unfilter6(prediction, filtered, filteredStride, target, targetStride, above, width, filters)
        default: unsafe unfilter8(prediction, filtered, filteredStride, target, targetStride, above, width, filters)
        }
    }

    /// Pixels of 1 byte: a loop for each prediction.
    @inline(never)
    private static func unfilter1(
        _ prediction: Prediction, _ filtered: UnsafeRawPointer, _ filteredStride: Int, _ target: UnsafeMutableRawPointer, _ targetStride: Int,
        _ above: UnsafeRawPointer, _ width: Int, _ filters: SIMD16<UInt8>
    ) {
        // Unsafe and safe as the type says.
        switch prediction {
        case .paeth:
            unsafe unfilter16(.paeth, 1, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .average:
            unsafe unfilter16(.average, 1, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .paethOrSimple:
            unsafe unfilter16(.paethOrSimple, 1, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .any:
            unsafe unfilter16(.any, 1, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        }
    }

    /// Pixels of 2 bytes: a loop for each prediction.
    @inline(never)
    private static func unfilter2(
        _ prediction: Prediction, _ filtered: UnsafeRawPointer, _ filteredStride: Int, _ target: UnsafeMutableRawPointer, _ targetStride: Int,
        _ above: UnsafeRawPointer, _ width: Int, _ filters: SIMD16<UInt8>
    ) {
        // Unsafe and safe as the type says.
        switch prediction {
        case .paeth:
            unsafe unfilter16(.paeth, 2, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .average:
            unsafe unfilter16(.average, 2, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .paethOrSimple:
            unsafe unfilter16(.paethOrSimple, 2, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .any:
            unsafe unfilter16(.any, 2, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        }
    }

    /// Pixels of 3 bytes: a loop for each prediction.
    @inline(never)
    private static func unfilter3(
        _ prediction: Prediction, _ filtered: UnsafeRawPointer, _ filteredStride: Int, _ target: UnsafeMutableRawPointer, _ targetStride: Int,
        _ above: UnsafeRawPointer, _ width: Int, _ filters: SIMD16<UInt8>
    ) {
        // Unsafe and safe as the type says.
        switch prediction {
        case .paeth:
            unsafe unfilter16(.paeth, 3, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .average:
            unsafe unfilter16(.average, 3, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .paethOrSimple:
            unsafe unfilter16(.paethOrSimple, 3, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .any:
            unsafe unfilter16(.any, 3, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        }
    }

    /// Pixels of 4 bytes: a loop for each prediction.
    @inline(never)
    private static func unfilter4(
        _ prediction: Prediction, _ filtered: UnsafeRawPointer, _ filteredStride: Int, _ target: UnsafeMutableRawPointer, _ targetStride: Int,
        _ above: UnsafeRawPointer, _ width: Int, _ filters: SIMD16<UInt8>
    ) {
        // Unsafe and safe as the type says.
        switch prediction {
        case .paeth:
            unsafe unfilter16(.paeth, 4, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .average:
            unsafe unfilter16(.average, 4, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .paethOrSimple:
            unsafe unfilter16(.paethOrSimple, 4, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .any:
            unsafe unfilter16(.any, 4, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        }
    }

    /// Pixels of 6 bytes: a loop for each prediction.
    @inline(never)
    private static func unfilter6(
        _ prediction: Prediction, _ filtered: UnsafeRawPointer, _ filteredStride: Int, _ target: UnsafeMutableRawPointer, _ targetStride: Int,
        _ above: UnsafeRawPointer, _ width: Int, _ filters: SIMD16<UInt8>
    ) {
        // Unsafe and safe as the type says.
        switch prediction {
        case .paeth:
            unsafe unfilter8(.paeth, 6, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .average:
            unsafe unfilter8(.average, 6, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .paethOrSimple:
            unsafe unfilter8(.paethOrSimple, 6, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .any:
            unsafe unfilter8(.any, 6, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        }
    }

    /// Pixels of 8 bytes: a loop for each prediction.
    @inline(never)
    private static func unfilter8(
        _ prediction: Prediction, _ filtered: UnsafeRawPointer, _ filteredStride: Int, _ target: UnsafeMutableRawPointer, _ targetStride: Int,
        _ above: UnsafeRawPointer, _ width: Int, _ filters: SIMD16<UInt8>
    ) {
        // Unsafe and safe as the type says.
        switch prediction {
        case .paeth:
            unsafe unfilter8(.paeth, 8, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .average:
            unsafe unfilter8(.average, 8, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .paethOrSimple:
            unsafe unfilter8(.paethOrSimple, 8, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        case .any:
            unsafe unfilter8(.any, 8, filtered, stride: filteredStride, to: target, stride: targetStride, above: above, width: width, filters: filters)
        }
    }
}
