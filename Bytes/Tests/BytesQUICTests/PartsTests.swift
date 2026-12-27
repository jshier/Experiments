import Bytes
import BytesCrypto
import BytesQUIC
import BytesTestSupport
import Testing

struct PartsTests {
    /// Ranges against a set of numbers.
    @Test(arguments: 0..<8) func ranges(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        var ranges = NumberRanges(), model: Set<UInt64> = []
        for _ in 0..<400 {
            let lower = random.next() % 120, range = lower..<(lower + random.next() % 12)
            if random.next() % 3 > 0 {
                ranges.insert(range)
                model.formUnion(range)
            } else {
                ranges.remove(range)
                model.subtract(range)
            }
            #expect(Set(ranges.ranges.flatMap(\.self)) == model)
            for (a, b) in zip(ranges.ranges, ranges.ranges.dropFirst()) {
                #expect(a.upperBound < b.lowerBound)
            }
            #expect(ranges.ranges.allSatisfy { !$0.isEmpty })
            let probe = random.next() % 140
            #expect(ranges.contains(probe) == model.contains(probe))
        }
    }

    /// Very many at once go at once: one at a time, each would move all that come after it. (The limit only tells minutes from an instant.)
    @Test(.timeLimit(.minutes(1))) func rangesRemovedTogether() {
        var ranges = NumberRanges()
        for number in 0..<1_000_000 as Range<UInt64> {
            ranges.insert(number * 2..<number * 2 + 1)
        }
        ranges.remove(1..<1_999_996)
        #expect(ranges.ranges == [0..<1, 1_999_996..<1_999_997, 1_999_998..<1_999_999])
    }

    /// A stream's bytes in pieces of every kind, read as they can be.
    @Test(arguments: 0..<8) func receiveBuffer(seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        let data = SampleBytes.random(60_000, seed: seed)
        var buffer = ReceiveBuffer(), output: [UInt8] = [], known = 0
        while output.count < data.count {
            let start = max(0, Int(buffer.end) - 500 + Int(random.next() % 3000)), end = min(data.count, start + Int(random.next() % 1400))
            if start < end {
                try buffer.insert(data.span.bytes.extracting(start..<end), at: UInt64(start))
                known = max(known, end)
            }
            #expect(buffer.highest == known)
            if random.next() % 3 == 0 {
                let count = min(buffer.readable.byteCount, Int(random.next() % 5000))
                output.append(copying: buffer.readable.extracting(first: count))
                buffer.consume(count)
            }
            if random.next() % 8 == 0, buffer.end < data.count {
                // What's missing, so it goes on.
                let next = Int(buffer.end)
                try buffer.insert(data.span.bytes.extracting(next..<min(data.count, next + 700)), at: UInt64(next))
                known = max(known, min(data.count, next + 700))
            }
        }
        #expect(output == data)
    }

    @Test func conflictingData() throws {
        var buffer = ReceiveBuffer()
        try buffer.insert(([1, 2, 3, 4] as [UInt8]).span.bytes, at: 10)
        try buffer.insert(([9, 9, 1, 2] as [UInt8]).span.bytes, at: 8)
        #expect(throws: QUICTransportErrorCode.protocolViolation) { try buffer.insert(([3, 4, 5, 6] as [UInt8]).span.bytes, at: 11) }
        try buffer.insert(([0, 0, 0, 0, 0, 0, 0, 0] as [UInt8]).span.bytes, at: 0)
        #expect(buffer.end == 14)
        #expect(throws: QUICTransportErrorCode.protocolViolation) { try buffer.insert(([1] as [UInt8]).span.bytes, at: 3) }
        #expect([UInt8](copying: buffer.readable) == [0, 0, 0, 0, 0, 0, 0, 0, 9, 9, 1, 2, 3, 4])
        // What was read already isn't compared: it's gone.
        buffer.consume(14)
        try buffer.insert(([7, 7] as [UInt8]).span.bytes, at: 0)
        #expect(buffer.readableByteCount == 0)
    }

