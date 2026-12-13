internal import Bytes

// RAR 2.9's PPMd blocks: a block's start (unrar's `ReadTables30` PPM branch and `ModelPPM::DecodeInit`) and the symbol
// loop (`Unpack29`'s PPM half, with `ReadVMCodePPM`).
//
// The model is BytesCompression's `PPMdH` with Subbotin's carry-less range decoder (RAR's bottom, 2^15) and unrar 7.3.2's
// model checks. It reads the same staged input as the LZ loop, a byte at a time from the reader's byte position (a PPMd
// block starts byte-aligned, and its end, escape + 0, reads tables from where the coder stopped).
//
// After the escape character (2 unless a block's flags give another): 0 new tables, 2 the file's end, 3 a filter's code
// (its first byte, its length in one or two more symbols, then the code), 4 a match (three distance bytes and a length:
// `length + 32` at `distance + 2`), 5 a run (a length: `length + 4` at distance 1), anything else the escape character
// itself. A sequence spans several symbols; decoding suspends only between symbols (the sub-state is `RAR4PPMdState`'s
// `step`), and the per-symbol checks (the window's wrap, the read and write borders) come before a sequence's first
// symbol only, as in unrar's loop. A negative result (an invalid symbol or context) resets the model to 1 MiB and order 2
// and ends the file in LZ mode, as unrar's `CleanUp`.
//
// A symbol can't be suspended, so a symbol is decoded only while the staged input holds the most one can read
// (`ppmdInput`), except once the input has ended, where reads past it give zeros (unrar's `GetChar` gives 0 past its
// buffer) and the file ends at the next sequence's start once the coder has read past the data (unrar's
// `UnpReadBuf30` failing).
//
// One deviation: unrar keeps the model across a non-solid file's start, so a block without the reset flag continues
// the previous file's model there; here a non-solid file's block must reset it (else the file ends, as unrar's does with
// no model), since a stream's files may be decoded by different decoders.
//
// Derived from unrar's `unpack30.cpp`, `model.cpp`, and `coder.cpp`. The unRAR licence: "UnRAR source code may be used
// in any software to handle RAR archives without limitations free of charge, but cannot be used to develop RAR
// (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is proprietary. Distribution of
// modified UnRAR source code in separate form or as a part of other software is permitted, provided that full text of
// this paragraph, starting from "UnRAR source code" words, is included in license, or in documentation if license is
// not available, and in source code comments of resulting package."

/// RAR 2.9's PPMd state, carried across a solid stream's files.
struct RAR4PPMdState: ~Copyable {
    typealias Model = PPMdH<CarrylessRangeDecoder<RARRangeBottom>>

    /// The model and its coder (unrar's `ModelPPM`): `nil` until a block resets one, or after a block of order 1.
    var model: Model?
    /// Whether the model was started in this stream (a non-solid file's block must reset it).
    var started = false
    /// The block being decoded is PPMd (unrar's `UnpBlockType == BLOCK_PPM`).
    var active = false
    /// The escape character (unrar's `PPMEscChar`): 2 at a stream's start, changed by a block's flags.
    var escape = 2

    /// Where a sequence is: before its first symbol, or after the escape character and some of its symbols.
    enum Step { case symbol, escaped, match, run, codeFirst, codeLength7, codeLengthHigh, codeLengthLow, code }
    var step = Step.symbol
    /// A match's distance bytes so far (and their count), or a code length's high byte.
    var value = 0
    var count = 0

    /// Starts a stream (unrar's `UnpInitData30(false)`): LZ mode, escape 2, and the model to be reset.
    mutating func startStream() {
        active = false
        escape = 2
        started = false
        step = .symbol
    }
}

extension RAR4Decoder {
    /// The most input one symbol reads (order 64's: four bytes per normalization, one per order, and the first).
    static var ppmdInput: Int { CarrylessRangeDecoder<RARRangeBottom>.symbolInput(maxOrder: 64) }

    /// What a model's block holds beyond its size: its alignment (up to 3 bytes) and a unit.
    static var ppmdModelSlack: Int { 3 &+ RAR4PPMdState.Model.unitSize }

    // MARK: A block's start

