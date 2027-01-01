internal import Bytes

// The LZMA decode loop, shared by LZMA2 chunks, raw LZMA1, and .xz blocks. It follows Igor Pavlov's
// `LzmaDec.c` (and `LzmaSpec.cpp` for the meaning): a range decoder over adaptive 11-bit probabilities, a
// literal coder that follows the byte at the last distance after a match, two length coders, distance slots
// with reverse bit trees, direct and align bits, four repeat distances, and the 12-state machine that selects
// the probabilities.
//
// The output is the dictionary: symbols are decoded straight into the caller's buffer, so matches copy within
// it and nothing wraps. Positions are integer offsets from the dictionary's start; memory is touched through
// pointers formed only after the checks that bound them.
//
// Two loops run the same body. The fast one runs while at least `inputMargin` bytes of input and
// `outputMargin` bytes of output remain, so it reads input without checking it (a symbol reads at most one
// byte per bit it decodes, under 64) and copies matches 16 bytes at a time without checking the output (a
// match is at most 273 bytes, and wild copies write at most 32 past it). The careful one, out of line, checks
// every input byte (reading zeros past the end, which the caller then rejects) and every match against the
// limit, and copies a byte at a time: it decodes a dictionary's first symbol (so the fast loop can read the
// byte before the position without checking for 0) and the last few hundred bytes of each chunk.
//
// Speed comes from the chain from one bit to the next, since a literal's eight bits each depend on the last.
// Bits of trees (literals, lengths, distance slots and low bits) are decoded with conditional selects, and
// each bit's probability is picked from its parent's two children, loaded together while the parent decodes
// (a matched literal loads both candidates, whose indices are selected a bit ahead); the normalization after a
// bit is folded into the next, compared against a threshold in a register. Decisions that repeat (literal or
// match, which kind of match) keep branches, as `LzmaDec.c` does. The literal trees are written out, and the
// loop is specialized for lc 3, lp 0, pb 2.

/// The probability model's layout: offsets, in 16-bit probabilities, into the decoder's workspace.
enum LZMAProbabilities {
    /// `isMatch[state << 4 + posState]`: a literal (0) or a match (1).
    static var isMatch: Int { 0 }
    /// `isRep0Long[state << 4 + posState]`: a one-byte match at rep0 (0) or a longer one (1).
    static var isRep0Long: Int { 192 }
    /// `isRep[state]`: a new distance (0) or a repeated one (1). Then `isRepG0` (rep0, or another), `isRepG1`
    /// (rep1, or rep2 or rep3), `isRepG2` (rep2 or rep3).
    static var isRep: Int { 384 }
    static var isRepG0: Int { 396 }
    static var isRepG1: Int { 408 }
    static var isRepG2: Int { 420 }
    /// Four 6-bit trees of distance slots, by length (2, 3, 4, 5 or more): `posSlot[min(len, 3) << 6 + node]`.
    static var posSlot: Int { 432 }
    /// Reverse trees for the low bits of distances in slots 4 to 13, `specPos[distance - slot + node]`: nodes
    /// 1 to 114 are used.
    static var specPos: Int { 688 }
    /// A 4-bit reverse tree for the low bits of distances in slots 14 and up.
    static var align: Int { 816 }
    /// The match and repeat length coders: `choice` (0), `choice2` (1), sixteen 3-bit low trees
    /// (`2 + posState << 3`), sixteen 3-bit middle trees (`130 + posState << 3`), and an 8-bit high tree (258).
    static var lengthCoder: Int { 832 }
    static var repLengthCoder: Int { 1346 }
    static var lengthCoderSize: Int { 514 }
    static var lengthLow: Int { 2 }
    static var lengthMiddle: Int { 130 }
    static var lengthHigh: Int { 258 }
    /// `0x300` probabilities per literal context (a plain 8-bit tree, then two more used after a match), for
    /// `1 << (lc + lp)` contexts. Aligned to 64 bytes.
    static var literal: Int { 1888 }

    /// Not a probability: `1 << 24 >> 16`, the range decoder's normalization threshold, stored where LLVM
    /// can't see it. As a constant, `range < 1 << 24` compiles to `lsr` and `cmp` (LLVM canonicalizes it to
    /// `range >> 24 == 0`); against a value in a register, one `cmp`, a cycle less on the chain from one bit
    /// to the next (5% fewer cycles). In the padding before the literals; the model's resets write it after
    /// filling the probabilities.
    static var topSlot: Int { 1880 }
    static var topValue: UInt16 { 1 << 8 }

    /// The number of probabilities for literal context bits `lc` and literal position bits `lp`.
    static func count(lc: Int, lp: Int) -> Int { literal + 0x300 << (lc + lp) }

    /// Every probability starts at one half.
    static var initial: UInt16 { 1 << 10 }
}

