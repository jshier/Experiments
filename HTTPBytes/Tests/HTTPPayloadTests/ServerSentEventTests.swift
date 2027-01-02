import Bytes
import BytesTestSupport
import HTTPPayload
import Testing

/// Server-sent events by WHATWG HTML §9.2.6, its examples among them. (The fuzz target `event-stream` compares the parser with one that reads the whole stream by the specification's letter.)
@Suite struct ServerSentEventTests {
    /// What a parser gives for a stream, and what it knows at the end.
    struct Found: Equatable {
        var events: [ServerSentEvent] = [], lastEventID = "", retry: Duration?, error: HTTPPayloadError?
    }

    /// The stream in pieces that end at `ends` and at its end.
    static func read(_ stream: [UInt8], ends: some Sequence<Int> = [], lastEventID: String = "", maximum: Int = 1 << 20) -> Found {
        var parser = ServerSentEventParser(lastEventID: lastEventID, maximumEventByteCount: maximum), found = Found(), start = 0
        for end in Array(ends) + [stream.count] {
            // (Memory of its own: nothing may be read past a piece's end.)
            let piece = Array(stream[start..<end])
            var bytes = piece.span.bytes
            start = end
            do throws(HTTPPayloadError) {
                while let event = try parser.next(in: &bytes) { found.events.append(event) }
                let left = bytes.byteCount
                #expect(left == 0)
            } catch {
                found.error = error
                break
            }
        }
        (found.lastEventID, found.retry) = (parser.lastEventID, parser.retry)
        return found
    }

