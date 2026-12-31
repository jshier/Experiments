import ArchiveCommandLine
import BytesTestSupport
import Foundation
import Testing

/// `ReadableNumbers` against Foundation's format styles in `en_US`, which the tools used before.
struct ReadableNumbersTests {
    static let locale = Locale(identifier: "en_US")

    /// Sizes around every power of ten, around what rounds up to the next unit, and at random over all magnitudes.
    static let sizes: [UInt64] = {
        var sizes: Set<UInt64> = [0, 1, 2]
        var power: UInt64 = 1
        for _ in 0..<18 {
            for factor: UInt64 in [1, 2, 9, 10] {
                for offset in -2...2 { sizes.insert(UInt64(clamping: Int64(power * factor / 2) + Int64(offset))) }
            }
            for part: UInt64 in [9_994, 9_995, 9_996, 99_949, 99_950, 99_951, 99_994, 99_995, 99_996] where power >= 100_000 { sizes.insert(power / 100_000 * part) }
            power *= 10
        }
        var random = SplitMix64(seed: 7)
        for _ in 0..<4_000 { sizes.insert(random.next() >> UInt64.random(in: 2...62, using: &random)) }
        return sizes.sorted()
    }()

    @Test func sizesAreFoundations() {
        let style = ByteCountFormatStyle(style: .file, locale: Self.locale)
        for size in Self.sizes where size < 1 << 60 {
            #expect(ReadableNumbers.fileSize(size) == style.format(Int64(size)), "\(size)")
        }
    }

    @Test func numbersAreFoundations() {
        for size in Self.sizes where size < 1 << 60 {
            #expect(ReadableNumbers.grouped(size) == Int64(size).formatted(.number.locale(Self.locale)))
        }
        #expect(ReadableNumbers.grouped(-1_234) == "-1,234")
        for index in 0..<4_000 {
            // Seconds as clocks give them, to 0.1 ms, but for the halves, which a binary fraction is just above or below.
            let seconds = Double(index * 37 + 1) / 10_000 * 13
            #expect(ReadableNumbers.tenths(seconds) == seconds.formatted(.number.precision(.fractionLength(1)).locale(Self.locale)), "\(seconds)")
            let fraction = Double(index) / 3_999
            #expect(ReadableNumbers.percent(fraction) == fraction.formatted(.percent.precision(.fractionLength(0)).locale(Self.locale)), "\(fraction)")
        }
    }

    @Test func listsAreFoundations() {
        let names = ["LZFSE", "LZVN", "zlib", "LZBITMAP"]
        for count in 0...names.count {
            let items = Array(names.prefix(count))
            #expect(ReadableNumbers.list(items) == items.formatted(.list(type: .and).locale(Self.locale)))
        }
    }
}