/// The decoder's state between symbols, kept between LZMA2 chunks.
struct LZMARegisters {
    var range: UInt32 = 0xFFFF_FFFF
    var code: UInt32 = 0
    /// 0 to 11: what the last symbols were (0 to 6 after a literal, 7 to 11 after a match).
    var state = 0
    /// The last four distances (1 or more: the source is `position - rep0`).
    var rep0 = 1
    var rep1 = 1
    var rep2 = 1
    var rep3 = 1
    /// The next byte's offset from the start of the dictionary.
    var position = 0
}

/// A stream's fixed parameters.
struct LZMAModel {
    /// Literal context bits (lc): how many high bits of the previous byte select literal probabilities.
    var lc: Int
    /// The masks of the position's low bits that select literal probabilities (lp) and the rest (pb).
    var literalPositionMask: Int
    var positionMask: Int
    /// The farthest a match may reach.
    var dictionarySize: Int

    init(lc: Int, literalPositionMask: Int, positionMask: Int, dictionarySize: Int) {
        self.lc = lc
        self.literalPositionMask = literalPositionMask
        self.positionMask = positionMask
        self.dictionarySize = max(dictionarySize, LZMAModel.minimumDictionarySize)
    }

    init(properties: LZMAProperties) {
        self.init(
            lc: properties.literalContextBits, literalPositionMask: 1 &<< properties.literalPositionBits &- 1,
            positionMask: 1 &<< properties.positionBits &- 1, dictionarySize: properties.dictionarySize
        )
    }

    /// The smallest dictionary decoders keep, whatever a header says (as `LzmaDec.c` and liblzma).
    static var minimumDictionarySize: Int { 1 << 12 }

    /// lc 3, lp 0, pb 2: the default, what xz, 7-Zip, and Apple's encoders write.
    var isDefault: Bool { lc == 3 && literalPositionMask == 0 && positionMask == 3 }
}

/// How a copy of the decode loop reads and writes, as a type: a constant wherever it's used, however large the loop grows (as a stored property of the
/// decoder it stayed a run-time value once the trees were written out, and every bit tested it).
protocol LZMALoopMode {
    /// Whether input bytes and matches are checked one by one, or margins leave room for a whole symbol.
    static var isCareful: Bool { get }
}

/// A whole symbol's input and output are known to fit.
enum LZMAFast: LZMALoopMode {
    static var isCareful: Bool { @inline(__always) get { false } }
}

/// Every byte checked: a stream's or a chunk's ends.
enum LZMACareful: LZMALoopMode {
    static var isCareful: Bool { @inline(__always) get { true } }
}

/// A range decoder between loops, and in the careful one.
typealias LZMARangeDecoder = LZMABitDecoder<LZMACareful>

/// The range decoder: `range` and `code`, the input, and the probability model, with the bit, tree, length,
/// and distance decoders. A local in the decode loop, so its fields live in registers.
@safe
struct LZMABitDecoder<Mode: LZMALoopMode> {
    var range: UInt32
    var code: UInt32
    /// The next input byte. In careful mode, it may pass `end` (each byte read there is a zero).
    var input: UnsafePointer<UInt8>
    let end: UnsafePointer<UInt8>
    /// The probability model, laid out as `LZMAProbabilities` says.
    let probabilities: UnsafeMutablePointer<UInt16>
    /// Whether to check each byte read against `end`.
    var careful: Bool { @inline(__always) get { Mode.isCareful } }
    /// `1 << 24`, loaded from the model (see `LZMAProbabilities.topSlot`).
    let top: UInt32

    @inline(__always)
    init(
        range: UInt32, code: UInt32, input: UnsafePointer<UInt8>, end: UnsafePointer<UInt8>,
        probabilities: UnsafeMutablePointer<UInt16>
    ) {
        self.range = range
        self.code = code
        // Unsafe: storing pointers. Safe: the caller's input, end, and model, valid while it decodes.
        unsafe self.input = input
        unsafe self.end = end
        unsafe self.probabilities = probabilities
        // Unsafe: a load from the model. Safe: the slot is within it.
        top = UInt32(unsafe probabilities[LZMAProbabilities.topSlot]) &<< 16
    }

    /// The same decoder in another mode.
    @inline(__always)
    init<Other>(_ other: LZMABitDecoder<Other>) {
        // Unsafe: copies this decoder's pointers. Safe: as valid as they are.
        unsafe self.init(range: other.range, code: other.code, input: other.input, end: other.end, probabilities: other.probabilities)
    }

    /// Whether the input is still before `limit` (the fast loop's input limit), or in careful mode, not past
    /// it (the input's end, or a streaming decoder's margin before it).
    @inline(__always)
    func hasInput(before limit: UnsafePointer<UInt8>) -> Bool {
        // Unsafe: comparing pointers only.
        unsafe careful ? input <= limit : input < limit
    }

    /// Shifts in a byte when the range drops below 2^24.
    @inline(always)
    mutating func normalize() {
        if range < top {
            // Unsafe: reads the next input byte. Safe: careful mode checks it against `end`; the fast loop
            // runs only while `LZMALoop.inputMargin` bytes remain, more than a symbol can read.
            let byte: UInt8 = unsafe careful ? (input < end ? input.pointee : 0) : input.pointee
            unsafe input += 1
            range &<<= 8
            code = code &<< 8 | UInt32(byte)
        }
    }

