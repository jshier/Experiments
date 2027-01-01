import Bytes
import BytesTesting
import Foundation
import HTTPBytes
import SwurlCore
import Testing

/// Tasks on an ``AsyncClient``'s own thread (``AsyncClient/executor``). Servers wait for each other by gates, never for time.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct ClientThreadTests {
    private static func url(_ port: UInt16) throws -> HTTPURL { try HTTPURL(parsing: Array("http://127.0.0.1:\(port)/".utf8).span.bytes) }
    private static func answer(_ body: [UInt8]) -> [UInt8] { Array("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body }
    private static var thread: UInt { UInt(bitPattern: pthread_self()) }
    private static func wait(for gate: Int, _ gates: ScriptedServer.Gates) async { gates.wait(gate) }

    /// Many tasks, each with one request after the other, all on one thread, over HTTP/1.1 and HTTP/2.
    @Test(arguments: [false, true]) func requests(isHTTP2: Bool) async throws {
        let server = try ScriptedServer(), connections = isHTTP2 ? 1 : 4, tasks = 10, each = 8
        var options = TransferOptions(), limits = AsyncClientLimits()
        limits.maximumConnectionsPerHost = connections
        if isHTTP2 {
            options.assumesHTTP2 = true
            let streams = (0..<tasks * each).map { UInt32(2 * $0 + 1) }
            server.start([[.readHead, .send(HTTP2Script.settings)] + streams.flatMap { [.readStream($0), .send(HTTP2Script.head($0) + HTTP2Script.data($0, "abc"))] }])
        } else {
            server.start((0..<connections).map { _ in (0..<tasks * each).flatMap { _ in [.readRequest, .send(Self.answer(Array("abc".utf8)))] } })
        }
        let client = AsyncClient(limits: limits), url = try Self.url(server.port), here = Self.thread
        let threads = try await withTaskExecutorPreference(client.executor) {
            try await withThrowingTaskGroup(of: Set<UInt>.self) { group in
                for _ in 0..<tasks {
                    group.addTask { [options] in
                        var threads: Set<UInt> = []
                        for _ in 0..<each {
                            let body = try await client.response(to: url, options).body
                            #expect(body == Array("abc".utf8))
                            threads.insert(Self.thread)
                        }
                        return threads
                    }
                }
                return try await group.reduce(into: Set<UInt>()) { $0.formUnion($1) }
            }
        }
        #expect(threads.count == 1 && !threads.contains(here))
    }

    /// A body larger than what's kept of it, read by a task on the thread that receives it: each has its turn. Another that never has enough keeps neither from it.
    @Test func largeBody() async throws {
        let whole = [UInt8]((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }), server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer(whole))]])
        var limits = AsyncClientLimits()
        limits.bodyBufferSize = 64 << 10
        let client = AsyncClient(limits: limits), url = try Self.url(server.port)
        let received = try await withTaskExecutorPreference(client.executor) {
            try await withThrowingTaskGroup(of: [UInt8]?.self) { group in
                group.addTask {
                    var received: [UInt8] = []
                    for try await piece in try await client.open(url).body { received += piece }
                    return received
                }
                group.addTask {
                    while !Task.isCancelled { await Task.yield() }
                    return nil
                }
                let received = try await group.next()!
                group.cancelAll()
                return received
            }
        }
        #expect(received == whole)
    }

    /// A task that's cancelled by another on the same thread, while its server says nothing.
    @Test func cancelled() async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .waitForClose]])
        let client = AsyncClient(), url = try Self.url(server.port)
        let code = await withTaskExecutorPreference(client.executor) {
            await withTaskGroup(of: TransferErrorCode?.self) { group in
                group.addTask { do throws(TransferError) { _ = try await client.response(to: url) } catch { return error.code }; return nil }
                group.addTask { nil }
                _ = await group.next()
                group.cancelAll()
                return await group.next()!
            }
        }
        #expect(code == .cancelled)
    }

    private final class Kept: @unchecked Sendable {
        // (`@unchecked`: one task has it at a time.)
        var value: AsyncClient?
        init(_ value: AsyncClient) { self.value = value }
    }

    /// Its tasks let go of the client and go on, when its thread is gone.
    @Test func afterTheClient() async throws {
        let server = try ScriptedServer(), gates = ScriptedServer.Gates()
        server.start([[.readRequest, .send(Self.answer([1]))]])
        let url = try Self.url(server.port)
        let client = Kept(AsyncClient(context: ConnectionContext(), limits: AsyncClientLimits()) { gates.open(0) })
        let (count, isSame) = try await Task(executorPreference: client.value!.executor) {
            let thread = Self.thread, count = try await client.value!.response(to: url).body.count, isSame = thread == Self.thread
            client.value = nil
            // (What waits here isn't the client's thread, which has to end.)
            await Task { gates.wait(0) }.value
            await Task.yield()
            return (count, isSame)
        }.value
        #expect(count == 1 && isSame)
    }
}
