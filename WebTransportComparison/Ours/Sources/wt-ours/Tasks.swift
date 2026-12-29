import Bytes
import BytesSockets
import Darwin
import SwurlCore
import Synchronization

/// Datagrams that came, and when the last did.
private final class Tally: Sendable {
    let got = Atomic(0), last = Atomic(time())
}

/// The scenarios with ``AsyncWebTransport``: a task for whatever goes on at once, as the Rust clients have.
struct Tasks {
    private static let name = "ours (async)"
    private static let payload = [UInt8](repeating: 0x61, count: 64 << 10)

    let url: String, resumes: Bool
    private let fullCount = Tally()

    private func connect(_ path: String) async throws -> AsyncWebTransport { try await AsyncWebTransport.connect(to: url + path, options(resumes: resumes), until: after(milliseconds: 10_000)) }

    private func setUp() async throws {
        if try await !connect("/echo").isResumed { fullCount.got.add(1, ordering: .relaxed) }
    }

    func run(_ scenario: Scenario, count: Int, size: Int, parallel: Int) async throws {
        switch scenario {
        case .echo:
            let session = try await connect("/echo"), stream = try await session.openStream()
            try await stream.write(("hello" as StaticString).bytes, isLast: true)
            try await session.sendDatagram(("datagram" as StaticString).bytes)
            let back = try await stream.readToEnd(), datagram = try await session.readDatagram { [UInt8](copying: $0) }
            print("\(Self.name)\techo\tstream \(back == Array("hello".utf8) ? "ok" : "WRONG")\tdatagram \(datagram == Array("datagram".utf8) ? "ok" : "WRONG")")
        case .setup, .setupResumed:
            for _ in 0..<min(max(count / 10, 1), 20) { try await setUp() }
            let measure = Measure(), trips = try await trips(count) { _ in try await setUp() }
            measure.end(Self.name, scenario.rawValue, count, trips: trips)
            tell(fullHandshakes: fullCount.got.load(ordering: .relaxed))
        case .datagramTrip:
            let session = try await connect("/echo")
            // Sent again when the trip hasn't ended after 100 ms.
            let current = Atomic(0), lost = Atomic(0)
            func payload(_ index: Int) -> [UInt8] {
                var payload = [UInt8](repeating: 0x61, count: size)
                payload.replaceSubrange(..<8, with: bytes(index))
                return payload
            }
            func trip(_ index: Int) async throws {
                current.store(index, ordering: .relaxed)
                try await session.sendDatagram(payload(index).span.bytes)
                while try await session.readDatagram({ $0.unsafeLoadUnaligned(as: UInt64.self).bigEndian }) != UInt64(index) {}
            }
            let watch = Task {
                var last = -1
                while true {
                    try await Task.sleep(for: .milliseconds(100))
                    let index = current.load(ordering: .relaxed)
                    if index == last {
                        lost.add(1, ordering: .relaxed)
                        try await session.sendDatagram(payload(index).span.bytes)
                    }
                    last = index
                }
            }
            defer { watch.cancel() }
            _ = try await trips(count / 10) { try await trip(-1 - $0 + count * 2) }
            let measure = Measure(), all = try await trips(count, trip)
            measure.end(Self.name, scenario.rawValue, count, trips: all, lost: lost.load(ordering: .relaxed))
        case .streamTrip:
            let session = try await connect("/echo")
            _ = try await trips(count / 10) { _ in try await exchange(session, size) }
            let measure = Measure(), all = try await trips(count) { _ in try await exchange(session, size) }
            measure.end(Self.name, scenario.rawValue, count, trips: all)
        case .messageTrip:
            let session = try await connect("/echo"), stream = try await session.openStream()
            func trip(_: Int) async throws {
                try await stream.write(Self.payload.span.bytes.extracting(first: size))
                var left = size
                while left > 0, let count = try await stream.read({ $0.byteCount }) { left -= count }
            }
            _ = try await trips(count / 10, trip)
            let measure = Measure(), all = try await trips(count, trip)
            measure.end(Self.name, scenario.rawValue, count, trips: all)
        case .streams:
            let session = try await connect("/echo")
            func run(_ count: Int) async throws {
                try await withThrowingDiscardingTaskGroup { group in
                    for worker in 0..<parallel {
                        group.addTask { for _ in 0..<count / parallel + (worker < count % parallel ? 1 : 0) { try await exchange(session, size) } }
                    }
                }
            }
            try await run(count / 10)
            let measure = Measure()
            try await run(count)
            measure.end(Self.name, scenario.rawValue, count)
        case .download, .upload:
            let isDownload = scenario == .download, session = try await connect(isDownload ? "/source" : "/sink")
            func run(_ count: Int) async throws {
                try await withThrowingDiscardingTaskGroup { group in
                    for _ in 0..<parallel { group.addTask { try await isDownload ? download(session, count / parallel) : upload(session, count / parallel) } }
                }
            }
            try await run(count / 8)
            let measure = Measure()
            try await run(count)
            measure.end(Self.name, "\(scenario.rawValue)-\(parallel)", count / parallel * parallel)
        case .datagramsIn:
            let session = try await connect("/datagram-source")
            func run(_ count: Int) async throws -> (Int, last: UInt64) {
                let stream = try await session.openStream()
                try await stream.write((bytes(count) + bytes(size)).span.bytes, isLast: true)
                let tally = Tally()
                let receiving = Task {
                    while tally.got.load(ordering: .relaxed) < count {
                        guard try await session.readDatagram({ $0.byteCount == size }) else { continue }
                        tally.last.store(time(), ordering: .relaxed)
                        tally.got.add(1, ordering: .relaxed)
                    }
                }
                // Over when all are there, or the server has ended its stream and none came for 50 ms.
                _ = try await stream.readToEnd()
                while tally.got.load(ordering: .relaxed) < count, time() &- tally.last.load(ordering: .relaxed) < 50_000_000 { try await Task.sleep(for: .milliseconds(5)) }
                receiving.cancel()
                _ = await receiving.result
                return (tally.got.load(ordering: .relaxed), tally.last.load(ordering: .relaxed))
            }
            _ = try await run(count / 10)
            let measure = Measure(), (got, last) = try await run(count)
            measure.end(Self.name, scenario.rawValue, got, last: last, lost: count - got)
        case .datagramsOut:
            let session = try await connect("/datagram-sink")
            func run(_ count: Int, whole: Int) async throws -> (Int, last: UInt64) {
                for _ in 0..<count { try await session.sendDatagram(Self.payload.span.bytes.extracting(first: size)) }
                var told = 0, at = time()
                while told < whole, time() - at < 100_000_000 {
                    let stream = try await session.openStream()
                    stream.finish()
                    let answer = try await stream.readToEnd().reduce(0) { $0 << 8 | Int($1) }
                    if answer != told { (told, at) = (answer, time()) }
                    if told < whole { try await Task.sleep(for: .milliseconds(5)) }
                }
                return (told, at)
            }
            let (before, _) = try await run(count / 10, whole: count / 10), measure = Measure(), (got, last) = try await run(count, whole: before + count)
            measure.end(Self.name, scenario.rawValue, got - before, last: last, lost: max(0, count - (got - before)))
        }
    }