    /// Decodes a bit of a tree with probability `p`, without adapting it.
    ///
    /// The bit selects (`csel`), never branches: it would mispredict on half of a literal's. What's left of the code after a 1 goes through
    /// `optimizerBarrier`: in sight of the subtraction, LLVM rewrites the selection as subtracting the bound or 0, and then subtracts again for the
    /// comparison, eight instructions a bit more in all (27 against 19).
    ///
    /// In the fast loop, the normalization after a bit is deferred to the next one's start; ``finishSteps()`` does the last bit's. (After every bit, as in
    /// careful mode, took 5–9% more cycles.) It's a branch, which predicts well: selecting instead lengthens the chain from one bit to the next.
    @inline(always)
    mutating func step(_ p: UInt32) -> Bool {
        if !careful, range < top {
            // Unsafe: reads the next input byte. Safe: the fast loop runs only while `LZMALoop.inputMargin` bytes remain.
            code = code &<< 8 | UInt32(unsafe input.pointee)
            range &<<= 8
            unsafe input += 1
        }
        let bound = (range &>> 11) &* p
        let rest = optimizerBarrier(code &- bound)
        let one = code >= bound
        range = unpredictableSelect(one, range &- bound, bound)
        code = unpredictableSelect(one, rest, code)
        if careful { normalize() }
        return one
    }

    /// Completes a run of ``step(_:)``s: the last bit's normalization.
    @inline(always)
    mutating func finishSteps() {
        if !careful {
            normalizeWithoutBranch()
        }
    }

    /// A literal after a match, at `base`, with `matchByte` the byte at rep0: while the decoded bits agree with
    /// its bits, each uses the probabilities for that bit of it (0x100 + 0x100 * bit + node); after they
    /// differ, the plain tree's. Both candidates for the next bit's probability are loaded while a bit is
    /// decoded, as in `literal`.
    ///
    /// - Returns: The byte, in the low 8 bits of `symbol`, and its three high bits.
    @inline(always)
    mutating func matchedLiteral(_ base: Int, matchByte: Int) -> (symbol: Int, high: Int) {
        // Unsafe: probability loads and stores. Safe: `base` starts a literal context's 0x300 probabilities;
        // an index is an offset (0, 0x100, or 0x200) plus a node below 0x100, or, for the candidates loaded
        // during the last bit, an offset of 0 or 0x100 plus a node below 0x200: below 0x300.
        let literals = unsafe probabilities + base
        let first = Self.matchedOffset(matchByte, 0) &+ 1
        let second = Self.matchedOffset(matchByte, 1)
        let firstBit = Self.matchBit(matchByte, 0)
        var state = (
            matched: -1, index0: second & ~firstBit &+ 2, index1: second & firstBit &+ 3, index: first,
            p: UInt32(unsafe literals[first])
        )
        unsafe matchedStep(literals, base, matchByte, 0, &state)
        unsafe matchedStep(literals, base, matchByte, 1, &state)
        unsafe matchedStep(literals, base, matchByte, 2, &state)
        let high = state.index & 7
        unsafe matchedStep(literals, base, matchByte, 3, &state)
        unsafe matchedStep(literals, base, matchByte, 4, &state)
        unsafe matchedStep(literals, base, matchByte, 5, &state)
        unsafe matchedStep(literals, base, matchByte, 6, &state)
        unsafe matchedStep(literals, base, matchByte, 7, &state)
        finishSteps()
        // The index after the last bit: an offset (a multiple of 0x100) plus 0x100 + the byte.
        return (state.index, high)
    }

    /// Bit `bit` of `matchByte` (0 the most significant, 0 past the last) as a mask: all ones or 0.
    @inline(always)
    static func matchBit(_ matchByte: Int, _ bit: Int) -> Int {
        bit > 7 ? 0 : 0 &- ((matchByte &>> (7 &- bit)) & 1)
    }

    /// The offset of bit `bit`'s probabilities while the bits agree: 0x100 + 0x100 * the match bit.
    @inline(always)
    static func matchedOffset(_ matchByte: Int, _ bit: Int) -> Int {
        0x100 &+ ((matchByte &<< (bit &+ 1)) & 0x100)
    }

