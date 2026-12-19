// Step 4a, span input: the same per-character loop and table as step 3, over a `Span<UInt8>` (contiguous bytes)
// instead of a `String`'s `utf8` view. This isolates what String's index machinery costs.
@inline(never)
public func decodeStep4a(_ input: Span<UInt8>) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    var padding = 0
    if count > 0, input[count - 1] == UInt8(ascii: "=") { padding += 1 }
    if count > 1, input[count - 2] == UInt8(ascii: "=") { padding += 1 }
    let characterCount = count - padding
    return try? [UInt8](capacity: characterCount * 6 / 8) { (output: inout OutputSpan<UInt8>) throws(InvalidBase64) in
        var bits: UInt32 = 0
        var bitCount = 0
        for index in 0..<characterCount {
            let value = staticValues[Int(input[index])]
            guard value != 0xFF else { throw InvalidBase64() }
            bits = bits << 6 | UInt32(value)
            bitCount += 6
            if bitCount >= 8 {
                bitCount -= 8
                output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
            }
        }
        guard bits & ((1 << UInt32(bitCount)) - 1) == 0 else { throw InvalidBase64() }
    }
}
