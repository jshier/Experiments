// Step 3, no lazy global: the table is a literal `InlineArray` (StaticValues.swift), which the compiler puts in
// read-only data, so reading it needs no `swift_once` check. (A table built by a closure is always lazy.)
@inline(never)
public func decodeStep3(_ string: String) -> [UInt8]? {
    let count = string.utf8.count
    var padding = 0
    for byte in string.utf8.reversed().prefix(2) where byte == UInt8(ascii: "=") { padding += 1 }
    guard count % 4 == 0 else { return nil }
    let characterCount = count - padding
    return try? [UInt8](capacity: characterCount * 6 / 8) { (output: inout OutputSpan<UInt8>) throws(InvalidBase64) in
        var bits: UInt32 = 0
        var bitCount = 0
        for byte in string.utf8.prefix(characterCount) {
            let value = staticValues[Int(byte)]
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