    /// Bit `bit` of `matchedLiteral`. `matched` is all ones while the decoded bits agree with the match byte's,
    /// 0 after; `index` is this bit's index (an offset, a multiple of 0x100, plus the node, below 0x100), and
    /// `index0` and `index1` the next bit's candidates, after a 0 and a 1.
    ///
    /// The candidates for the bit after the next are formed for both outcomes of this bit, before it's
    /// decoded, and selected by it: their loads, in the next step, then start one select after this bit,
    /// off the chain from one bit to the next. (Formed after the select, the index of a matched literal is
    /// a few operations more than a plain one's, and its loads were late for the multiply.)
    @inline(always)
    mutating func matchedStep(
        _ literals: UnsafeMutablePointer<UInt16>, _ base: Int, _ matchByte: Int, _ bit: Int,
        _ state: inout (matched: Int, index0: Int, index1: Int, index: Int, p: UInt32)
    ) {
        var (matched, index0, index1, index, p) = state
        // Unsafe and safe as `matchedLiteral`.
        let p0 = UInt32(unsafe literals[index0])
        let p1 = UInt32(unsafe literals[index1])
        // After this bit (0 or 1) and the next (0 or 1): the offsets while the bits agree, then the indices.
        let matchBit = Self.matchBit(matchByte, bit)
        let nextBit = Self.matchBit(matchByte, bit &+ 1)
        let offset = Self.matchedOffset(matchByte, bit &+ 2)
        let offsetAfter0 = offset & ~nextBit
        let offsetAfter1 = offset & nextBit
        let matched0 = matched & ~matchBit
        let matched1 = matched & matchBit
        let node = (index & 0xFF) &<< 2
        let index00 = matched0 & offsetAfter0 &+ node
        let index01 = matched0 & offsetAfter1 &+ node &+ 1
        let index10 = matched1 & offsetAfter0 &+ node &+ 2
        let index11 = matched1 & offsetAfter1 &+ node &+ 3

        let one = step(p)
        adapt(base &+ index, p, one)
        p = unpredictableSelect(one, p1, p0)
        index = unpredictableSelect(one, index1, index0)
        index0 = unpredictableSelect(one, index10, index00)
        index1 = unpredictableSelect(one, index11, index01)
        matched = unpredictableSelect(one, matched1, matched0)
        state = (matched, index0, index1, index, p)
    }

    /// `normalize` with conditional selects, reading the next byte whether it's needed or not: only where
    /// input remains (the fast loop).
    @inline(always)
    mutating func normalizeWithoutBranch() {
        // Unsafe: reads the next input byte. Safe: the fast loop runs only while `LZMALoop.inputMargin` bytes
        // remain.
        let byte = UInt32(unsafe input.pointee)
        let needs = range < top
        range = unpredictableSelect(needs, range &<< 8, range)
        code = unpredictableSelect(needs, code &<< 8 | byte, code)
        unsafe input += unpredictableSelect(needs, 1, 0) as Int
    }

    /// Decodes a bit with a branch: for decisions that repeat (literal or match, which kind of match).
    @inline(always)
    mutating func decision(_ index: Int) -> Bool {
        // Unsafe: the probability's load and store. Safe: callers pass indices within the model.
        let p = UInt32(unsafe probabilities[index])
        let bound = (range &>> 11) &* p
        if code < bound {
            range = bound
            unsafe probabilities[index] = UInt16(truncatingIfNeeded: p &+ ((1 << 11) &- p) &>> 5)
            normalize()
            return false
        }
        range &-= bound
        code &-= bound
        unsafe probabilities[index] = UInt16(truncatingIfNeeded: p &- p &>> 5)
        normalize()
        return true
    }

    /// A `count`-bit symbol, most significant bit first, from the tree at `base` (nodes 1 to `1 << count - 1`).
    @inline(always)
    mutating func tree(_ base: Int, count: Int) -> Int {
        var node = 1
        // Unsafe: probability loads and stores. Safe: nodes are below `1 << count`, within the tree; the
        // children loaded for the last bit are below `2 << count`, which every tree's base leaves within the
        // model (the last, the repeat length coder's high tree, reaches into the literals).
        var p = UInt32(unsafe probabilities[base &+ 1])
        let raw = unsafe UnsafeRawPointer(probabilities + base)
        for _ in 0..<count {
            unsafe treeStep(raw, base, &node, &p)
        }
        finishSteps()
        return node &- 1 &<< count
    }

    /// One bit of `tree`: decodes node `node` with probability `p`, and moves to its child.
    @inline(always)
    mutating func treeStep(_ raw: UnsafeRawPointer, _ base: Int, _ node: inout Int, _ p: inout UInt32) {
        // Unsafe: the children's load. Safe: as `tree`.
        let children = unsafe raw.loadUnaligned(fromByteOffset: node &<< 2, as: UInt32.self)
        let node0 = node &<< 1
        let node1 = node0 | 1
        let one = step(p)
        adapt(base &+ node, p, one)
        node = unpredictableSelect(one, node1, node0)
        p = unpredictableSelect(one, children &>> 16, children & 0xFFFF)
    }

    /// `tree(base, count: 8)` written out: a literal, and its three high bits.
    ///
    /// Those are the next literal's context at lc 3, and known here five bits before the literal is: the next one's first probability is loaded without
    /// waiting for this one's last bit (12% fewer cycles on literals alone).
    @inline(always)
    mutating func literal(_ base: Int) -> (symbol: Int, high: Int) {
        var node = 1
        // Unsafe: as `tree`: a literal context's 0x300 probabilities hold the children of its last level.
        var p = UInt32(unsafe probabilities[base &+ 1])
        let raw = unsafe UnsafeRawPointer(probabilities + base)
        unsafe treeStep(raw, base, &node, &p)
        unsafe treeStep(raw, base, &node, &p)
        unsafe treeStep(raw, base, &node, &p)
        let high = node & 7
        unsafe treeStep(raw, base, &node, &p)
        unsafe treeStep(raw, base, &node, &p)
        unsafe treeStep(raw, base, &node, &p)
        unsafe treeStep(raw, base, &node, &p)
        unsafe treeStep(raw, base, &node, &p)
        finishSteps()
        return (node, high)
    }

