let byteValues: [UInt8] = {
    var values = [UInt8](repeating: 0xFF, count: 256)
    for (value, byte) in alphabet.utf8.enumerated() { values[Int(byte)] = UInt8(value) }
    return values
}()

// Step 1, bytes, not Characters: the same loop over `utf8`, with a 256-entry array in place of the dictionary.
// No grapheme breaking and no hashing; `=` is byte 61.
@inline(never)
public func decodeStep1(_ string: String) -> [UInt8]? {
    guard string.utf8.count % 4 == 0 else { return nil }
    var output: [UInt8] = []
    var bits: UInt32 = 0
    var bitCount = 0
    var padding = 0
    for byte in string.utf8 {
        if byte == UInt8(ascii: "=") {
            padding += 1
            continue
        }
        let value = byteValues[Int(byte)]
        guard padding == 0, value != 0xFF else { return nil }
        bits = bits << 6 | UInt32(value)
        bitCount += 6
        if bitCount >= 8 {
            bitCount -= 8
            output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
        }
    }
    // Strict, as RFC 4648 section 3.5 allows: at most 2 padding characters, and the leftover bits must be zero.
    return padding <= 2 && bits & ((1 << UInt32(bitCount)) - 1) == 0 ? output : nil
}