    /// A PPMd block's start (unrar's `DecodeInit`), the reader byte-aligned at its flags.
    ///
    /// - Returns: Whether it started; `false` where unrar's fails and ends the file (no model to continue, or order 1).
    /// - Throws: ``BytesError/limitExceeded`` for a model larger than `ppmdLimit` (before allocating it).
    mutating func startPPMdBlock() throws(BytesError) -> Bool {
        ppm.active = true
        ppm.step = .symbol
        // Unsafe: the staging area. Safe: reads below `stagingData` only (zeros past it, as unrar's `GetChar`).
        let staging = unsafe staging
        var p = bits.bitPosition &>> 3
        let count = stagingData
        func next(_ p: inout Int) -> Int {
            defer { p &+= 1 }
            return p < count ? Int(unsafe staging.load(fromByteOffset: p, as: UInt8.self)) : 0
        }
        let flags = next(&p)
        let reset = flags & 0x20 != 0
        var maxMB = 0
        if reset {
            maxMB = next(&p)
        } else if ppm.model == nil || !ppm.started {
            bits = BitRegister(byteOffset: p)
            return false
        }
        if flags & 0x40 != 0 { ppm.escape = next(&p) }
        var code: UInt32 = 0
        for _ in 0..<4 {
            code = code << 8 | UInt32(next(&p))
        }
        bits = BitRegister(byteOffset: p)
        var order = 0
        if reset {
            order = (flags & 0x1F) &+ 1
            if order > 16 { order = 16 &+ (order &- 16) &* 3 }
            if order == 1 {
                // unrar's `StopSubAllocator`: no model until a block resets one.
                ppm.model = nil
                ppm.started = false
                return false
            }
            let memory = (maxMB &+ 1) &<< 20
            guard memory <= ppmdLimit else {
                requestedPPMdMemory = memory
                throw .limitExceeded
            }
            if ppm.model == nil {
                ppm.model = RAR4PPMdState.Model(memorySize: UInt32(memory))
            }
        }
        guard var model = ppm.model.take() else { return false }
        if reset {
            // The memory grows only: a smaller model reuses the block.
            model.resize(memorySize: UInt32(maxMB &+ 1) &<< 20)
            model.startModel(order: order)
            ppm.started = true
        }
        // unrar's `InitDecoder`, at every block.
        model.coder.low = 0
        model.coder.range = 0xFFFF_FFFF
        model.coder.code = code
        ppm.model = consume model
        return true
    }

    // MARK: Decoding

    /// PPMd sequences from the reader's byte position, until the input, the window's write border, or the block ends
    /// (``decode(_:inputEnded:into:)``'s loop, for PPMd blocks).
    ///
    /// - Returns: `false` when it needs more input (never when `inputEnded`).
    mutating func decodePPMd(inputEnded: Bool) -> Bool {
        guard var model = ppm.model.take() else {
            // Never: a block is PPMd only with a model.
            ppm.active = false
            fileDone = true
            return true
        }
        // Unsafe: the staging area as the coder's input: `stagingData` bytes, reads past them zeros (and flagged).
        unsafe model.coder.input.base = UnsafeRawPointer(staging)
        model.coder.input.count = stagingData
        model.coder.input.position = bits.bitPosition &>> 3
        model.coder.input.overrun = false
        let progressed = decodePPMd(&model, inputEnded: inputEnded)
        // The reader where the coder stopped (byte-aligned: tables after the block read from there).
        bits = BitRegister(byteOffset: model.coder.input.position &+ (model.coder.input.overrun ? 1 : 0))
        ppm.model = consume model
        return progressed
    }