    /// Stores probability `p` at `index`, adapted to the bit decoded with it.
    @inline(always)
    func adapt(_ index: Int, _ p: UInt32, _ one: Bool) {
        // `p - ((p - target) >> 5)`, signed: `p + (2048 - p) >> 5` toward 2048 for a 0, `p - p >> 5` for a 1.
        let target = Int32(bitPattern: unpredictableSelect(one, 0, (1 << 11) - 31))
        let signed = Int32(bitPattern: p)
        // Unsafe: a probability store. Safe: callers pass indices within the model.
        unsafe probabilities[index] = UInt16(truncatingIfNeeded: signed &- ((signed &- target) &>> 5))
    }

    /// A `count`-bit symbol, least significant bit first, from the tree at `base`.
    @inline(always)
    mutating func reverseTree(_ base: Int, count: Int) -> Int {
        var node = 1
        var symbol = 0
        // Unsafe: as `tree`: the specPos trees' last children are below 0x100 past `specPos`, the align
        // tree's below 32 past `align`.
        var p = UInt32(unsafe probabilities[base &+ 1])
        let raw = unsafe UnsafeRawPointer(probabilities + base)
        for index in 0..<count {
            let children = unsafe raw.loadUnaligned(fromByteOffset: node &<< 2, as: UInt32.self)
            let one = step(p)
            adapt(base &+ node, p, one)
            let bit = unpredictableSelect(one, 1, 0) as Int
            node = node &<< 1 | bit
            symbol |= bit &<< index
            p = unpredictableSelect(one, children &>> 16, children & 0xFFFF)
        }
        finishSteps()
        return symbol
    }

    /// `count` bits at a fixed probability of one half, most significant first: two cycles each, a comparison and a selection.
    @inline(always)
    mutating func directBits(_ count: Int) -> Int {
        var result: UInt32 = 0
        for _ in 0..<count {
            range &>>= 1
            let rest = optimizerBarrier(code &- range)
            let one = code >= range
            code = unpredictableSelect(one, rest, code)
            result = result &<< 1 | unpredictableSelect(one, 1, 0)
            normalize()
        }
        return Int(result)
    }

    /// A match length less 2 (0 to 271), from the length coder at `coder`. `positionState` is below 16.
    @inline(always)
    mutating func length(_ coder: Int, positionState: Int) -> Int {
        if !decision(coder) {
            return tree(coder &+ LZMAProbabilities.lengthLow &+ positionState &<< 3, count: 3)
        }
        if !decision(coder &+ 1) {
            return 8 &+ tree(coder &+ LZMAProbabilities.lengthMiddle &+ positionState &<< 3, count: 3)
        }
        return 16 &+ tree(coder &+ LZMAProbabilities.lengthHigh, count: 8)
    }

    /// A match distance less 1, up to `0xFFFF_FFFF` (the end marker), for a match of `length` less 2.
    @inline(always)
    mutating func distance(length: Int) -> Int {
        // `min(length, 3) << 6` selects one of the four slot trees; `distance - slot` is at most 83 for slots
        // 4 to 13, whose trees reach 31 nodes past it.
        // By a branch (the barrier keeps it one), which mostly goes one way: the slot's first probability then doesn't wait for the length.
        var lengthState = 3
        if length < 3 { lengthState = optimizerBarrier(length) }
        let slot = tree(LZMAProbabilities.posSlot &+ lengthState &<< 6, count: 6)
        if slot < 4 { return slot }
        let count = slot &>> 1 &- 1
        var distance = (2 | slot & 1) &<< count
        if slot < 14 {
            distance &+= reverseTree(LZMAProbabilities.specPos &+ distance &- slot, count: count)
        } else {
            distance &+= directBits(count &- 4) &<< 4
            distance &+= reverseTree(LZMAProbabilities.align, count: 4)
        }
        return distance
    }
}

/// The decode loops.
enum LZMALoop {
    /// Input the fast loop leaves for the careful one: more than a symbol reads (at most one byte per bit,
    /// and the longest symbol, a match with a far distance, decodes 48 bits).
    static var inputMargin: Int { 64 }
    /// Output the fast loop leaves: the longest match, plus a wild copy's overrun.
    static var outputMargin: Int { 273 + 32 }

