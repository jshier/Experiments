public import Bytes

// Quantum, the oldest and rarest of the cabinet formats' three methods (Cinematronics' compressor, licensed by Microsoft): LZ77 over
// a window of 1 KiB to 2 MiB, its symbols from adaptive models by a 16-bit arithmetic coder, with offsets' and lengths' extra bits
// between them as they are.
//
// A selector symbol says what follows: 0–3 a literal of one of four models (its high two bits), 4 and 5 a match of 3 or 4 bytes,
// 6 a longer one, its length in a symbol and extra bits. A frame is 32 KiB of output, which no match crosses; the coder starts
// again at each frame's first byte, the models and the window go on.
//
// Written from Matthew Russotto's description (http://www.russotto.net/quantumcomp.html). What it leaves open was settled with
// streams written from it and decoded by 7-Zip and cabextract as black boxes: the reordering sort is the one that exchanges a pair at
// each comparison (it isn't stable, so it matters).

/// A Quantum decoder for one stream (a cabinet's folder) at a time, a frame of up to 32 KiB at a time.
///
/// Used as ``LZXDecoder`` is: ``reset(windowBits:)``, then each of the container's blocks, whole, to
/// ``decompress(_:byteCount:into:)``. Its models take 3 KiB, its window up to 2 MiB; decoding allocates nothing.
@safe
package struct QuantumDecoder: ~Copyable, @unchecked Sendable {
    /// The most bytes a frame decodes to.
    package static var maximumFrameSize: Int { FrameWindow.frameSize }
    /// The most packed bytes a frame takes.
    package static var maximumPackedSize: Int { LZXDecoder.maximumPackedSize }

    /// The models' places: the selector's, four of literals, three of position slots, and the length slots'.
    enum Models {
        static let selector = 0, literals = 1, threes = 5, fours = 6, longs = 7, lengths = 8
        static let count = 9
    }

    enum Layout {
        /// A model: 72 cumulative frequencies (`UInt16`, falling, zeros past the last), 64 symbols, and its counters.
        static let modelStride = 256
        static let symbols = 144
        static let untilSort = 208
        static let count = 210
        static let staging = Models.count * modelStride
        static let size = staging + QuantumDecoder.maximumPackedSize + FrameWindow.slack
    }

    /// The largest window ``reset(windowBits:)`` accepts.
    package let maximumWindowSize: Int

    private let workspace = CodecWorkspace(byteCount: Layout.size)
    private var window = FrameWindow()
    /// The window's size as a power of two; 0 before the first reset.
    private var windowBits = 0
    private var isFinished = false
    private var failure: BytesError?

    /// Creates a decoder, allocating its models.
    ///
    /// - Parameter maximumWindowSize: The largest window it accepts (2 MiB is the format's).
    /// - Precondition: `maximumWindowSize` isn't negative.
    package init(maximumWindowSize: Int = 1 << 21) {
        precondition(maximumWindowSize >= 0, "A negative window size")
        self.maximumWindowSize = maximumWindowSize
    }

    /// Starts a new stream.
    ///
    /// - Parameter windowBits: The window's size, as a power of two: 10 (1 KiB) through 21 (2 MiB).
    /// - Throws: ``BytesError/invalidValue`` for another window; ``BytesError/limitExceeded`` for one past
    ///   ``maximumWindowSize``. Before allocating anything.
    package mutating func reset(windowBits: Int) throws(BytesError) {
        guard windowBits >= 10, windowBits <= 21 else { throw .invalidValue }
        guard 1 << windowBits <= maximumWindowSize else { throw .limitExceeded }
        self.windowBits = windowBits
        try reset()
    }

    /// Starts a new stream with the last one's window, allocating nothing.
    ///
    /// - Throws: ``BytesError/invalidValue`` before the first ``reset(windowBits:)`` and after ``releaseMemory()``.
    package mutating func reset() throws(BytesError) {
        guard windowBits > 0 else { throw .invalidValue }
        window.reset(windowSize: 1 << windowBits)
        let slots = 2 * windowBits
        let models: InlineArray<9, (first: Int, count: Int)> = [
            (0, 7), (0, 64), (64, 64), (128, 64), (192, 64), (0, min(slots, 24)), (0, min(slots, 36)), (0, slots), (0, 27),
        ]
        for index in 0..<Models.count {
            unsafe Self.start(workspace.pointer(index &* Layout.modelStride), first: models[index].first, count: models[index].count)
        }
        isFinished = false
        failure = nil
    }

    /// Frees the window. Decoding then throws ``BytesError/invalidValue`` until ``reset(windowBits:)``.
    package mutating func releaseMemory() {
        window.free()
        windowBits = 0
    }

    /// Decodes the stream's next frame: as ``LZXDecoder/decompress(_:byteCount:into:)``.
    ///
    /// - Parameters:
    ///   - packed: All of the frame's packed bytes, at most ``maximumPackedSize``.
    ///   - byteCount: What the frame decodes to: 32,768 bytes, or fewer for a stream's last.
    ///   - output: Receives exactly `byteCount` bytes (none if it throws).
    /// - Throws: ``BytesError/invalidValue`` for data that isn't Quantum; ``BytesError/insufficientData`` for packed bytes that
    ///   end too soon; ``BytesError/insufficientCapacity`` if `output` hasn't the room. After an error every call throws it
    ///   again until the next reset.
    package mutating func decompress(_ packed: RawSpan, byteCount: Int, into output: inout OutputRawSpan) throws(BytesError) {
        guard windowBits > 0 else { throw .invalidValue }
        if let failure { throw failure }
        guard output.freeCapacity >= byteCount else { throw .insufficientCapacity }
        do throws(BytesError) {
            let count = packed.byteCount
            guard count <= Self.maximumPackedSize, byteCount >= 0, byteCount <= Self.maximumFrameSize, !isFinished else { throw .invalidValue }
            // Unsafe: the packed bytes copied before zeros for the register's loads. Safe: at most `maximumPackedSize` and the
            // slack, the layout's staging area.
            let staging = unsafe workspace.pointer(Layout.staging)
            packed.withUnsafeBytes { if let base = $0.baseAddress { unsafe staging.copyMemory(from: base, byteCount: $0.count) } }
            unsafe (staging + count).initializeMemory(as: UInt8.self, repeating: 0, count: FrameWindow.slack)
            let end = window.start &+ byteCount
            let (position, bitPosition) = unsafe Self.decodeFrame(
                from: window.start, to: end, reach: window.reach, base: window.base, size: window.size, models: workspace.base,
                staging: staging, limit: count &+ 16
            )
            guard bitPosition <= 8 &* count || byteCount == 0 else { throw .insufficientData }
            guard position == end else { throw .invalidValue }
        } catch {
            failure = error
            throw error
        }
        isFinished = byteCount < Self.maximumFrameSize
        unsafe window.deliver(byteCount, into: &output) { _ in }
    }

    // MARK: Models

    /// Every symbol of frequency 1, in order.
    @unsafe
    private static func start(_ model: UnsafeMutableRawPointer, first: Int, count: Int) {
        // Unsafe: the model's memory, `modelStride` bytes. Safe: `count` is at most 64.
        unsafe model.initializeMemory(as: UInt8.self, repeating: 0, count: Layout.modelStride)
        for symbol in 0..<count {
            unsafe model.storeBytes(of: UInt16(truncatingIfNeeded: count &- symbol), toByteOffset: 2 &* symbol, as: UInt16.self)
            unsafe model.storeBytes(of: UInt8(truncatingIfNeeded: first &+ symbol), toByteOffset: Layout.symbols &+ symbol, as: UInt8.self)
        }
        unsafe model.storeBytes(of: 4, toByteOffset: Layout.untilSort, as: UInt16.self)
        unsafe model.storeBytes(of: UInt16(truncatingIfNeeded: count), toByteOffset: Layout.count, as: UInt16.self)
    }

    /// The model's total passed 3,800: halves the cumulative frequencies, keeping each above the next; every 50th time (and the
    /// 4th) halves the frequencies themselves, rounding up, and sorts the symbols by them.
    ///
    /// Scalar: once in about 475 of a model's symbols, and each halved value depends on the next.
    @unsafe @inline(never)
    private static func rescale(_ model: UnsafeMutableRawPointer) {
        // Unsafe: the model's regions. Safe: indices are at most its count, 64, and `totals` has a zero there.
        let totals = unsafe model.assumingMemoryBound(to: UInt16.self)
        let symbols = unsafe (model + Layout.symbols).assumingMemoryBound(to: UInt8.self)
        let untilSort = unsafe model.load(fromByteOffset: Layout.untilSort, as: UInt16.self) &- 1
        let count = Int(unsafe model.load(fromByteOffset: Layout.count, as: UInt16.self))
        guard untilSort == 0 else {
            unsafe model.storeBytes(of: untilSort, toByteOffset: Layout.untilSort, as: UInt16.self)
            var next: UInt16 = 0
            for place in stride(from: count &- 1, through: 0, by: -1) {
                next = max(unsafe totals[place] &>> 1, next &+ 1)
                unsafe totals[place] = next
            }
            return
        }
        unsafe model.storeBytes(of: 50, toByteOffset: Layout.untilSort, as: UInt16.self)
        for place in 0..<count {
            unsafe totals[place] = (totals[place] &- totals[place &+ 1] &+ 1) &>> 1
        }
        for one in 0..<(count &- 1) {
            for other in (one &+ 1)..<count where unsafe totals[one] < totals[other] {
                (unsafe totals[one], unsafe totals[other]) = (unsafe totals[other], unsafe totals[one])
                (unsafe symbols[one], unsafe symbols[other]) = (unsafe symbols[other], unsafe symbols[one])
            }
        }
        var next: UInt16 = 0
        for place in stride(from: count &- 1, through: 0, by: -1) {
            next &+= unsafe totals[place]
            unsafe totals[place] = next
        }
    }

    // MARK: The coder

    /// The arithmetic coder: the range `low...high` and the code in it, 16 bits each, and the bits after.
    struct Coder {
        var low: UInt32 = 0, high: UInt32 = 0xFFFF, code: UInt32
        var bits: BitRegister<MostSignificantFirst>

        @unsafe @inline(__always)
        init(_ staging: UnsafeRawPointer) {
            bits = BitRegister()
            // Unsafe: loads from the staging area. Safe: the caller keeps slack past its bytes.
            unsafe bits.refill(from: staging)
            code = UInt32(truncatingIfNeeded: bits.read(bitCount: 16))
        }

        /// `count` bits as they are, up to 19.
        @unsafe @inline(__always)
        mutating func plain(_ count: Int, _ staging: UnsafeRawPointer) -> Int {
            // Unsafe: as `init`.
            unsafe bits.refill(from: staging)
            return Int(bits.read(bitCount: count))
        }

        /// The next symbol of `model`, whose symbols fill `vectors` vectors of 8.
        ///
        /// One pass finds and counts it: the cumulative frequencies above the code's are those before the symbol's place, and
        /// they are the ones that grow by 8.
        @unsafe @inline(__always)
        mutating func symbol(_ model: UnsafeMutableRawPointer, vectors: Int, _ staging: UnsafeRawPointer) -> Int {
            // Unsafe: the model's memory. Safe: `vectors` is at most 8 (64 totals); the place is 1 through the model's count, since
            // the code is within the range, so the first total is above its frequency and the zeros past the last aren't;
            // it's masked all the same.
            let totals = unsafe model.assumingMemoryBound(to: SIMD8<UInt16>.self)
            let total = UInt32(unsafe model.load(as: UInt16.self))
            let range = high &- low &+ 1
            // Division by the total, as a product: 2^40 over it, rounded up, is exact for every product here (at most 65,536 times
            // the total, itself at most 3,800). It needs only the total, so it's ready before the symbol is found.
            let inverse = (1 &<< 40) / UInt64(total) &+ 1
            func share(_ frequency: UInt32) -> UInt32 { UInt32(truncatingIfNeeded: (UInt64(frequency &* range) &* inverse) &>> 40) }
            let frequency = SIMD8(repeating: UInt16(truncatingIfNeeded: ((code &- low &+ 1) &* total &- 1) / range))
            // Four sums, so the count waits for two subtractions in a row, not eight.
            var above0 = SIMD8<UInt16>.zero, above1 = above0, above2 = above0, above3 = above0
            for index in 0..<vectors {
                let lanes = unsafe totals[index]
                let mask = (lanes .> frequency).lanes(as: SIMD8<UInt16>.self)
                switch index & 3 {
                case 0: above0 = above0 &- mask
                case 1: above1 = above1 &- mask
                case 2: above2 = above2 &- mask
                default: above3 = above3 &- mask
                }
                unsafe totals[index] = lanes &+ (mask & SIMD8(repeating: 8))
            }
            let place = Int(((above0 &+ above1) &+ (above2 &+ above3)).wrappedSum()) & 127
            let last = (place &- 1) & 63
            // The totals as they were: the symbol's own grew by 8, the next one's didn't.
            let upper = UInt32(unsafe model.load(fromByteOffset: 2 &* last, as: UInt16.self)) &- 8
            let lower = UInt32(unsafe model.load(fromByteOffset: 2 &* last &+ 2, as: UInt16.self))
            high = low &+ share(upper) &- 1
            low = low &+ share(lower)
            unsafe renormalize(staging)
            let symbol = Int(unsafe model.load(fromByteOffset: Layout.symbols &+ last, as: UInt8.self))
            if unlikely(total &+ 8 > 3800) { unsafe rescale(model) }
            return symbol
        }

        /// Drops the bits `low` and `high` agree on, then the run where they are `01…1` and `10…0` (the coder's underflow), taking
        /// as many into the code: the bit-by-bit loop's result at once.
        @unsafe @inline(__always)
        private mutating func renormalize(_ staging: UnsafeRawPointer) {
            let same = UInt32(truncatingIfNeeded: ((low ^ high) &<< 16 | 0x8000).leadingZeroBitCount)
            low = low &<< same & 0xFFFF
            high = (high &<< same | (1 &<< same &- 1)) & 0xFFFF
            let run = UInt32(truncatingIfNeeded: (~((low & ~high) &<< 17)).leadingZeroBitCount)
            low = low &<< run & 0x7FFF
            high = (high &<< run | (1 &<< run &- 1)) & 0x7FFF | 0x8000
            // Unsafe: as `init`. At most 31 bits.
            unsafe bits.refill(from: staging)
            let count = Int(same &+ run)
            let wide = UInt64(code) &<< UInt64(truncatingIfNeeded: count) | bits.read(bitCount: count)
            // The run drops the bits below the top one.
            code = UInt32(truncatingIfNeeded: wide &>> UInt64(run)) & 0x8000 | UInt32(truncatingIfNeeded: wide) & 0x7FFF
        }
    }

    /// Extra bits of a position slot, and its base.
    @inline(__always)
    private static func slot(_ slot: Int) -> (base: Int, extra: Int) {
        slot < 4 ? (slot, 0) : ((2 | slot & 1) &<< (slot &>> 1 &- 1), slot &>> 1 &- 1)
    }

    /// Extra bits of a length slot, and its base (less the 5 a long match starts at).
    @inline(__always)
    private static func lengthSlot(_ slot: Int) -> (base: Int, extra: Int) {
        if slot < 6 { return (slot, 0) }
        if slot == 26 { return (254, 0) }
        let extra = (slot &- 2) &>> 2
        return ((4 | (slot &- 2) & 3) &<< extra &- 2, extra)
    }

    /// Decodes a frame's symbols: from `start` to `end` in the ring.
    ///
    /// - Returns: Where it stopped (short of `end` for data that isn't Quantum or runs out), and how many bits it read.
    @unsafe @inline(never)
    private static func decodeFrame(
        from start: Int, to end: Int, reach: Int, base: UnsafeMutableRawPointer, size: Int, models: UnsafeMutableRawPointer,
        staging: UnsafeRawPointer, limit: Int
    ) -> (position: Int, bitPosition: Int) {
        // Unsafe: the models at their places, the ring, and the staging area. Safe: a symbol and its extra bits refill at most 5 times,
        // 7 bytes each, past the check: within the slack. Stores start below `end`; matches are checked against it and
        // against what's been decoded.
        var coder = unsafe Coder(staging)
        var position = start
        let floor = start &- reach
        func model(_ index: Int) -> UnsafeMutableRawPointer { unsafe models + index &* Layout.modelStride }
        while position < end {
            guard coder.bits.nextByte <= limit else { break }
            let selector = unsafe coder.symbol(model(Models.selector), vectors: 1, staging)
            if selector < 4 {
                let literal = unsafe coder.symbol(model(Models.literals &+ selector), vectors: 8, staging)
                unsafe base.storeBytes(of: UInt8(truncatingIfNeeded: literal), toByteOffset: position, as: UInt8.self)
                position &+= 1
                continue
            }
            var length = selector &- 1
            let place: Int
            switch selector {
            case 4: place = unsafe coder.symbol(model(Models.threes), vectors: 3, staging)
            case 5: place = unsafe coder.symbol(model(Models.fours), vectors: 5, staging)
            default:
                let (first, extra) = lengthSlot(unsafe coder.symbol(model(Models.lengths), vectors: 4, staging))
                length = unsafe 5 &+ first &+ coder.plain(extra, staging)
                place = unsafe coder.symbol(model(Models.longs), vectors: 6, staging)
            }
            let (first, extra) = slot(place)
            let offset = unsafe first &+ 1 &+ coder.plain(extra, staging)
            guard offset <= position &- floor, length <= end &- position else { break }
            unsafe FrameWindow.copy(base, at: position, offset: offset, count: length, size: size)
            position &+= length
        }
        return (position, coder.bits.bitPosition)
    }
}
