let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

let characterValues: [Character: UInt8] = {
    var values: [Character: UInt8] = [:]
    for (value, character) in alphabet.enumerated() { values[character] = UInt8(value) }
    return values
}()

// Step 0, what people write: walk the String's Characters, look each up in a dictionary, collect bits, append bytes.
@inline(never)
public func decodeStep0(_ string: String) -> [UInt8]? {
    guard string.count % 4 == 0 else { return nil }
    var output: [UInt8] = []
    var bits: UInt32 = 0
    var bitCount = 0
    var padding = 0
    for character in string {
        if character == "=" {
            padding += 1
            continue
        }
        guard padding == 0, let value = characterValues[character] else { return nil }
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