    /// Decodes symbols into `dictionary` from `registers.position` up to `limit` (not past it, and stopping
    /// short of it only for an end marker or, in careful mode, input that ran out).
    ///
    /// - Parameters:
    ///   - limit: The position no match may pass. The fast loop stops `outputMargin` before it.
    ///   - stop: In careful mode, the position to stop starting symbols at: `limit`, or less for a streaming
    ///     decoder (a match started before it may end past it, up to `limit`).
    ///   - inputLimit: The fast loop stops when the input reaches it; the careful one when the input passes it.
    ///   - allowsEndMarker: Whether an end marker (distance `0xFFFF_FFFF`) may end the stream.
    ///   - overrun: The error for a match past `limit`.
    /// - Returns: Whether an end marker was decoded.
    @inline(always)
    static func run<Mode: LZMALoopMode>(
        _ mode: Mode.Type, _ registers: inout LZMARegisters, _ decoder: inout LZMARangeDecoder, dictionary: UnsafeMutablePointer<UInt8>,
        limit: Int, stop carefulStop: Int, inputLimit: UnsafePointer<UInt8>, lc: Int,
        literalPositionMask: Int, positionMask: Int, dictionarySize: Int, allowsEndMarker: Bool, overrun: BytesError
    ) throws(BytesError) -> Bool {
        typealias P = LZMAProbabilities
        let careful = Mode.isCareful
        var rc = LZMABitDecoder<Mode>(decoder)
        var state = registers.state
        var rep0 = registers.rep0, rep1 = registers.rep1, rep2 = registers.rep2, rep3 = registers.rep3
        var position = registers.position
        let stop = careful ? carefulStop : limit &- outputMargin
        var endMarker = false

        // Unsafe: dictionary reads and writes. Safe: writes are below `limit` (checked per match in careful
        // mode; the fast loop stops `outputMargin` before it). Reads are at `position - distance` with
        // `1 <= distance <= position`: new distances are checked against the position, and repeated ones were
        // checked when decoded (positions only grow, and a dictionary reset comes with a state reset, which
        // sets them to 1); a repeat at position 0 is rejected in careful mode, and the fast loop starts at
        // position 1 or later.
        // The previous byte's high lc bits: a literal's context. In careful mode, loaded where it's needed.
        var high = 0
        // Unsafe and safe as below: the fast loop starts at position 1 or later.
        if !careful { high = Int(unsafe dictionary[position &- 1]) &>> (8 &- lc) }
        while unsafe position < stop && rc.hasInput(before: inputLimit) {
            let positionState = position & positionMask
            if !rc.decision(P.isMatch &+ state &<< 4 &+ positionState) {
                // A literal, in one of `1 << (lc + lp)` contexts: the position's low lp bits and the previous
                // byte's high lc bits.
                if careful { high = position == 0 ? 0 : Int(unsafe dictionary[position &- 1]) &>> (8 &- lc) }
                let context = (position & literalPositionMask) &<< lc &+ high
                let literals = P.literal &+ 0x300 &* context
                var symbol = 1
                if state < 7 {
                    (symbol, high) = rc.literal(literals)
                    state = state < 4 ? 0 : state &- 3
                } else {
                    // After a match: the byte at rep0 guides the probabilities.
                    (symbol, high) = rc.matchedLiteral(literals, matchByte: Int(unsafe dictionary[position &- rep0]))
                    state = state < 10 ? state &- 3 : state &- 6
                }
                unsafe dictionary[position] = UInt8(truncatingIfNeeded: symbol)
                if !careful, lc != 3 { high = (symbol & 0xFF) &>> (8 &- lc) }
                position &+= 1
                continue
            }

            var length: Int
            if !rc.decision(P.isRep &+ state) {
                // A match with a new distance.
                length = rc.length(P.lengthCoder, positionState: positionState)
                state = state < 7 ? 7 : 10
                let distance = rc.distance(length: length)
                rep3 = rep2
                rep2 = rep1
                rep1 = rep0
                let reach = position < dictionarySize ? position : dictionarySize
                if distance >= reach {
                    if allowsEndMarker && distance == 0xFFFF_FFFF {
                        endMarker = true
                        break
                    }
                    throw .invalidValue
                }
                rep0 = distance &+ 1
            } else {
                if careful && position == 0 { throw .invalidValue } // Nothing to repeat.
                if !rc.decision(P.isRepG0 &+ state) {
                    if !rc.decision(P.isRep0Long &+ state &<< 4 &+ positionState) {
                        // One byte from rep0.
                        state = state < 7 ? 9 : 11
                        let byte = unsafe dictionary[position &- rep0]
                        unsafe dictionary[position] = byte
                        high = Int(byte) &>> (8 &- lc)
                        position &+= 1
                        continue
                    }
                } else {
                    let distance: Int
                    if !rc.decision(P.isRepG1 &+ state) {
                        distance = rep1
                    } else {
                        if !rc.decision(P.isRepG2 &+ state) {
                            distance = rep2
                        } else {
                            distance = rep3
                            rep3 = rep2
                        }
                        rep2 = rep1
                    }
                    rep1 = rep0
                    rep0 = distance
                }
                length = rc.length(P.repLengthCoder, positionState: positionState)
                state = state < 7 ? 8 : 11
            }
            length &+= 2
            let destination = unsafe dictionary + position
            if careful {
                guard length <= limit &- position else { throw overrun }
                // A `while`, not `for … in`: unoptimized, a range's iterator is an unspecialized generic call per
                // byte (`LESSONS.md`, "Debug test time is `for … in` over ranges").
                var index = 0
                while index < length {
                    unsafe destination[index] = destination[index &- rep0]
                    index &+= 1
                }
            } else if rep0 >= 16 {
                unsafe ZstdCopy.wild16(UnsafeMutableRawPointer(destination), UnsafeRawPointer(destination - rep0), length)
            } else {
                unsafe ZstdCopy.overlapping(UnsafeMutableRawPointer(destination), offset: rep0, count: length)
            }
            position &+= length
            if !careful { high = Int(unsafe dictionary[position &- 1 &- rep0]) &>> (8 &- lc) }
        }

        registers.state = state
        registers.rep0 = rep0
        registers.rep1 = rep1
        registers.rep2 = rep2
        registers.rep3 = rep3
        registers.position = position
        decoder.range = rc.range
        decoder.code = rc.code
        unsafe decoder.input = rc.input
        return endMarker
    }