    @Test func pieceLimit() throws {
        var buffer = ReceiveBuffer()
        for index in 0..<ReceiveBuffer.maximumPieceCount {
            try buffer.insert(([1] as [UInt8]).span.bytes, at: UInt64(2 * index + 1))
        }
        #expect(throws: QUICTransportErrorCode.internalError) {
            try buffer.insert(([1] as [UInt8]).span.bytes, at: UInt64(2 * ReceiveBuffer.maximumPieceCount + 1))
        }
    }

    /// Pieces sent, lost, and acknowledged in any order: every byte arrives as it was written, and the buffer empties.
    @Test(arguments: 0..<8) func sendBuffer(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        let data = SampleBytes.random(200_000, seed: seed)
        var buffer = SendBuffer(limit: 40_000), written = 0, flying: [Range<UInt64>] = []
        var arrived = [UInt8](repeating: 0, count: data.count), ranges = NumberRanges(), steps = 0
        while !(written == data.count && buffer.isAcknowledged), steps < 100_000 {
            steps += 1
            if written < data.count {
                written += buffer.append(data.span.bytes.extracting(written..<min(data.count, written + Int(random.next() % 9000))))
            }
            if let range = buffer.nextRange(upTo: Int(random.next() % 1300), newLimit: .max) {
                var packet = [UInt8](repeating: 0, count: Int(range.upperBound - range.lowerBound))
                do {
                    var raw = packet.mutableBytes
                    buffer.send(range, into: &raw, at: 0)
                }
                arrived.replaceSubrange(Int(range.lowerBound)..<Int(range.upperBound), with: packet)
                flying.append(range)
            }
            if !flying.isEmpty, random.next() % 2 == 0 || flying.count > 20 {
                let range = flying.remove(at: Int(random.next() % UInt64(flying.count)))
                if random.next() % 3 == 0 {
                    buffer.lose(range)
                    if random.next() % 4 == 0 { buffer.acknowledge(range); ranges.insert(range) } // Late, not lost.
                } else {
                    buffer.acknowledge(range)
                    ranges.insert(range)
                }
            }
        }
        #expect(arrived == data && ranges.ranges == [0..<UInt64(data.count)] && !buffer.hasLost && buffer.freeByteCount == 40_000)
    }

    @Test func transportParameters() throws {
        var parameters = QUICTransportParameters()
        parameters.originalDestinationConnectionID = QUICConnectionID(([1, 2, 3] as [UInt8]).span.bytes)
        parameters.initialSourceConnectionID = .empty
        parameters.statelessResetToken = SIMD16(repeating: 7)
        parameters.maximumIdleTimeout = 30000
        parameters.initialMaximumData = 1 << 30
        parameters.initialMaximumStreamsBidirectional = 1 << 60
        parameters.acknowledgementDelayExponent = 20
        parameters.maximumAcknowledgementDelay = 16383
        parameters.disablesActiveMigration = true
        parameters.activeConnectionIDLimit = 8
        #expect(try QUICTransportParameters(parameters.encoded.span.bytes) == parameters)
        #expect(try QUICTransportParameters(RawSpan()) == QUICTransportParameters())
        // An unknown one is skipped.
        #expect(try QUICTransportParameters((hex("7fff03010203") + parameters.encoded).span.bytes) == parameters)
        for (bytes, why) in [
            ("01024e2001024e20", "twice"), ("01034e20", "cut short"), ("0101", "no value"), ("01034e2000", "longer than its integer"),
            ("0302444b", "a datagram of 1099"), ("0a0115", "an exponent of 21"), ("0b04a0004000", "a delay of 2^14 ms"), ("0e0101", "one connection ID"),
            ("0c0100", "a flag with a value"), ("020102", "a short reset token"), ("0f15" + String(repeating: "00", count: 21), "a long ID"),
            ("0808d000000000000001", "too many streams"), ("0d03010203", "a short preferred address"),
        ] {
            #expect(throws: QUICTransportErrorCode.transportParameterError, "\(why)") { try QUICTransportParameters(hex(bytes).span.bytes) }
        }
    }
}
