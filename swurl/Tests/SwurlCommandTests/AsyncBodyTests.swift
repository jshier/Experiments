import Bytes
import BytesTesting
import Foundation
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// Bodies that tasks write (``AsyncBody``), while a client on a thread of its own sends them.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct AsyncBodyTests {
    private struct Result: Sendable {
        var failure: TransferError?
        var status = 0
    }

    private final class Answer: ParallelHandler {
        var result = Result()
        func receiveHead(_ head: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition {
            result.status = Int(head.status.code)
            return .deliver
        }

        func receiveBody(_: RawSpan) throws(TransferError) {}
    }

    private struct Relay: ~Copyable, ResponseHandler, TransferObserver {
        let answer: Answer
        mutating func receiveHead(_ head: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition { try answer.receiveHead(head, bytes: bytes) }
        mutating func receiveBody(_: RawSpan) throws(TransferError) {}
    }

    private final class One: ParallelSupply {
        var transfer: ParallelTransfer?, failure: TransferError?
        func nextTransfer() -> ParallelNext {
            defer { transfer = nil }
            return transfer.map { .transfer($0) } ?? .none
        }

        func didEnd(_: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
            self.failure = failure
            return .done
        }
    }

    /// Sends it on a thread of its own.
    private static func send(_ body: AsyncBody, byteCount: Int?, to port: UInt16, inParallel: Bool, overHTTP2: Bool = false) async -> Result {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                var options = TransferOptions()
                (options.request.kind, options.request.body, options.assumesHTTP2) = (.post, .source(body, byteCount: byteCount), overHTTP2)
                options.request.expectTimeout = .zero
                let url = try! HTTPURL(parsing: Array("http://127.0.0.1:\(port)/".utf8).span.bytes), answer = Answer()
                if inParallel {
                    let supply = One()
                    supply.transfer = ParallelTransfer(url, options, handler: answer)
                    ParallelClient(Client(), ParallelLimits())!.run(supply)
                    answer.result.failure = supply.failure
                } else {
                    var relay = Relay(answer: answer), info = TransferInfo()
                    do throws(TransferError) { try Client().perform(url, options, handler: &relay, info: &info) } catch { answer.result.failure = error }
                }
                continuation.resume(returning: answer.result)
            }
        }
    }

    private static func head(_ status: String, _ byteCount: Int) -> [UInt8] { Array("HTTP/1.1 \(status)\r\nContent-Length: \(byteCount)\r\n\r\n".utf8) }

    /// More than the buffer holds, in pieces that are smaller and larger than it.
    @Test(arguments: [false, true], [nil, 101_110]) func written(inParallel: Bool, byteCount: Int?) async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.head("200 OK", 0))]])
        let body = AsyncBody(capacity: 1000), port = server.port
        async let result = Self.send(body, byteCount: byteCount, to: port, inParallel: inParallel)
        for count in [10, 100, 1000, 100_000] { try await body.write([UInt8](repeating: UInt8(ascii: "z"), count: count).span.bytes) }
        body.finish()
        let answer = await result
        #expect(answer.failure == nil && answer.status == 200)
        let bytes = try #require(server.stop().first)
        #expect(bytes.count { $0 == UInt8(ascii: "z") } == 101_110)
        await #expect(throws: AsyncBody.Failure.notWanted) { try await body.write([1].span.bytes) }
    }

    /// Whoever makes the body waits for the answer to what's out already.
    @Test(arguments: [false, true], [false, true]) func answeredOnTheWay(inParallel: Bool, overHTTP2: Bool) async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates), body = AsyncBody(), port = server.port
        server.start([overHTTP2 ? [.readHead, .send(HTTP2Script.settings), .readData(1), .open(1), .readStream(1), .send(HTTP2Script.head(1, ends: true))]
                : [.readHead, .read(8), .open(1), .send(Self.head("200 OK", 0))]])
        async let result = Self.send(body, byteCount: nil, to: port, inParallel: inParallel, overHTTP2: overHTTP2)
        try await body.write(Array("abc".utf8).span.bytes)
        await Self.wait(gates, 1)
        try await body.write(Array("def".utf8).span.bytes)
        body.finish()
        let answer = await result
        #expect(answer.failure == nil && answer.status == 200)
        _ = server.stop()
    }

    /// A refusal ends the writing, though its own body isn't there yet: so does what might have asked for the body again, if nobody follows it.
    @Test(arguments: [false, true], ["413 Too Large", "302 Elsewhere\r\nLocation: /there", "401 Who"]) func refused(inParallel: Bool, _ status: String) async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates), body = AsyncBody(capacity: 1000), port = server.port
        server.start([[.readHead, .send(Self.head(status, 2) + [1]), .wait(1), .send([2]), .waitForClose]])
        async let result = Self.send(body, byteCount: nil, to: port, inParallel: inParallel)
        let piece = [UInt8](repeating: 0, count: 5000)
        await #expect(throws: AsyncBody.Failure.notWanted) { while true { try await body.write(piece.span.bytes) } }
        gates.open(1)
        let answer = await result
        #expect(answer.failure == nil && status.hasPrefix("\(answer.status) "))
        _ = server.stop()
    }

    private struct OutOfPaper: Error {}

    @Test(arguments: [false, true]) func failed(inParallel: Bool) async throws {
        let server = try ScriptedServer(), body = AsyncBody(), port = server.port
        server.start([[.readRequest, .send(Self.head("200 OK", 0))]])
        async let result = Self.send(body, byteCount: 6, to: port, inParallel: inParallel)
        try await body.write(Array("abcdef".utf8).span.bytes)
        body.fail(OutOfPaper())
        // (The first to say how it ends is right.)
        body.finish()
        let answer = await result
        #expect(answer.failure?.code == .readError && answer.failure?.underlying is OutOfPaper)
        let bytes = server.stop().first ?? []
        #expect(bytes.last != UInt8(ascii: "f"))
    }

    /// Of what a cancelled task was writing some may be out: the request can't go on.
    @Test(arguments: [false, true]) func cancelled(inParallel: Bool) async throws {
        let server = try ScriptedServer(), body = AsyncBody(capacity: 10), port = server.port
        // (Nobody reads: everything on the way fills up.)
        server.start([[.wait(1)]])
        async let result = Self.send(body, byteCount: nil, to: port, inParallel: inParallel)
        let writing = Task(executorPreference: OwnThreads.executor) { () async -> AsyncBody.Failure? in
            let piece = [UInt8](repeating: 0, count: 100_000)
            do throws(AsyncBody.Failure) { while true { try await body.write(piece.span.bytes) } } catch { return error }
        }
        writing.cancel()
        #expect(await writing.value == .cancelled)
        let answer = await result
        #expect(answer.failure?.code == .readError && answer.failure?.underlying is CancellationError)
        _ = server.stop()
    }

    /// There's room for all of it: a task that was cancelled writes nothing more.
    @Test func cancelledWithRoom() async {
        let body = AsyncBody(capacity: 100)
        let writing = Task(executorPreference: OwnThreads.executor) { () async -> AsyncBody.Failure? in
            withUnsafeCurrentTask { $0!.cancel() }
            do throws(AsyncBody.Failure) { try await body.write([1].span.bytes) } catch { return error }
            return nil
        }
        #expect(await writing.value == .cancelled)
        // (And the request with it, as some of the bytes may be missing.)
        await #expect(throws: AsyncBody.Failure.finished) { try await body.write([1].span.bytes) }
    }

    /// Pieces of any size share the buffer, whether or not anybody reads.
    @Test func filled() async throws {
        let body = AsyncBody(capacity: 10000)
        #expect(body.attach(.unheard))
        for count in [100, 5000, 1, 4899] { try await body.write([UInt8](repeating: 0, count: count).span.bytes) }
        body.finish()
        var bytes: [UInt8] = []
        let state = try bytes.append(writingUpTo: 20000) { room throws(BodySourceFailure) in try body.read(into: &room) }
        #expect(bytes.count == 10000 && state == .end)
        body.didEnd()
    }

    /// Whoever waits for room hears of the end, and of the body's own.
    @Test func waitingAtTheEnd() async {
        for ends in 0..<3 {
            let body = AsyncBody(capacity: 1)
            #expect(body.attach(BodyWaker.unheard) && !body.attach(BodyWaker.unheard))
            let writers = (0..<3).map { _ in
                Task(executorPreference: OwnThreads.executor) { () async -> AsyncBody.Failure? in
                    do throws(AsyncBody.Failure) { try await body.write([1, 2, 3].span.bytes) } catch { return error }
                    return nil
                }
            }
            while body.waitingCount < writers.count { await Task.yield() }
            switch ends {
            case 0: body.didEnd()
            case 1: body.finish()
            default: body.fail(OutOfPaper())
            }
            for writer in writers { #expect(await writer.value == (ends == 0 ? .notWanted : .finished)) }
        }
    }

    /// Waits for a gate off the pool's threads.
    private static func wait(_ gates: ScriptedServer.Gates, _ gate: Int) async {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                gates.wait(gate)
                continuation.resume()
            }
        }
    }
}