    /// The fast loop for lc 3, lp 0, pb 2, with those as constants.
    @inline(never)
    static func fastDefault(
        _ registers: inout LZMARegisters, _ decoder: inout LZMARangeDecoder, dictionary: UnsafeMutablePointer<UInt8>,
        limit: Int, inputLimit: UnsafePointer<UInt8>, dictionarySize: Int, allowsEndMarker: Bool
    ) throws(BytesError) -> Bool {
        // Unsafe: the loop's unchecked reads and writes. Safe: `decode` calls the fast loops only with
        // `inputLimit` the input's end less the most one symbol reads, and `limit` within the dictionary; the
        // loop checks matches' distances against what's decoded.
        var localRegisters = registers
        var localDecoder = decoder
        let endMarker = try unsafe run(
            LZMAFast.self, &localRegisters, &localDecoder, dictionary: dictionary, limit: limit, stop: limit, inputLimit: inputLimit,
            lc: 3, literalPositionMask: 0, positionMask: 3, dictionarySize: dictionarySize,
            allowsEndMarker: allowsEndMarker, overrun: .invalidValue
        )
        registers = localRegisters
        decoder = localDecoder
        return endMarker
    }

    /// The fast loop for any lc, lp, and pb.
    @inline(never)
    static func fastGeneral(
        _ registers: inout LZMARegisters, _ decoder: inout LZMARangeDecoder, dictionary: UnsafeMutablePointer<UInt8>,
        limit: Int, inputLimit: UnsafePointer<UInt8>, model: LZMAModel, allowsEndMarker: Bool
    ) throws(BytesError) -> Bool {
        // Unsafe and safe as `fastDefault`.
        var localRegisters = registers
        var localDecoder = decoder
        let endMarker = try unsafe run(
            LZMAFast.self, &localRegisters, &localDecoder, dictionary: dictionary, limit: limit, stop: limit, inputLimit: inputLimit,
            lc: model.lc, literalPositionMask: model.literalPositionMask,
            positionMask: model.positionMask, dictionarySize: model.dictionarySize, allowsEndMarker: allowsEndMarker,
            overrun: .invalidValue
        )
        registers = localRegisters
        decoder = localDecoder
        return endMarker
    }

    /// The careful loop to `limit`, while input remains (reading zeros past the end).
    @inline(__always)
    static func careful(
        _ registers: inout LZMARegisters, _ decoder: inout LZMARangeDecoder, dictionary: UnsafeMutablePointer<UInt8>,
        limit: Int, model: LZMAModel, allowsEndMarker: Bool, overrun: BytesError
    ) throws(BytesError) -> Bool {
        // Unsafe and safe as the full form.
        try unsafe careful(
            &registers, &decoder, dictionary: dictionary, limit: limit, stop: limit, inputLimit: decoder.end, model: model,
            allowsEndMarker: allowsEndMarker, overrun: overrun
        )
    }

    /// The careful loop: every input byte and match checked. It starts symbols while the position is before
    /// `stop` and the input not past `inputLimit`.
    @inline(never)
    static func careful(
        _ registers: inout LZMARegisters, _ decoder: inout LZMARangeDecoder, dictionary: UnsafeMutablePointer<UInt8>,
        limit: Int, stop: Int, inputLimit: UnsafePointer<UInt8>, model: LZMAModel, allowsEndMarker: Bool, overrun: BytesError
    ) throws(BytesError) -> Bool {
        // Unsafe: the loop's pointers. Safe: in careful mode it checks every input byte against `decoder.end` and
        // every match against `limit` and what's decoded.
        var localRegisters = registers
        var localDecoder = decoder
        let endMarker = try unsafe run(
            LZMACareful.self, &localRegisters, &localDecoder, dictionary: dictionary, limit: limit, stop: stop, inputLimit: inputLimit,
            lc: model.lc, literalPositionMask: model.literalPositionMask,
            positionMask: model.positionMask, dictionarySize: model.dictionarySize, allowsEndMarker: allowsEndMarker,
            overrun: overrun
        )
        registers = localRegisters
        decoder = localDecoder
        return endMarker
    }

