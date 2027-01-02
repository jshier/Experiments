import Bytes
import BytesTesting
import Foundation
import HTTPBytes
import HTTPPayload
import SwurlCore
import Testing

/// Server-sent events by ``AsyncClient/events(from:_:after:)``. (What's an event is HTTPBytes' to say, and tested there.)
@Suite(.ownThreads(timeLimit: .minutes(1))) struct ServerSentEventStreamTests {
    private static func url(_ port: UInt16) throws -> HTTPURL { try HTTPURL("http://127.0.0.1:\(port)/") }
    private static func chunk(_ text: String) -> [UInt8] { Array("\(String(text.utf8.count, radix: 16))\r\n\(text)\r\n".utf8) }
    private static let head = Array("HTTP/1.1 200 OK\r\nContent-Type: Text/Event-Stream; charset=utf-8\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
    private static func answer(_ status: String, _ type: String?, _ body: String = "") -> [UInt8] {
        Array("HTTP/1.1 \(status)\r\n\(type.map { "Content-Type: \($0)\r\n" } ?? "")Connection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
    }

    private static func failure<Value>(_ body: () async throws(TransferError) -> Value) async -> TransferError? {
        do throws(TransferError) { _ = try await body() } catch { return error }
        return nil
    }

    /// Events come as they're sent, whatever pieces they're in; what's known at the end is what the next request says.
    @Test func streamed() async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        server.start([
            [
                .readRequest, .send(Self.head + Self.chunk("retry: 1500\nid: 1\ndata: a\n\nda")), .wait(1), .send(Self.chunk("ta: b\r\ndata:c\r\n\r\n: still here\n\n")), .wait(2),
                .send(Self.chunk("id: 3\ndata: cut off\n") + Array("0\r\n\r\n".utf8)), .close,
            ],
            [.readRequest, .send(Self.answer("204 No Content", nil)), .close],
        ])
        let client = AsyncClient(), url = try Self.url(server.port), events = try await client.events(from: url)
        var iterator = events.makeAsyncIterator()
        #expect(try await iterator.next() == ServerSentEvent(data: "a", id: "1"))
        #expect(events.retry == .milliseconds(1500) && events.lastEventID == "1" && !events.isLast)
        gates.open(1)
        #expect(try await iterator.next() == ServerSentEvent(data: "b\nc", id: "1"))
        gates.open(2)
        // (Its event was cut off: its ID isn't one to go on from.)
        #expect(try await iterator.next() == nil && events.lastEventID == "1")
        let last = try await client.events(from: url, after: events.lastEventID)
        #expect(last.isLast && last.lastEventID == "1")
        for try await event in last { Issue.record("\(event)") }
        let requests = server.stop().map { String(decoding: $0, as: UTF8.self) }
        #expect(requests.count == 2 && requests.allSatisfy { $0.contains("Accept: text/event-stream\r\n") && $0.contains("Cache-Control: no-store\r\n") })
        #expect(requests.map { $0.contains("Last-Event-ID: 1\r\n") } == [false, true])
    }

    /// What isn't a stream of events is an error, not one without events.
    @Test func otherAnswers() async throws {
        let server = try ScriptedServer(), answers = [
            Self.answer("200 OK", "text/html", "<p>Who are you?"), Self.answer("200 OK", nil, "data: a\n\n"), Self.answer("302 There", "text/event-stream"), Self.answer("401 Who", "text/event-stream"),
        ]
        server.start(answers.map { [.readRequest, .send($0), .close] })
        let client = AsyncClient(), url = try Self.url(server.port)
        for index in answers.indices {
            let error = await Self.failure { () throws(TransferError) in try await client.events(from: url) }
            #expect(error?.code == (index == 3 ? .httpError : .weirdServerReply) && error?.status?.code == (index == 3 ? 401 : nil), "\(String(describing: error))")
        }
        // An ID that would be another header.
        #expect(await Self.failure { () throws(TransferError) in try await client.events(from: url, after: "1\r\nX: y") }?.code == .badArgument)
    }

    /// A stream that says nothing isn't a slow one: the client's own limits aren't for it. And one that never ends an event doesn't get memory without end.
    @Test func limits() async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        let megabyte = Self.chunk("data: " + String(repeating: "x", count: (1 << 20) + 1))
        server.start([[.readRequest, .send(Self.head), .wait(1), .send(Self.chunk("data: late\n\n")), .send(megabyte), .waitForClose]])
        var defaults = TransferOptions.api()
        // (Nothing would be quick enough, nor be over in time.)
        (defaults.pacing.minimumRate, defaults.pacing.slowSeconds, defaults.connection.transferTimeout) = (1 << 40, 1, .milliseconds(1))
        let client = AsyncClient(defaults), events = try await client.events(from: Self.url(server.port))
        var iterator = events.makeAsyncIterator()
        gates.open(1)
        #expect(try await iterator.next()?.data == "late")
        #expect(await Self.failure { () throws(TransferError) in try await iterator.next() }?.code == .fileSizeExceeded)
        #expect(await Self.failure { () throws(TransferError) in try await iterator.next() }?.code != nil)
    }

    /// An ID is sent as a field's value can be: blanks at its ends go, and one that can't be sent isn't.
    @Test(arguments: [(" 42 \t", "42"), ("a b", "a b"), ("\u{1}", nil)] as [(String, String?)]) func oddIDs(_ id: String, _ sent: String?) async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer("204 No", nil)), .close]])
        #expect(try await AsyncClient().events(from: Self.url(server.port), after: id).isLast)
        let fields = String(decoding: server.stop().first ?? [], as: UTF8.self).components(separatedBy: "\r\n").filter { $0.hasPrefix("Last-Event-ID") }
        #expect(fields == (sent.map { ["Last-Event-ID: \($0)"] } ?? []))
    }

    /// Who stops listening and goes on later, or reads the rest in another way, misses nothing.
    @Test func inTurns() async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer("200 OK", "text/event-stream", "data: a\n\nid: 7\ndata: b\n\ndata: c\n\nrest")), .close]])
        let body = try await AsyncClient().open(Self.url(server.port)).body
        for try await event in body.serverSentEvents {
            #expect(event.data == "a")
            break
        }
        for try await event in body.serverSentEvents {
            #expect(event == ServerSentEvent(data: "b", id: "7"))
            break
        }
        #expect(body.serverSentEvents.lastEventID == "7")
        #expect(try await body.collect() == Array("data: c\n\nrest".utf8))
    }

    /// Whoever asks in another way reads them the same.
    @Test func ofAnyBody() async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer("200 OK", "text/plain", "event: x\ndata: a\n\ndata\n\n")), .close]])
        var events: [ServerSentEvent] = []
        for try await event in try await AsyncClient().open(Self.url(server.port)).body.serverSentEvents { events.append(event) }
        #expect(events == [ServerSentEvent(name: "x", data: "a"), ServerSentEvent(data: "")])
    }
}
