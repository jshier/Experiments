/// Text built as bytes: what `--write-out`, globs, and the progress meter share.
extension [UInt8] {
    mutating func append(_ text: StaticString) {
        // The buffer is the literal's own, static.
        text.withUTF8Buffer { unsafe self.append(contentsOf: $0) }
    }

    /// `number` in decimal, right aligned in `width` with `fill` (`%5d`, `%05d`).
    mutating func appendDecimal(_ number: Int, width: Int = 0, fill: UInt8 = 0x30) {
        var digits = InlineArray<20, UInt8>(repeating: 0)
        var rest = number.magnitude
        var length = 0
        repeat {
            digits[length] = 0x30 &+ UInt8(rest % 10)
            rest /= 10
            length += 1
        } while rest != 0
        let sign = number < 0 ? 1 : 0
        let padding = Swift.max(width - length - sign, 0)
        if sign != 0, fill == 0x30 { append(0x2D) }
        for _ in 0..<padding { append(fill) }
        if sign != 0, fill != 0x30 { append(0x2D) }
        while length > 0 {
            length -= 1
            append(digits[length])
        }
    }
}
