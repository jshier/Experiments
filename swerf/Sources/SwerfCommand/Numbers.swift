internal import BytesCommandLine
internal import Darwin

/// Numbers as C's `printf` writes them, which reports are laid out by.
package enum Numbers {
    /// `%WIDTH.DECIMALSf`; a negative width is for the left.
    package static func fixed(_ value: Double, _ decimals: Int, width: Int = 0) -> String { text("%*.*f", Int32(width), Int32(decimals), value) }
    /// `%.DIGITSg`.
    package static func general(_ value: Double, _ digits: Int) -> String { text("%.*g", Int32(digits), value) }
    package static func padded(_ value: Int, width: Int) -> String {
        let text = String(value)
        return String(repeating: " ", count: max(width - text.utf8.count, 0)) + text
    }

    private static func text(_ format: StaticString, _ arguments: any CVarArg...) -> String {
        withUnsafeTemporaryAllocation(byteCount: 400, alignment: 1) { room in
            // Unsafe: C reads the format and its arguments, and fills the room. Safe: the formats above say what's passed with them, the room's size is told, and
            // it holds the longest number (309 digits).
            let count = format.withUTF8Buffer { format in
                unsafe withVaList(arguments) { list in
                    unsafe vsnprintf(room.baseAddress!.assumingMemoryBound(to: CChar.self), room.count, UnsafeRawPointer(format.baseAddress!).assumingMemoryBound(to: CChar.self), list)
                }
            }
            return unsafe String(decoding: room.prefix(max(min(Int(count), room.count - 1), 0)), as: UTF8.self)
        }
    }

    /// An amount in four places with its unit, as iperf3's `unit_snprintf` has it: `2.85 GByte`, `24.2 Gbit`.
    ///
    /// - Parameter unit: `-f`'s letter: capitals count bytes in 1024s, others bits in 1000s; `A` and `a` choose what fits.
    package static func amount(_ byteCount: Double, _ unit: Character) -> String {
        let isBytes = unit.isUppercase, step = isBytes ? 1024.0 : 1000.0
        var value = isBytes ? byteCount : byteCount * 8, power = 0
        if unit == "a" || unit == "A" {
            while value >= step, power < 4 { (value, power) = (value / step, power + 1) }
        } else {
            power = switch unit { case "k", "K": 1 case "m", "M": 2 case "g", "G": 3 case "t", "T": 4 default: 0 }
            for _ in 0..<power { value /= step }
        }
        let prefix = ["", "K", "M", "G", "T"][power]
        return "\(fixed(value, value < 9.995 ? 2 : value < 99.95 ? 1 : 0, width: 4)) \(prefix)\(isBytes ? "Byte" : "bit")"
    }

    /// The time in a format of `strftime`'s, in as much room as iperf3 has for it.
    package static func time(_ seconds: Int, _ format: String, isUTC: Bool) -> String {
        String(decoding: CTime.text(seconds, Array(format.utf8), isUTC: isUTC, capacity: 100), as: UTF8.self)
    }
}
