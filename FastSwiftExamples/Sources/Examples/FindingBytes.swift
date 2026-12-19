import Bytes

// Count the delimiters in text: the "\n" bytes and the "," bytes. This is delimiter counting, not CSV parsing: no
// variant knows about quoted commas (a comma inside quotes counts), and none treats "\r\n" specially (the "\r" is
// just another byte). A CSV's lines are newlines (+ 1 if the last line has no newline) and its fields commas + lines.
public struct DelimiterCounts: Equatable {
    public var newlines: Int
    public var commas: Int
    public init(newlines: Int, commas: Int) { (self.newlines, self.commas) = (newlines, commas) }
}

private let newline = UInt8(ascii: "\n")
private let comma = UInt8(ascii: ",")

/// Step 0, what people write: split into lines, split each line into fields. `omittingEmptySubsequences: false`
/// keeps blank lines and the empty last piece, so the counts are the delimiter counts: pieces - 1.
/// Caveat for Character-based code: Swift treats "\r\n" as ONE Character that is not "\n", so text with CRLF line
/// ends is not split at all and this version counts 0 newlines there (the other versions count the "\n" bytes).
@inline(never)
public func countStep0(_ text: String) -> DelimiterCounts {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    var commas = 0
    for line in lines { commas += line.split(separator: ",", omittingEmptySubsequences: false).count - 1 }
    return DelimiterCounts(newlines: lines.count - 1, commas: commas)
}

/// Step 1, bytes: walk the UTF-8 view with `firstIndex(of:)`, once for each delimiter.
@inline(never)
public func countStep1(_ text: String) -> DelimiterCounts {
    let utf8 = text.utf8
    func count(_ byte: UInt8) -> Int {
        var total = 0
        var index = utf8.startIndex
        while let next = utf8[index...].firstIndex(of: byte) {
            total += 1
            index = utf8.index(after: next)
        }
        return total
    }
    return DelimiterCounts(newlines: count(newline), commas: count(comma))
}

/// Step 2, a `Span<UInt8>` and a scalar loop. (`+= 1` traps on overflow, which is a check in the loop.)
@inline(never)
public func countStep2(_ bytes: Span<UInt8>) -> DelimiterCounts {
    var newlines = 0
    var commas = 0
    for index in bytes.indices {
        let byte = bytes[index]
        if byte == newline { newlines += 1 }
        if byte == comma { commas += 1 }
    }
    return DelimiterCounts(newlines: newlines, commas: commas)
}

/// Step 2 with wrapping adds (`&+=`): the same loop without the overflow traps, to see whether LLVM then vectorizes it.
@inline(never)
public func countStep2Wrapping(_ bytes: Span<UInt8>) -> DelimiterCounts {
    var newlines = 0
    var commas = 0
    for index in bytes.indices {
        let byte = bytes[index]
        if byte == newline { newlines &+= 1 }
        if byte == comma { commas &+= 1 }
    }
    return DelimiterCounts(newlines: newlines, commas: commas)
}

/// Step 3, 16 bytes at a time with `SIMD16<UInt8>`, generic Swift: compare two vectors (a splat of the byte, not a
/// scalar: scalar-operand compares are lane by lane on Swift 6.4), count the lanes with a masked sum.
@inline(never)
public func countStep3(_ bytes: Span<UInt8>) -> DelimiterCounts {
    let newlines = SIMD16<UInt8>(repeating: newline)
    let commas = SIMD16<UInt8>(repeating: comma)
    let ones = SIMD16<UInt8>(repeating: 1)
    let zero = SIMD16<UInt8>()
    var newlineTotal = 0
    var commaTotal = 0
    let blockCount = bytes.count / 16
    bytes.withUnsafeBufferPointer { buffer in
        let raw = UnsafeRawBufferPointer(buffer)
        var newlineLanes = SIMD16<UInt8>()
        var commaLanes = SIMD16<UInt8>()
        var pending = 0
        for block in 0..<blockCount {
            // Safe: block < bytes.count / 16, so the 16 bytes at block * 16 are inside the buffer.
            let vector = unsafe raw.loadUnaligned(fromByteOffset: block * 16, as: SIMD16<UInt8>.self)
            // A comparison of two vectors is one `cmeq`; selecting 1 where it matched makes a per-lane count to accumulate.
            newlineLanes &+= zero.replacing(with: ones, where: vector .== newlines)
            commaLanes &+= zero.replacing(with: ones, where: vector .== commas)
            pending += 1
            if pending == 255 { // the byte lanes would overflow: widen into the totals
                newlineTotal += Int(SIMD16<UInt16>(truncatingIfNeeded: newlineLanes).wrappedSum())
                commaTotal += Int(SIMD16<UInt16>(truncatingIfNeeded: commaLanes).wrappedSum())
                newlineLanes = .zero
                commaLanes = .zero
                pending = 0
            }
        }
        newlineTotal += Int(SIMD16<UInt16>(truncatingIfNeeded: newlineLanes).wrappedSum())
        commaTotal += Int(SIMD16<UInt16>(truncatingIfNeeded: commaLanes).wrappedSum())
    }
    for index in (blockCount * 16)..<bytes.count {
        if bytes[index] == newline { newlineTotal += 1 }
        if bytes[index] == comma { commaTotal += 1 }
    }
    return DelimiterCounts(newlines: newlineTotal, commas: commaTotal)
}

/// Step 4, Bytes' counting scanner: the same compares as step 3, but each count spread over four counters, so no add
/// waits on the one before it, and both delimiters counted in one pass over the bytes.
@inline(never)
public func countStep4(_ bytes: Span<UInt8>) -> DelimiterCounts {
    let (newlines, commas) = bytes.bytes.countBytes({ $0.matching(newline) }, { $0.matching(comma) })
    return DelimiterCounts(newlines: newlines, commas: commas)
}
