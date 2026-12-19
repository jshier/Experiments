import Examples
import Foundation
import Testing

private func csv(lines: Int, seed: UInt64) -> String {
    var state = seed
    func next() -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int(state >> 33)
    }
    var text = ""
    for _ in 0..<lines {
        let fields = 1 + next() % 12
        text += (0..<fields).map { _ in String(repeating: "x", count: next() % 9) + String(next() % 1000) }.joined(separator: ",")
        text += "\n"
    }
    return text
}

@Suite struct ExamplesTests {
    private func counts(_ text: String, step0: Bool = true, sourceLocation: SourceLocation = #_sourceLocation) {
        let bytes = Array(text.utf8)
        let expected = countStep2(bytes.span)
        if step0 { #expect(countStep0(text) == expected, sourceLocation: sourceLocation) }
        #expect(countStep1(text) == expected, sourceLocation: sourceLocation)
        #expect(countStep2Wrapping(bytes.span) == expected, sourceLocation: sourceLocation)
        #expect(countStep3(bytes.span) == expected, sourceLocation: sourceLocation)
        #expect(countStep4(bytes.span) == expected, sourceLocation: sourceLocation)
    }

    @Test func delimiterCounts() {
        for lines in [0, 1, 2, 3, 7, 50, 1000] {
            let text = csv(lines: lines, seed: UInt64(lines) &+ 1)
            counts(text)
            #expect(countStep2(Array(text.utf8).span).newlines == lines)
        }
        counts("") // nothing
        counts("a,b\n\n\nc,,\n") // blank lines and empty fields
        counts("a,b\nc,d") // no trailing newline
        counts("a,\"b,c\"\nd,e\n") // a quoted comma: counted like any other
        counts("a,b\n,\n\n,,,\n,") // delimiters at the start and end
    }

    @Test func crlfIsOneCharacter() {
        // Every byte-based version counts the "\n" bytes; the Character-based step 0 sees "\r\n" as one Character that
        // is not "\n", so it finds no newlines (and its commas are still found).
        let text = "a,b\r\nc,d\r\ne,f\r\n"
        counts(text, step0: false)
        #expect(countStep2(Array(text.utf8).span).newlines == 3)
        #expect(countStep0(text).newlines == 0)
    }

    @Test func csvCountsOfEveryShortLength() {
        // Lengths around the 16-byte blocks and the 255-block accumulator flush.
        let text = String(repeating: "a,b\n", count: 2000)
        for length in Array(0...70) + [4079, 4080, 4081, 4096] {
            counts(String(text.prefix(length)))
        }
    }

    @Test func headers() {
        let head = Array(sampleRequestHead.utf8)
        let expected = "api.example.com".utf8.count + "application/json; charset=utf-8".utf8.count
            + "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.2 Safari/605.1.15".utf8.count
        #expect(headersStep0(head) == expected)
        #expect(headersStep1(head) == expected)
        #expect(headersStep2(head.span) == expected)
        #expect(headersStep3(head.span) == expected)
    }

    @Test func headerDetails() {
        // Steps 0 to 2 keep the LAST of a repeated header, and match names ignoring ASCII case only.
        func text(_ lines: String...) -> [UInt8] { Array((["GET / HTTP/1.1"] + lines + ["", ""]).joined(separator: "\r\n").utf8) }
        let duplicate = text("Host: first.example", "host: second", "Content-Type: x", "User-Agent: y")
        let expected = "second".utf8.count + 1 + 1
        #expect(headersStep0(duplicate) == expected)
        #expect(headersStep1(duplicate) == expected)
        #expect(headersStep2(duplicate.span) == expected)
        // A control byte is not a hyphen: "Content\rtype" is not "content-type" (0x0D | 0x20 is 0x2D).
        let control = text("Host: h", "Content\rtype: nope", "User-Agent: y")
        #expect(headersStep0(control) == 2)
        #expect(headersStep1(control) == 2)
        #expect(headersStep2(control.span) == 2)
        let upper = text("HOST: abc", "CONTENT-TYPE: de", "USER-AGENT: f")
        #expect(headersStep0(upper) == 6)
        #expect(headersStep1(upper) == 6)
        #expect(headersStep2(upper.span) == 6)
    }

    @Test func advice() {
        let array = Array(0..<100)
        let keys = (0..<1000).map { ($0 &* 7919) % 200 }
        #expect(hitsInArray(array, keys) == hitsInSet(Set(array), keys))
        #expect(appendCounting(1000) == appendReserved(1000))
        #expect(totalWeight(makeValues(100)) == totalWeight(makeObjects(100)))
        #expect(totalWeight(makeFrozenObjects(100)) == totalWeight(makeObjects(100)))
        #expect(totalWeight(shuffled(makeObjects(100))) == totalWeight(makeObjects(100)))
        #expect(runDynamic(Stepper(), 100) == runFinal(FinalStepper(), 100))
        #expect(runDynamic(DoubleStepper(), 100) != runDynamic(Stepper(), 100))
        let strings = ["2024-01-15T10:30:45Z", "2020-02-29T23:59:59Z", "1999-12-31T00:00:00Z"]
        let formatter = ISO8601DateFormatter()
        #expect(parseWithFormatter(formatter, strings) == parseWithBytes(strings))
        #expect(parseWithFormatStyle(strings) == parseWithBytes(strings))
    }
}
