import BytesTestSupport
import NativeStuffIt
import Testing

/// StuffIt X's header bits (`StuffItX.Bits`), read a word at a time, against the format's definition read a bit at a time:
/// the same values, positions, and errors, on random bits cut at every length.
struct StuffItXBitsTests {
    /// The definition, over an array of bytes.
    struct Reference {
        var bytes: [UInt8]
        var bitPosition: Int
        var position: Int { (bitPosition + 7) / 8 }

        mutating func bit() throws(StuffItError) -> UInt64 {
            guard bitPosition / 8 < bytes.count else { throw .truncated("the StuffIt X headers") }
            defer { bitPosition += 1 }
            return UInt64(bytes[bitPosition / 8] >> UInt8(bitPosition % 8) & 1)
        }

        mutating func p2() throws(StuffItError) -> UInt64 {
            var count = 1
            while try bit() == 1 {
                count += 1
                guard count < 64 else { throw .invalidHeader("StuffIt X number (past 64 bits)") }
            }
            var value: UInt64 = 0, place: UInt64 = 1
            while count > 0 {
                guard place != 0 else { throw .invalidHeader("StuffIt X number (past 64 bits)") }
                if try bit() == 1 {
                    count -= 1
                    value |= place
                }
                place &<<= 1
            }
            return value &- 1
        }

        mutating func integer(bytes count: Int) throws(StuffItError) -> UInt64 {
            var value: UInt64 = 0
            for _ in 0..<count {
                var byte: UInt64 = 0
                for place in 0..<8 {
                    byte |= try bit() << UInt64(place)
                }
                value = value << 8 | byte
            }
            return value
        }

        mutating func skip(bytes count: Int) throws(StuffItError) {
            for _ in 0..<count {
                _ = try integer(bytes: 1)
            }
        }

        mutating func take(_ count: Int) throws(StuffItError) -> Range<Int> {
            guard count <= bytes.count - position else { throw .truncated("the StuffIt X headers") }
            let start = position
            bitPosition = (start + count) * 8
            return start..<(start + count)
        }
    }

    /// Both readers through one sequence of reads, until one throws.
    private func compare(_ bytes: [UInt8], operations: UInt64) {
        var reference = Reference(bytes: bytes, bitPosition: 0)
        var bits = StuffItX.Bits(bytes.span.bytes, at: 0)
        var random = SplitMix64(seed: operations)
        while true {
            let operation = random.next() % 16
            let count = [1, 2, 4, 8, 3][Int(random.next() % 5)]
            var expected: Result<UInt64, StuffItError>, got: Result<UInt64, StuffItError>
            do throws(StuffItError) {
                switch operation {
                case 0..<9: expected = try .success(reference.p2())
                case 9..<12: expected = try .success(reference.bit())
                case 12, 13: expected = try .success(reference.integer(bytes: count))
                case 14: try reference.skip(bytes: count); expected = .success(0)
                default: expected = try .success(UInt64(reference.take(count).lowerBound))
                }
            } catch { expected = .failure(error) }
            do throws(StuffItError) {
                switch operation {
                case 0..<9: got = try .success(bits.p2())
                case 9..<12: got = try .success(bits.bit())
                case 12, 13: got = try .success(bits.integer(bytes: count))
                case 14: try bits.skip(bytes: count); got = .success(0)
                default: got = try .success(UInt64(bits.take(count).lowerBound))
                }
            } catch { got = .failure(error) }
            switch (expected, got) {
            case let (.success(first), .success(second)):
                guard first == second, reference.position == bits.position else {
                    Issue.record("operation \(operation) of \(bytes): \(first) at \(reference.position), got \(second) at \(bits.position)")
                    return
                }
            case let (.failure(first), .failure(second)):
                #expect("\(first)" == "\(second)", "operation \(operation) of \(bytes)")
                return
            default:
                Issue.record("operation \(operation) of \(bytes): \(expected), got \(got)")
                return
            }
        }
    }

    @Test func readsAsADefinitionReaderDoes() {
        var random = SplitMix64(seed: 0x5157)
        for round in 0..<400 {
            // Mostly 1s, mostly 0s, or even: long counts, long values, and ordinary numbers.
            let bytes = (0..<Int(random.next() % 40)).map { _ in
                let byte = UInt8(truncatingIfNeeded: random.next()), other = UInt8(truncatingIfNeeded: random.next())
                return round % 3 == 0 ? byte | other : round % 3 == 1 ? byte & other : byte
            }
            for cut in 0...bytes.count {
                compare(Array(bytes[..<cut]), operations: UInt64(round))
            }
        }
    }

    /// All 1s, past the limit; a count of 62 ones and its value, the longest numbers; a value whose last 1 never comes, or
    /// comes past one refill.
    static let limits: [[UInt8]] = {
        let ones = [UInt8](repeating: 0xFF, count: 16)
        var longest = ones
        longest[7] = 0x3F
        var endless = [UInt8](repeating: 0, count: 21)
        endless[0] = 1
        var late = [UInt8](repeating: 0, count: 9)
        late[0] = 1
        late[8] = 2
        return [ones, longest, endless, late, [], [0], [1], [0xFE], [2]]
    }()

    @Test(arguments: limits)
    func numbersAtTheLimits(_ bytes: [UInt8]) {
        for lead in 0..<8 {
            var reference = Reference(bytes: bytes, bitPosition: 0)
            var bits = StuffItX.Bits(bytes.span.bytes, at: 0)
            for _ in 0..<lead where !bytes.isEmpty {
                _ = try? reference.bit()
                _ = try? bits.bit()
            }
            let expected = Result { () throws(StuffItError) in try reference.p2() }
            var got: Result<UInt64, StuffItError>
            do throws(StuffItError) { got = try .success(bits.p2()) } catch { got = .failure(error) }
            #expect("\(expected)" == "\(got)", "\(lead) bits in")
        }
    }
}
