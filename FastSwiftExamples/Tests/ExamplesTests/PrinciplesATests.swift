import Examples
import Testing

@Suite struct PrinciplesATests {
    @Test func contentLengthAgrees() {
        let heads = [
            sampleRequestHead,
            "GET / HTTP/1.1\r\ncontent-length: 7\r\n\r\n",
            "GET / HTTP/1.1\r\nCONTENT-LENGTH:12\r\n\r\n",
            "GET / HTTP/1.1\r\nContent-length:   0\r\nHost: a\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\r\nX-Content-Length: 9\r\n\r\n",
            "GET / HTTP/1.1\r\nContent\r\nLength: 9\r\n\r\n",
            "GET / HTTP/1.1\r\nContent-Length\r\n\r\n",
            "GET / HTTP/1.1\r\nContent-Length: 12\r\n",
            "",
        ]
        for head in heads {
            let bytes = Array(head.utf8)
            let fast = contentLengthBytes(bytes.span)
            #expect(fast == contentLengthString(bytes), "\(head.debugDescription)")
        }
        let sample = Array(sampleRequestHead.utf8)
        let sampleLength = contentLengthBytes(sample.span)
        #expect(sampleLength == 348)
    }

    @Test func zipEntriesAgree() {
        for count in [0, 1, 2, 37, 1000] {
            let directory = makeCentralDirectory(count: count)
            let copied = entriesCopied(directory, count: count)
            let ranges = entriesRanges(directory.span, count: count)
            #expect(copied.count == count && ranges.count == count)
            for (copy, range) in zip(copied, ranges) {
                #expect(copy.name == String(decoding: directory[range.name], as: UTF8.self))
                #expect(copy.extra == Array(directory[range.extra]))
                #expect(copy.comment == Array(directory[range.comment]))
                #expect(copy.size == range.size && copy.offset == range.offset)
            }
            let rangeTotal = swiftSizeRanges(ranges, in: directory.span)
            #expect(swiftSizeCopied(copied) == rangeTotal)
        }
        let ten = makeCentralDirectory(count: 10)
        let tenTotal = swiftSizeRanges(entriesRanges(ten.span, count: 10), in: ten.span)
        #expect(tenTotal > 0)
    }

    @Test func truncatedDirectoryStops() {
        let directory = makeCentralDirectory(count: 5)
        for cut in stride(from: 0, to: directory.count, by: 7) {
            let part = Array(directory[..<cut])
            let rangeCount = entriesRanges(part.span, count: 5).count
            #expect(entriesCopied(part, count: 5).count == rangeCount)
        }
    }

    @Test func tablesAgree() {
        let blocks = makeHuffmanBlocks(count: 50)
        let allocating = decodeBlocksAllocating(blocks)
        #expect(allocating == decodeBlocksReusing(blocks))
        #expect(allocating != 0)
        // Reuse must not leak one block's table into the next: each block alone gives the same total.
        var decoder = BlockDecoder()
        var alone = 0
        for block in blocks {
            var fresh = BlockDecoder()
            alone &+= fresh.decode(block)
        }
        var together = 0
        for block in blocks { together &+= decoder.decode(block) }
        #expect(alone == together && alone == allocating)
    }

    @Test func readersAgree() {
        for count in [0, 1, 2, 100] {
            let records = makeRecords(count: count)
            var plain = PlainReader(ArraySource(records))
            var inlinable = InlinableReader(ArraySource(records))
            var total = 0
            while let id = plain.readUInt32(), let field = plain.readField() {
                total &+= Int(id) &+ field.count
                #expect(inlinable.readUInt32() == id)
                #expect(inlinable.readField() == field)
            }
            #expect(total == recordsTotal(records))
            #expect(inlinable.readUInt32() == nil)
        }
        var cut = PlainReader(ArraySource([0, 0, 0, 9, 1, 2]))
        #expect(cut.readField() == nil)
        var cutAgain = InlinableReader(ArraySource([0, 0, 0, 9, 1, 2]))
        #expect(cutAgain.readField() == nil)
    }

    @Test func bitReadersAgree() {
        for size in [0, 1, 7, 8, 9, 63, 64, 1000] {
            let input = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
            let values = sumFieldsValues(input.span)
            #expect(sumFieldsBorrowing(input.span) == values)
        }
        // The fields are the 5-bit groups of the little-endian bit stream.
        let input: [UInt8] = [0b1110_0101, 0b0000_0011, 0xFF, 0x00, 0x7E]
        var expected = 0
        var bit = 0
        for _ in 0..<input.count * 8 / 5 {
            var field = 0
            for offset in 0..<5 {
                let at = bit + offset
                if at < input.count * 8 { field |= Int(input[at / 8] >> UInt8(at % 8) & 1) << offset }
            }
            expected += field
            bit += 5
        }
        let actual = sumFieldsValues(input.span)
        #expect(actual == expected)
    }
}