    /// Decodes from the decoder's input into `dictionary` up to position `limit`: the careful loop for a
    /// dictionary's first symbol, the fast loop while it can run, and the careful loop to the end.
    ///
    /// - Returns: Whether an end marker was decoded. Without one, the position is `limit` unless the input
    ///   ran out (`decoder.input` past `decoder.end`).
    static func decode(
        _ registers: inout LZMARegisters, _ decoder: inout LZMARangeDecoder, dictionary: UnsafeMutablePointer<UInt8>,
        limit: Int, model: LZMAModel, allowsEndMarker: Bool, overrun: BytesError
    ) throws(BytesError) -> Bool {
        if registers.position == 0 && limit > 0 {
            // Unsafe and safe as `careful`.
            if try unsafe careful(
                &registers, &decoder, dictionary: dictionary, limit: 1, model: model, allowsEndMarker: allowsEndMarker,
                overrun: overrun
            ) {
                return true
            }
        }
        // Unsafe: comparing and offsetting input pointers. Safe: `inputLimit` is formed only when the input
        // holds more than the margin.
        let available = unsafe decoder.end - decoder.input
        if registers.position > 0 && available > inputMargin && limit &- registers.position > outputMargin {
            let inputLimit = unsafe decoder.end - inputMargin
            let endMarker: Bool = if model.isDefault {
                try unsafe fastDefault(
                    &registers, &decoder, dictionary: dictionary, limit: limit, inputLimit: inputLimit,
                    dictionarySize: model.dictionarySize, allowsEndMarker: allowsEndMarker
                )
            } else {
                try unsafe fastGeneral(
                    &registers, &decoder, dictionary: dictionary, limit: limit, inputLimit: inputLimit, model: model,
                    allowsEndMarker: allowsEndMarker
                )
            }
            if endMarker { return true }
        }
        return try unsafe careful(
            &registers, &decoder, dictionary: dictionary, limit: limit, model: model, allowsEndMarker: allowsEndMarker,
            overrun: overrun
        )
    }

    /// Sets every probability of `model` to one half and the state and distances to their start.
    ///
    /// - Parameter workspace: The workspace, which holds `model`'s probabilities (checked).
    static func resetState(_ registers: inout LZMARegisters, _ model: LZMAModel, workspace: borrowing LZMAWorkspace) {
        workspace.reset(LZMAProbabilities.count(lc: model.lc, lp: model.literalPositionMask.nonzeroBitCount))
        registers.state = 0
        registers.rep0 = 1
        registers.rep1 = 1
        registers.rep2 = 1
        registers.rep3 = 1
    }

    /// Decodes one LZMA2 chunk's LZMA data, `packed` bytes at `input`, into `dictionary` up to position `limit`:
    /// it must fill the chunk exactly, consume its input exactly, and leave the range decoder finished.
    ///
    /// - Throws: ``BytesError/invalidValue`` for anything else.
    static func decodeChunk(
        _ input: UnsafePointer<UInt8>, packed: Int, _ registers: inout LZMARegisters, model: LZMAModel,
        dictionary: UnsafeMutablePointer<UInt8>, limit: Int, probabilities: UnsafeMutablePointer<UInt16>
    ) throws(BytesError) {
        // Unsafe: the range decoder's first five bytes, and the chunk's end. Safe: the caller checked that the
        // input holds `packed` bytes, and they're checked here to be at least 5; and that the dictionary holds
        // `limit` bytes.
        guard packed >= 5, unsafe input[0] == 0 else { throw .invalidValue }
        let code = unsafe UInt32(input[1]) &<< 24 | UInt32(input[2]) &<< 16 | UInt32(input[3]) &<< 8 | UInt32(input[4])
        var decoder = unsafe LZMARangeDecoder(
            range: 0xFFFF_FFFF, code: code, input: input + 5, end: input + packed, probabilities: probabilities
        )
        _ = try unsafe decode(
            &registers, &decoder, dictionary: dictionary, limit: limit, model: model, allowsEndMarker: false,
            overrun: .invalidValue
        )
        guard registers.position == limit, unsafe decoder.input == decoder.end, decoder.code == 0 else {
            throw .invalidValue
        }
    }

    /// Decodes what must be an end marker, at `registers.position`: a match whose distance is `0xFFFF_FFFF`.
    ///
    /// - Throws: ``BytesError/invalidValue`` for anything else.
    static func decodeEndMarker(_ registers: inout LZMARegisters, _ decoder: inout LZMARangeDecoder, model: LZMAModel) throws(BytesError) {
        typealias P = LZMAProbabilities
        var rc = decoder
        let positionState = registers.position & model.positionMask
        guard rc.decision(P.isMatch &+ registers.state &<< 4 &+ positionState), !rc.decision(P.isRep &+ registers.state) else {
            throw .invalidValue
        }
        let length = rc.length(P.lengthCoder, positionState: positionState)
        guard rc.distance(length: length) == 0xFFFF_FFFF else { throw .invalidValue }
        decoder = rc
    }
}
