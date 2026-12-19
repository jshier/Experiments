// Step 5, branch-free arithmetic: each character's value is computed from range masks instead of read from a table,
// so the loop has no gathers. Invalid characters become 0xFF; every group's values are ORed into `invalid`, checked
// once after the loop, so nothing inside it exits early.
@inline(always)
private func inRange(_ c: UInt8, _ low: UInt8, _ high: UInt8) -> UInt8 {
    // 0xFF when low <= c <= high, else 0: a comparison widened to 0 or 1, then negated.
    let inside: UInt8 = c &- low <= high &- low ? 1 : 0
    return 0 &- inside
}

@inline(always)
private func value(of c: UInt8) -> UInt8 {
    let upper = inRange(c, 65, 90), lower = inRange(c, 97, 122), digit = inRange(c, 48, 57)
    let plus = inRange(c, 43, 43), slash = inRange(c, 47, 47)
    let value = upper & (c &- 65) | lower & (c &- 71) | digit & (c &+ 4) | plus & 62 | slash & 63
    return value | ~(upper | lower | digit | plus | slash)
}

@inline(never)
public func decodeStep5(_ input: Span<UInt8>) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    guard count > 0 else { return [] }
    let padding = (input[count - 1] == UInt8(ascii: "=") ? 1 : 0) + (input[count - 2] == UInt8(ascii: "=") ? 1 : 0)
    var bytes = [UInt8](repeating: 0, count: count / 4 * 3 - padding)
    var output = bytes.mutableSpan
    let groups = count / 4 - 1
    // As in step 4c: the one check that makes every index below safe (input up to groups * 4 - 1, output up to
    // groups * 3 - 1).
    precondition(groups * 4 <= input.count && groups * 3 <= output.count)
    var invalid: UInt8 = 0
    for group in 0..<groups {
        // Safe: group < groups, and the precondition above covers every unchecked index in this loop.
        let a = unsafe value(of: input[unchecked: group * 4]), b = unsafe value(of: input[unchecked: group * 4 + 1])
        let c = unsafe value(of: input[unchecked: group * 4 + 2]), d = unsafe value(of: input[unchecked: group * 4 + 3])
        invalid |= a | b | c | d
        unsafe output[unchecked: group * 3] = a << 2 | b >> 4
        unsafe output[unchecked: group * 3 + 1] = b << 4 | c >> 2
        unsafe output[unchecked: group * 3 + 2] = c << 6 | d
    }
    guard invalid < 64 else { return nil }
    let a = value(of: input[count - 4]), b = value(of: input[count - 3])
    let c = padding == 2 ? 0 : value(of: input[count - 2])
    let d = padding >= 1 ? 0 : value(of: input[count - 1])
    guard (a | b | c | d) < 64, padding < 2 || b << 4 == 0, padding < 1 || c << 6 == 0 else { return nil }
    let last = output.count - (3 - padding)
    output[last] = a << 2 | b >> 4
    if padding < 2 { output[last + 1] = b << 4 | c >> 2 }
    if padding < 1 { output[last + 2] = c << 6 | d }
    return bytes
}