    private mutating func decodePPMd(_ model: inout RAR4PPMdState.Model, inputEnded: Bool) -> Bool {
        // Unsafe: the window. Safe: literals go below `windowSize` (wrapped at each sequence's start, and `limit`),
        // copies through `RAR5Decoder.copy`, which wraps.
        let window = unsafe windowBase
        let windowSize = windowSize
        let escape = ppm.escape
        // Decoding needs `ppmdInput` bytes staged at the coder, until the input has ended; past that point (`margin`) only
        // a sequence at a time, so the loop top sees a read past the data before the next.
        let margin = stagingData &- Self.ppmdInput
        let border = inputEnded ? Int.max : margin
        while true {
            if ppm.step != .symbol {
                guard model.coder.position <= border else { return false }
                // Unsafe: the window pointer passed on. Safe: as above.
                unsafe continueSequence(&model, window: window)
                if fileDone || pending != .none { return true }
                continue
            }
            // unrar's loop top: the window's wrap, the read border, the write border.
            if position >= windowSize {
                position &-= windowSize
                firstWindowDone = true
            }
            guard model.coder.position <= border else { return false }
            if inputEnded && (model.coder.input.overrun || model.coder.position > stagingData) {
                ranOut = true
                fileDone = true
                return true
            }
            var single = model.coder.position > margin
            if atWriteBorder(position) {
                if !borderWritten {
                    borderWritten = true
                    beginWrite(.border)
                    return true
                }
                single = true
            }
            var symbol: Int
            if single {
                symbol = model.decodeSymbol()
            } else {
                // Literals straight into the window until the write border is a match away, the window's end, or the
                // input's margin; each symbol's loop-top checks hold by those limits.
                var room = (written &- position) & mask
                if room == 0 { room = windowSize }
                let limit = min(position &+ room &- Self.maximumMatch, windowSize)
                var at = position
                symbol = -3
                while at < limit && model.coder.position <= margin {
                    symbol = model.decodeSymbol()
                    if symbol == escape || symbol < 0 { break }
                    // Unsafe: a byte into the window. Safe: `at` < `limit` <= `windowSize`.
                    unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: symbol), toByteOffset: at, as: UInt8.self)
                    at &+= 1
                    symbol = -3
                }
                position = at
                if symbol == -3 {
                    // Stopped at a limit with every symbol written.
                    borderWritten = false
                    continue
                }
            }
            if symbol < 0 {
                cleanUp(&model)
                return true
            }
            if symbol == escape {
                ppm.step = .escaped
                continue
            }
            // Unsafe: a byte into the window. Safe: `position` < `windowSize` (wrapped above).
            unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: symbol), toByteOffset: position, as: UInt8.self)
            position &+= 1
            borderWritten = false
        }
    }

    /// A sequence's next symbol after the escape character.
    private mutating func continueSequence(_ model: inout RAR4PPMdState.Model, window: UnsafeMutableRawPointer) {
        let symbol = model.decodeSymbol()
        if symbol < 0 {
            cleanUp(&model)
            return
        }
        switch ppm.step {
        case .symbol:
            return
        case .escaped:
            switch symbol {
            case 0:
                // The block's end: tables follow (unrar's `ReadTables30`, which decides the next block's kind).
                endSequence()
                pending = .tables
            case 2:
                // The file's end in PPMd mode.
                endSequence()
                fileDone = true
            case 3:
                ppm.step = .codeFirst
            case 4:
                ppm.step = .match
                ppm.value = 0
                ppm.count = 0
            case 5:
                ppm.step = .run
            default:
                // The escape character itself. Unsafe: a byte into the window. Safe: `position` < `windowSize`
                // (wrapped at the sequence's start).
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: ppm.escape), toByteOffset: position, as: UInt8.self)
                position &+= 1
                endSequence()
            }
        case .match:
            if ppm.count < 3 {
                ppm.value = ppm.value &<< 8 | symbol
                ppm.count &+= 1
            } else {
                // Unsafe: a match within the window. Safe: `RAR5Decoder.copy` wraps (`position` < `windowSize`).
                unsafe copyPPMd(window, length: symbol &+ 32, distance: ppm.value &+ 2)
                endSequence()
            }
        case .run:
            // Unsafe: as the match's.
            unsafe copyPPMd(window, length: symbol &+ 4, distance: 1)
            endSequence()
        case .codeFirst:
            codeFirstByte = symbol
            let length = (symbol & 7) &+ 1
            switch length {
            case 7: ppm.step = .codeLength7
            case 8: ppm.step = .codeLengthHigh
            default: startCode(length)
            }
        case .codeLength7:
            startCode(symbol &+ 7)
        case .codeLengthHigh:
            ppm.value = symbol
            ppm.step = .codeLengthLow
        case .codeLengthLow:
            let length = ppm.value &* 256 &+ symbol
            if length == 0 {
                // unrar's `ReadVMCodePPM` fails: the file ends.
                endSequence()
                fileDone = true
            } else {
                startCode(length)
            }
        case .code:
            // unrar's `VMCodeInp` holds the first 32 KiB. Unsafe: the code buffer. Safe: `codeRead` < its capacity.
            if codeRead < Self.codeCapacity { unsafe code[codeRead] = UInt8(truncatingIfNeeded: symbol) }
            codeRead &+= 1
            if codeRead == codeLength {
                endSequence()
                if !addFilter(firstByte: codeFirstByte, codeSize: codeLength) { fileDone = true }
            }
        }
    }

    private mutating func startCode(_ length: Int) {
        codeLength = length
        codeRead = 0
        ppm.step = .code
    }

    private mutating func endSequence() {
        ppm.step = .symbol
        borderWritten = false
    }

    /// unrar's `CopyString` for PPMd's matches and runs.
    @unsafe
    private mutating func copyPPMd(_ window: UnsafeMutableRawPointer, length: Int, distance: Int) {
        let start = position
        // Unsafe: a match in the window. Safe: `position` < `windowSize`; `copy` takes the wrapping path within
        // `windowMargin` of the end (a PPMd match is at most 287 bytes, the margin 320).
        position = unsafe RAR5Decoder.copy(
            window, at: position, length: length, distance: distance, windowSize: windowSize,
            safeWindow: windowSize &- Self.windowMargin, windowDone: firstWindowDone
        )
        if position < start { firstWindowDone = true }
    }

    /// unrar's `CleanUp` after a negative symbol: the model restarted at 1 MiB and order 2, LZ mode, and the file ends.
    private mutating func cleanUp(_ model: inout RAR4PPMdState.Model) {
        model.resize(memorySize: 1 << 20)
        model.startModel(order: 2)
        ppm.step = .symbol
        ppm.active = false
        fileDone = true
    }
}
