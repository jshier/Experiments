import Bytes
import Testing

/// A range's window on an entry's decoded chunks: every range of a small entry, against every chunk size.
@Suite struct ContentWindowTests {
    /// What a window gave for `range` when an entry of `count` bytes (its size known or not) arrives in chunks of
    /// `chunk` bytes: the bytes given, the outcome that ended decoding, and how many bytes were decoded by then.
    static func run(count: Int, chunk: Int, range: Range<Int>?, sizeKnown: Bool) -> (given: [UInt8], outcome: ContentWindow.Outcome, decoded: Int) {
        let entry = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) }
        var window = ContentWindow(range: range, size: sizeKnown ? count : nil)
        var given: [UInt8] = []
        var outcome = ContentWindow.Outcome.continue
        var offset = 0
        while offset < count, outcome == .continue {
            let end = Swift.min(offset + chunk, count)
            outcome = window.give(entry.span.bytes.extracting(offset..<end)) { piece in
                // Unsafe: the piece's bytes, copied for the call.
                piece.withUnsafeBytes { unsafe given.append(contentsOf: $0) }
                return .continue
            }
            offset = end
        }
        #expect(window.given == given.count)
        return (given, outcome, window.decoded)
    }

    @Test func everyRangeAgainstEveryChunkSize() {
        let count = 13
        let entry = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) }
        for chunk in 1...count + 1 {
            for lower in 0...count + 2 {
                for upper in lower...count + 3 {
                    for sizeKnown in [true, false] {
                        let result = Self.run(count: count, chunk: chunk, range: lower..<upper, sizeKnown: sizeKnown)
                        let expected = Array(entry[Swift.min(lower, count)..<Swift.min(upper, count)])
                        #expect(result.given == expected, "chunk \(chunk) range \(lower)..<\(upper) size known \(sizeKnown)")
                        // Decoding stops after the first chunk reaching the range's end, unless that chunk ends the entry
                        // (decoded whole, its check runs); an unknown size can't tell, so it stops.
                        let decodedAtRangeEnd = Swift.min(count, (Swift.max(upper, 1) + chunk - 1) / chunk * chunk)
                        let stopsEarly = sizeKnown ? decodedAtRangeEnd < count : upper <= count
                        if stopsEarly {
                            #expect(result.outcome == .rangeEnd, "chunk \(chunk) range \(lower)..<\(upper) size known \(sizeKnown)")
                            #expect(result.decoded == decodedAtRangeEnd)
                        } else {
                            #expect(result.outcome == .continue, "chunk \(chunk) range \(lower)..<\(upper) size known \(sizeKnown)")
                            #expect(result.decoded == count)
                        }
                    }
                }
            }
        }
    }

    @Test func noRangeGivesEverythingAndChecks() {
        for sizeKnown in [true, false] {
            let result = Self.run(count: 100, chunk: 7, range: nil, sizeKnown: sizeKnown)
            #expect(result.given.count == 100)
            #expect(result.outcome == .continue)
        }
    }

    @Test func consumersAnswersEndDecoding() {
        let bytes = [UInt8](repeating: 1, count: 10)
        var skip = ContentWindow(range: nil, size: 20)
        #expect(skip.give(bytes.span.bytes) { _ in .skipEntry } == .skipEntry)
        var stop = ContentWindow(range: nil, size: 20)
        #expect(stop.give(bytes.span.bytes) { _ in .stop } == .stop)
        // Bytes outside the range never reach the consumer, so it can't answer for them.
        var outside = ContentWindow(range: 15..<18, size: 20)
        #expect(outside.give(bytes.span.bytes) { _ in .stop } == .continue)
    }

    @Test func seekingStartsAtTheRange() {
        let entry = (0..<50).map { UInt8($0) }
        var window = ContentWindow(range: 30..<40, size: 50)
        #expect(window.wantsBytes)
        window.skip(to: window.firstWantedOffset)
        var given: [UInt8] = []
        let outcome = window.give(entry.span.bytes.extracting(30..<50)) { piece in
            // Unsafe: the piece's bytes, copied for the call.
            piece.withUnsafeBytes { unsafe given.append(contentsOf: $0) }
            return .continue
        }
        #expect(given == Array(30..<40))
        // The chunk ran to the entry's end: decoded whole, so its check can run.
        #expect(outcome == .continue)
        #expect(!ContentWindow(range: 60..<70, size: 50).wantsBytes)
    }
}

/// The helpers every format's read shares for checks and entries without bytes.
@Suite struct ContentCheckTests {
    enum Failure: Error, Sendable { case mismatch }

    static func name(_ check: ContentCheck<Failure>?) -> String {
        switch check {
        case .checked: "checked"
        case .noChecksum: "noChecksum"
        case .partialRange: "partialRange"
        case .skipped: "skipped"
        case .disabled: "disabled"
        case .noContents: "noContents"
        case .failed: "failed"
        case nil: "nil"
        }
    }

    @Test func wholeEntryChecks() {
        #expect(Self.name(.wholeEntry(verifies: false, matched: false) { .mismatch }) == "disabled")
        #expect(Self.name(.wholeEntry(verifies: true, matched: nil) { .mismatch }) == "noChecksum")
        #expect(Self.name(.wholeEntry(verifies: true, matched: true) { .mismatch }) == "checked")
        #expect(Self.name(.wholeEntry(verifies: true, matched: false) { .mismatch }) == "failed")
    }

    @Test func endings() {
        #expect(Self.name(.ending(.continue) { .checked }) == "checked")
        #expect(Self.name(.ending(.rangeEnd) { .checked }) == "partialRange")
        #expect(Self.name(.ending(.skipEntry) { .checked }) == "skipped")
        #expect(Self.name(.ending(.stop) { .checked }) == "nil")
    }

    @Test func entriesWithoutBytes() {
        for (answer, expected, stops) in [(ContentFlow.continue, "noContents", false), (.skipEntry, "skipped", false), (.stop, "none", true)] {
            var ended = "none"
            let stopped = ContentFlow.giveEntryWithoutBytes(begin: { answer }, check: { ContentCheck<Failure>.noContents }) { check in
                ended = Self.name(check)
                return .continue
            }
            #expect(ended == expected)
            #expect(stopped == stops)
        }
        #expect(ContentFlow.giveEntryWithoutBytes(begin: { .continue }, check: { ContentCheck<Failure>.checked }) { _ in .stop })
    }
}
