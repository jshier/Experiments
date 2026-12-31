/// Numbers as the tools show them to people, in English as the rest of what they say: what Foundation's format styles give in `en_US`
/// (`ReadableNumbersTests` compares them), without loading it, which costs every launch.
package enum ReadableNumbers {
    /// `1,234`.
    package static func grouped(_ number: some BinaryInteger) -> String {
        let digits = Array(String(number.magnitude).utf8)
        var text = number < 0 ? "-" : ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index).isMultiple(of: 3) { text += "," }
            text.unicodeScalars.append(Unicode.Scalar(digit))
        }
        return text
    }

    /// `1,234.5`: one digit after the point, always. For seconds, which are finite and not negative.
    package static func tenths(_ number: Double) -> String {
        let tenths = UInt64(exactly: (number * 10).rounded(.toNearestOrEven)) ?? 0
        return "\(grouped(tenths / 10)).\(tenths % 10)"
    }

    /// `61%`, of a fraction that isn't negative.
    package static func percent(_ fraction: Double) -> String {
        "\(grouped(UInt64(exactly: (fraction * 100).rounded(.toNearestOrEven)) ?? 0))%"
    }

    /// A size as the Finder writes it: `512 bytes`, `312 kB`, `312.4 MB`, `6.52 GB`.
    package static func fileSize(_ count: UInt64) -> String {
        switch count {
        case 0: return "Zero kB"
        case 1: return "1 byte"
        case ..<999: return "\(count) bytes"
        case 999: return "1 kB" // (Foundation's, which the app shows too.)
        default: break
        }
        // Each unit with the digits it gets after the point. What rounds up to a thousand of one is one of the next.
        let units: [(name: String, size: UInt64, digits: Int)] = [
            ("kB", 1000, 0), ("MB", 1_000_000, 1), ("GB", 1_000_000_000, 2), ("TB", 1_000_000_000_000, 2), ("PB", 1_000_000_000_000_000, 2),
        ]
        for (index, unit) in units.enumerated() {
            // In the unit's last digit, half to even.
            let scale: UInt64 = unit.digits == 0 ? 1 : unit.digits == 1 ? 10 : 100
            let step = unit.size / scale
            var rounded = count / step
            let rest = count % step
            if rest > step / 2 || (rest == step / 2 && !rounded.isMultiple(of: 2)) { rounded += 1 }
            guard rounded < 1000 * scale || index == units.count - 1 else { continue }
            var fraction = String(rounded % scale + scale).dropFirst()
            while fraction.last == "0" { fraction.removeLast() }
            return grouped(rounded / scale) + (fraction.isEmpty ? "" : ".\(fraction)") + " " + unit.name
        }
        return "" // (The last unit always returns.)
    }

    /// `LZFSE`, `LZFSE and zlib`, `LZFSE, LZVN, and zlib`.
    package static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        case 2: "\(items[0]) and \(items[1])"
        default: items.dropLast().joined(separator: ", ") + ", and \(items[items.count - 1])"
        }
    }
}
