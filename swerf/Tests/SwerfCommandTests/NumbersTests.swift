import BytesTestSupport
import Darwin
import SwerfCommand
import Testing

/// Numbers as reports have them, against `printf` and iperf3's `unit_snprintf`.
struct NumbersTests {
    private static func printed(_ format: String, _ arguments: any CVarArg...) -> String {
        var room = [CChar](repeating: 0, count: 1000)
        _ = withVaList(arguments) { vsnprintf(&room, room.count, format, $0) }
        return String(decoding: room.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// `unit_snprintf`, line by line.
    private static func reference(_ value: Double, _ unit: Character) -> String {
        let isBytes = isupper(Int32(unit.asciiValue!)) != 0, step = isBytes ? 1024.0 : 1000.0
        let labels = isBytes ? ["Byte", "KByte", "MByte", "GByte", "TByte"] : ["bit", "Kbit", "Mbit", "Gbit", "Tbit"]
        var number = isBytes ? value : value * 8, power = 0
        switch unit.uppercased() {
        case "K": power = 1
        case "M": power = 2
        case "G": power = 3
        case "T": power = 4
        default:
            var rest = number
            while rest >= step, power < 4 {
                rest /= step
                power += 1
            }
        }
        number *= pow(1 / step, Double(power))
        return printed(number < 9.995 ? "%4.2f" : number < 99.95 ? "%4.1f" : "%4.0f", number) + " " + labels[power]
    }

    @Test(arguments: Array("aAkKmMgGtT")) func amounts(unit: Character) {
        var random = SplitMix64(seed: 5)
        let edges: [Double] = [0, 1, 9.99, 9.995, 99.94, 99.95, 999.4, 999.5, 1000, 1023, 1024, 1025, 124.99, 125, 1e6, 1.25e6, 0x1p20, 0x1p30, 1e12, 0x1p40, 0x1p50, 1e18]
        // (With a unit of its own a number may have more digits than a `Double`.)
        for value in edges + (0..<2000).map({ _ in pow(2, Double.random(in: 0..<62, using: &random)) }) where unit.lowercased() == "a" || value < 0x1p45 {
            #expect(Numbers.amount(value, unit) == Self.reference(value, unit), "\(value)")
        }
    }

    @Test func `fixed, general, and padded`() {
        var random = SplitMix64(seed: 6)
        for value in [0, -0.0, 0.5, 1.5, 2.5, -1, 1e300, .infinity, .nan, 0.0005] + (0..<500).map({ _ in Double.random(in: -1000..<1000, using: &random) }) {
            #expect(Numbers.fixed(value, 2, width: 6) == Self.printed("%6.2f", value))
            #expect(Numbers.fixed(value, 2, width: -6) == Self.printed("%-6.2f", value))
            #expect(Numbers.fixed(value, 0) == Self.printed("%.0f", value))
            #expect(Numbers.general(value, 2) == Self.printed("%.2g", value))
        }
        for value in [0, 7, -7, 999, 1000, .max, .min] { #expect(Numbers.padded(value, width: 3) == Self.printed("%3ld", value)) }
    }

    @Test func times() {
        #expect(Numbers.time(0, "%a, %d %b %Y %H:%M:%S %Z", isUTC: true) == "Thu, 01 Jan 1970 00:00:00 UTC")
        #expect(Numbers.time(1_700_000_000, "%Y-%m-%dT%H:%M:%S", isUTC: true) == "2023-11-14T22:13:20")
        #expect(Numbers.time(0, "", isUTC: true).isEmpty)
    }
}