    /// The stream whole, in every two pieces, and a byte at a time, which has to give the same.
    static func read(_ text: String, lastEventID: String = "", maximum: Int = 1 << 20) -> Found {
        let stream = Array(text.utf8), whole = read(stream, lastEventID: lastEventID, maximum: maximum)
        for cut in 0...stream.count { #expect(read(stream, ends: [cut], lastEventID: lastEventID, maximum: maximum) == whole, "\(text.debugDescription) cut at \(cut)") }
        #expect(read(stream, ends: 0..<stream.count, lastEventID: lastEventID, maximum: maximum) == whole, "\(text.debugDescription) a byte at a time")
        return whole
    }

    static func events(_ text: String) -> [ServerSentEvent] { read(text).events }

    @Test func examplesOfTheSpecification() {
        #expect(Self.events("data: This is the first message.\n\ndata: This is the second message, it\ndata: has two lines.\n\ndata: This is the third message.\n\n")
            == [ServerSentEvent(data: "This is the first message."), ServerSentEvent(data: "This is the second message, it\nhas two lines."), ServerSentEvent(data: "This is the third message.")])
        #expect(Self.events("event: add\ndata: 73857293\n\nevent: remove\ndata: 2153\n\nevent: add\ndata: 113411\n\n")
            == [ServerSentEvent(name: "add", data: "73857293"), ServerSentEvent(name: "remove", data: "2153"), ServerSentEvent(name: "add", data: "113411")])
        #expect(Self.events("data: YHOO\ndata: +2\ndata: 10\n\n") == [ServerSentEvent(data: "YHOO\n+2\n10")])
        // Four blocks: a comment; an event with an ID; one that takes the ID away; and one without its empty line.
        let four = Self.read(": test stream\n\ndata: first event\nid: 1\n\ndata:second event\nid\n\ndata:  third event\n\n")
        #expect(four == Found(events: [ServerSentEvent(data: "first event", id: "1"), ServerSentEvent(data: "second event"), ServerSentEvent(data: " third event")]))
        #expect(Self.events("data\n\ndata\ndata\n\ndata:") == [ServerSentEvent(data: ""), ServerSentEvent(data: "\n")])
        #expect(Self.events("data:test\n\ndata: test\n\n") == [ServerSentEvent(data: "test"), ServerSentEvent(data: "test")])
    }

    @Test func lineEnds() throws {
        for end in ["\n", "\r", "\r\n"] {
            #expect(Self.events("data: a\(end)data: b\(end)\(end)data: c\(end)\(end)") == [ServerSentEvent(data: "a\nb"), ServerSentEvent(data: "c")], "\(end.debugDescription)")
        }
        // All three: LF CR is two line ends, CR LF one.
        #expect(Self.events("data: a\r\ndata: b\n\rdata: c\r\r\ndata: d\n\n") == [ServerSentEvent(data: "a\nb"), ServerSentEvent(data: "c"), ServerSentEvent(data: "d")])
        // With a CR the event is there, whatever comes next.
        var parser = ServerSentEventParser()
        for (text, event) in [("data: a\r\r", "a"), ("\ndata: b\r\n\r", "b"), ("\ndata: c\n\n", "c")] {
            let piece = Array(text.utf8)
            var bytes = piece.span.bytes
            let found = try parser.next(in: &bytes), left = bytes.byteCount
            #expect(found == ServerSentEvent(data: event) && left == 0)
        }
        // Other line ends of Unicode's aren't any.
        #expect(Self.events("data: a\u{2028}b\u{85}c\u{B}d\n\n") == [ServerSentEvent(data: "a\u{2028}b\u{85}c\u{B}d")])
    }

    @Test func byteOrderMarks() {
        #expect(Self.events("\u{FEFF}data: a\n\n") == [ServerSentEvent(data: "a")])
        // One at the very start: not two, and not later.
        #expect(Self.events("\u{FEFF}\u{FEFF}data: a\ndata: b\n\n\u{FEFF}data: c\n\n") == [ServerSentEvent(data: "b")])
        #expect(Self.events("data: \u{FEFF}a\n\n") == [ServerSentEvent(data: "\u{FEFF}a")])
        // Part of one is the start of a name that nobody knows.
        for part in [[0xEF], [0xEF, 0xBB]] as [[UInt8]] {
            let stream = part + Array("data: a\ndata: b\n\n".utf8), expected = Found(events: [ServerSentEvent(data: "b")])
            #expect(Self.read(stream) == expected && Self.read(stream, ends: 0..<stream.count) == expected)
            #expect(Self.read(part + [0x0A, 0x0A]) == Found())
        }
    }

    @Test func fields() {
        // Names are compared as they are, and the rest has no meaning.
        #expect(Self.events("Data: a\n data: b\ndata : c\ndat: d\ndatas: e\n:data: f\ndata:: g\nfoo\nfoo: bar\n\n") == [ServerSentEvent(data: ": g")])
        #expect(Self.events("data:\t\ta \ndata:\n\n") == [ServerSentEvent(data: "\t\ta \n")])
        // The last name counts, an empty one is none, and it's for one event.
        #expect(Self.events("event: a\nevent: b\ndata: 1\n\ndata: 2\n\nevent: c\nevent\ndata: 3\n\n") == [ServerSentEvent(name: "b", data: "1"), ServerSentEvent(data: "2"), ServerSentEvent(data: "3")])
        // Without data it isn't an event, and its name goes with it.
        #expect(Self.events("event: a\n\ndata: 1\n\n") == [ServerSentEvent(data: "1")])
        // What isn't UTF-8 is repaired, in each line for itself.
        #expect(Self.read(Array("data: a".utf8) + [0xFF, 0xE2, 0x82, 0x0A] + Array("data: \u{20AC}\n\n".utf8)).events == [ServerSentEvent(data: "a\u{FFFD}\u{FFFD}\n\u{20AC}")])
    }

    @Test func identifiers() {
        // An ID stays until there's another, and counts without data too, but not before its empty line.
        #expect(Self.read("id: 1\ndata: a\n\ndata: b\n\nid: 2\n\ndata: c\n\nid: 3\ndata: d\n") == Found(events: [ServerSentEvent(data: "a", id: "1"), ServerSentEvent(data: "b", id: "1"), ServerSentEvent(data: "c", id: "2")], lastEventID: "2"))
        // One with a NUL is none; an empty one takes the ID away.
        #expect(Self.read("id: 1\ndata: a\n\nid: 2\u{0}3\ndata: b\n\nid:\ndata: c\n\n").events.map(\.id) == ["1", "1", ""])
        #expect(Self.read("data: a\n\nid: 9\n\n", lastEventID: "7") == Found(events: [ServerSentEvent(data: "a", id: "7")], lastEventID: "9"))
    }

    @Test func retryTimes() {
        #expect(Self.read("retry: 1500\n").retry == .milliseconds(1500))
        #expect(Self.read("retry: 1\nretry: 2s\nretry: -3\nretry:\nretry: 4 \nretry: 99999999999999999999\nretry:  5\n").retry == .milliseconds(1))
        #expect(Self.read("retry: 007\n\n") == Found(retry: .milliseconds(7)))
        // (Not without its line's end.)
        #expect(Self.read("retry: 15").retry == nil)
    }

    /// Too large an event is an error at the same place however the stream is cut, and what nobody keeps isn't counted.
    @Test func limits() {
        let first = "data: 12345\n\n", one = ServerSentEvent(data: "12345")
        #expect(Self.read(first, maximum: 5) == Found(events: [one]))
        #expect(Self.read(first, maximum: 4) == Found(error: .tooLarge))
        // The line that's begun counts, and the LF between two.
        #expect(Self.read(first + "data: 123456", maximum: 5) == Found(events: [one], error: .tooLarge))
        #expect(Self.read("data: 12\ndata: 34\n\n", maximum: 5).events.count == 1)
        #expect(Self.read("data: 12\ndata: 345\n\n", maximum: 5) == Found(error: .tooLarge))
        // All that an event has is counted together, and each event for itself.
        #expect(Self.read("event: ab\nid: 1\ndata: 12\n\nevent: ab\nid: 1\ndata: 12\n\n", maximum: 5).events.count == 2)
        #expect(Self.read("event: ab\nid: 1\ndata: 123\n\n", maximum: 5) == Found(error: .tooLarge))
        #expect(Self.read("retry: 000001\n", maximum: 5) == Found(error: .tooLarge))
        // Comments and fields that mean nothing may be as long as they like.
        #expect(Self.read(": a long comment\nnonsense: that's longer\ndatabase\ndata: 1\n\n: the end of the stream", maximum: 5) == Found(events: [ServerSentEvent(data: "1")]))
        // Once too large, always.
        var parser = ServerSentEventParser(maximumEventByteCount: 4)
        for text in [first, "data: a\n\n"] {
            let stream = Array(text.utf8)
            #expect(throws: HTTPPayloadError.tooLarge) {
                var bytes = stream.span.bytes
                _ = try parser.next(in: &bytes)
            }
        }
    }

    /// Megabytes a byte at a time: each is looked at once. (Were a line searched again for each byte of it, this would take minutes.)
    @Test(.timeLimit(.minutes(1))) func longLines() {
        let text = [UInt8](repeating: 0x61, count: 300_000), stream = Array(": ".utf8) + text + Array("\ndata: ".utf8) + text + Array("\r\ndata: b\r\n\r\n".utf8)
        #expect(Self.read(stream, ends: 0..<stream.count).events == [ServerSentEvent(data: String(decoding: text, as: UTF8.self) + "\nb")])
    }
}
