import Bytes
import BytesTestSupport
import Testing

/// ``UTF16Text`` beside `String(decoding:as:)`, in both byte orders, at every length around its eight units a step.
@Suite struct UTF16TextTests {
    static func bytes(_ units: some Sequence<UInt16>, _ byteOrder: ByteOrder) -> [UInt8] {
        units.flatMap { byteOrder == .littleEndian ? [UInt8($0 & 0xFF), UInt8($0 >> 8)] : [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }

    /// The units that stand alone though they're surrogates.
    static func unpairedCount(_ units: ArraySlice<UInt16>) -> Int {
        var count = 0, iterator = units.makeIterator(), decoder = UTF16()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue: continue
            case .error: count += 1
            case .emptyInput: return count
            }
        }
    }

    /// `units` as a string, and appended, in either order; `odd` starts the text at an odd address.
    static func check(_ units: ArraySlice<UInt16>, odd: Bool = false) {
        let expected = Array(String(decoding: units, as: UTF16.self).utf8), unpaired = unpairedCount(units)
        for order in [ByteOrder.littleEndian, .bigEndian] {
            let stored = (odd ? [0x41] : []) + bytes(units, order)
            let text = stored.span.bytes.extracting(droppingFirst: odd ? 1 : 0)
            #expect(Array(UTF16Text.string(text, order).utf8) == expected, "\(units), \(order)")
            var output = Array("before".utf8)
            let count = UTF16Text.appendUTF8(of: text, order, to: &output)
            #expect(output.elementsEqual(Array("before".utf8) + expected), "\(units), \(order)")
            #expect(count == unpaired, "\(units), \(order)")
        }
    }

    /// Units of one length, of all of them, at the edges between them, and halves of pairs in any order.
    static let alphabets: [[UInt16]] = [
        [0x61, 0x2F, 0x00, 0x7F], [0x80, 0x7FF, 0xE9, 0x416], [0x800, 0xD7FF, 0xE000, 0xFFFF, 0x4E00, 0xFFFD, 0xFEFF], [0xD83D, 0xDE00], [0xD800, 0xDBFF, 0xDC00, 0xDFFF],
        [0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0xE9], [0x416, 0x417, 0x418, 0x419, 0x20], [0x8CC7, 0x6599, 0x306E, 0x2F, 0xE9],
        [0x00, 0x7F, 0x80, 0x7FF, 0x800, 0xD7FF, 0xD800, 0xDBFF, 0xDC00, 0xDFFF, 0xE000, 0xFFFF],
    ]

    @Test(arguments: alphabets.indices) func asStringDecodes(_ alphabet: Int) {
        var random = SplitMix64(seed: UInt64(alphabet) + 1)
        let units = (0..<200).map { _ in Self.alphabets[alphabet].randomElement(using: &random)! }
        for count in 0...100 { Self.check(units[(100 - count)..<100], odd: count % 3 == 0) }
        for start in 0..<100 { Self.check(units[start..<(start + 16)]) }
    }

    /// Runs of each length, with one unit of another among them at each place.
    @Test func runsWithOneOther() {
        let runs: [UInt16] = [0x61, 0xE9, 0x4E00], others: [UInt16] = [0x7F, 0x80, 0x7FF, 0x800, 0xD7FF, 0xD83D, 0xDE00, 0xE000, 0xFFFF]
        for run in runs {
            for other in others {
                for place in 0..<26 {
                    var units = [UInt16](repeating: run, count: 26)
                    units[place] = other
                    Self.check(units[...])
                    if other == 0xD83D, place < 25 {
                        units[place + 1] = 0xDE00
                        Self.check(units[...])
                    }
                }
            }
        }
    }

    /// Every unit by itself, and after another.
    @Test func everyUnit() {
        var expected = [UInt8](), units = [UInt16]()
        for unit in UInt16.min ... .max {
            units.append(unit)
            // (Between surrogates another unit, so that they stand alone.)
            units.append(0x2E)
        }
        expected.append(contentsOf: String(decoding: units, as: UTF16.self).utf8)
        for order in [ByteOrder.littleEndian, .bigEndian] {
            var output = [UInt8]()
            #expect(UTF16Text.appendUTF8(of: Self.bytes(units, order).span.bytes, order, to: &output) == 0x800)
            #expect(output == expected)
        }
    }

    @Test func findsAUnit() {
        for count in 0...40 {
            for order in [ByteOrder.littleEndian, .bigEndian] {
                // The unit's bytes also lie across two others, which isn't one.
                var units = [UInt16](repeating: 0x0100, count: count)
                #expect(UTF16Text.firstIndex(of: 0x0001, in: Self.bytes(units, order).span.bytes, order) == nil)
                for place in 0..<count {
                    units[place] = 0x0001
                    #expect(UTF16Text.firstIndex(of: 0x0001, in: Self.bytes(units, order).span.bytes, order) == place)
                    #expect(UTF16Text.firstIndex(of: 0x0001, in: ([0x55] + Self.bytes(units, order)).span.bytes.extracting(droppingFirst: 1), order) == place)
                    units[place] = 0x0100
                }
            }
        }
    }

    /// Half a unit at the end isn't one.
    @Test func oddCounts() {
        let bytes: [UInt8] = [0x41, 0x00, 0x42]
        #expect(UTF16Text.string(bytes.span.bytes, .littleEndian) == "A")
        #expect(UTF16Text.string(bytes.span.bytes.extracting(first: 1), .littleEndian).isEmpty)
        #expect(UTF16Text.firstIndex(of: 0x42, in: bytes.span.bytes, .littleEndian) == nil)
        var output: [UInt8] = []
        #expect(UTF16Text.appendUTF8(of: bytes.span.bytes.extracting(first: 1), .bigEndian, to: &output) == 0 && output.isEmpty)
    }

    /// Spare room stays as it was: a password converted into an array leaves nothing past its bytes.
    @Test func writesNothingPastTheText() {
        var random = SplitMix64(seed: 7)
        for count in 1...60 {
            let units = (0..<count).map { _ in Self.alphabets[8].randomElement(using: &random)! }
            var output = [UInt8](repeating: 0xAA, count: 3 * count + 16)
            output.removeAll(keepingCapacity: true)
            UTF16Text.appendUTF8(of: Self.bytes(units, .littleEndian).span.bytes, .littleEndian, to: &output)
            // Unsafe: the array's spare room, which was initialized before it was emptied (bytes need no destroying). Safe: within its capacity.
            let isUntouched = output.withUnsafeMutableBufferPointer { buffer in
                unsafe UnsafeBufferPointer(start: buffer.baseAddress! + buffer.count, count: 3 * count + 16 - buffer.count).allSatisfy { $0 == 0xAA }
            }
            #expect(isUntouched, "\(count)")
        }
    }
}
