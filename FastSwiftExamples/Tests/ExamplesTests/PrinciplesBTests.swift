import Examples
import Testing

// Results are bound to locals first: `#expect` can't take a call with a `Span` argument.
@Suite struct PrinciplesBTests {
    @Test func headersAgree() {
        let directory = makeHeaderDirectory(count: 100)
        let byField = sumHeadersFieldByField(directory.span)
        let asRecord = sumHeadersAsRecord(directory.span)
        #expect(byField == asRecord)
        #expect(asRecord > 0)
        let first = directory.span.extracting(0..<46)
        let headerByField = parseHeaderFieldByField(first)
        let headerAsRecord = parseHeaderAsRecord(first)
        #expect(headerByField == headerAsRecord)
        #expect(headerByField?.signature == 0x0201_4B50)
    }

    @Test func headersRejectShortAndWrongInput() {
        let directory = makeHeaderDirectory(count: 1)
        for cut in 0..<46 {
            let short = directory.span.extracting(0..<cut)
            let byField = parseHeaderFieldByField(short)
            let asRecord = parseHeaderAsRecord(short)
            #expect(byField == nil)
            #expect(asRecord == nil)
        }
        var wrong = directory
        wrong[0] = 0
        let byField = parseHeaderFieldByField(wrong.span)
        let asRecord = parseHeaderAsRecord(wrong.span)
        #expect(byField == nil)
        #expect(asRecord == nil)
    }

    @Test(arguments: [0, 1, 2, 3, 100, 10_001])
    func transcodersAgree(count: Int) {
        for text in [makeLatin1Text(count: count), makeASCIIText(count: count), [UInt8](repeating: 0xFF, count: count)] {
            let branches = latin1ToUTF8Branches(text.span)
            let arithmetic = latin1ToUTF8Arithmetic(text.span)
            #expect(branches == arithmetic)
            // Latin-1 byte N is code point N: decoding the UTF-8 gives the bytes back.
            #expect(String(decoding: branches, as: UTF8.self).unicodeScalars.map { UInt8($0.value) } == text)
        }
    }

    @Test(arguments: [0, 1, 15, 16, 17, 63, 64, 65, 1000])
    func asciiValidationAgrees(count: Int) {
        let ascii = [UInt8](repeating: 0x41, count: count)
        let expectedBits: UInt8 = count == 0 ? 0 : 0x41
        let earlyExit = isASCIIEarlyExit(ascii.span)
        let accumulating = isASCIIAccumulating(ascii.span)
        #expect(earlyExit && accumulating)
        let one = orOneAccumulator(ascii.span)
        let blocks = orFourBlocksOneAccumulator(ascii.span)
        let four = orFourAccumulators(ascii.span)
        #expect(one == expectedBits && blocks == expectedBits && four == expectedBits)
        for position in Set([0, count / 2, count - 1]) where count > 0 {
            var bad = ascii
            bad[position] = 0x80
            let badEarlyExit = isASCIIEarlyExit(bad.span)
            let badAccumulating = isASCIIAccumulating(bad.span)
            #expect(!badEarlyExit && !badAccumulating)
            let badOne = orOneAccumulator(bad.span)
            let badBlocks = orFourBlocksOneAccumulator(bad.span)
            let badFour = orFourAccumulators(bad.span)
            let expected = bad.reduce(0, |)
            #expect(badOne == expected && badBlocks == expected && badFour == expected)
        }
    }

    @Test(arguments: [0, 1, 7, 8, 9, 63, 64, 1000])
    func crcAgrees(count: Int) {
        let bytes = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
        let byTable = crc32ByTable(bytes.span)
        let byInstruction = crc32ByInstruction(bytes.span)
        #expect(byTable == byInstruction)
    }

    @Test func crcMatchesTheCheckValue() {
        let check = Array("123456789".utf8)
        let byTable = crc32ByTable(check.span)
        let byInstruction = crc32ByInstruction(check.span)
        #expect(byTable == 0xCBF4_3926)
        #expect(byInstruction == 0xCBF4_3926)
    }
}