    private func trips(_ count: Int, _ trip: (Int) async throws -> Void) async throws -> [UInt64] {
        var trips: [UInt64] = []
        trips.reserveCapacity(count)
        for index in 0..<count {
            let start = time()
            try await trip(index)
            trips.append(time() - start)
        }
        return trips
    }

    private func exchange(_ session: AsyncWebTransport, _ size: Int) async throws {
        let stream = try await session.openStream()
        try await stream.write(Self.payload.span.bytes.extracting(first: size), isLast: true)
        var back = 0
        while let count = try await stream.read({ $0.byteCount }) { back += count }
        guard back == size else { throw Failure(description: "\(back) bytes came back of \(size)") }
    }

    private func download(_ session: AsyncWebTransport, _ share: Int) async throws {
        let stream = try await session.openStream()
        try await stream.write(bytes(share).span.bytes, isLast: true)
        var got = 0
        while let count = try await stream.read({ $0.byteCount }) { got += count }
        guard got == share else { throw Failure(description: "\(got) bytes came of \(share)") }
    }

    private func upload(_ session: AsyncWebTransport, _ share: Int) async throws {
        let stream = try await session.openStream()
        var left = share
        while left > 0 {
            let count = min(left, Self.payload.count)
            left -= count
            try await stream.write(Self.payload.span.bytes.extracting(first: count), isLast: left == 0)
        }
        _ = try await stream.readToEnd()
    }
}
