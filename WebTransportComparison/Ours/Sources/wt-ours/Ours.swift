import ArgumentParser
import Bytes
import BytesSockets
import Darwin
import SwurlCore

enum Scenario: String, ExpressibleByArgument, CaseIterable {
    case echo, setup, setupResumed = "setup-resumed", datagramTrip = "datagram-trip", streamTrip = "stream-trip", messageTrip = "message-trip", streams, download, upload
    case datagramsIn = "datagrams-in", datagramsOut = "datagrams-out"
}

func time() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
func after(milliseconds: UInt64) -> Deadline { Deadline(after: milliseconds * 1_000_000, from: time()) }

func tell(fullHandshakes count: Int) { fputs("full handshakes: \(count)\n", stderr) }

struct Failure: Error, CustomStringConvertible { var description: String }

enum Runtime: String, ExpressibleByArgument, CaseIterable { case waits, async }

/// What the clients in Rust and Go have too.
///
/// - Parameter resumes: Whether TLS sessions are kept for the next connection, swurl's default, and with them its socket. Else each shakes hands in full.
func options(resumes: Bool) -> WebTransportClientOptions {
    var options = WebTransportClientOptions()
    options.transfer.tls.verifies = false
    options.transfer.tls.keepsSessions = resumes
    options.streamReceiveWindow = 32 << 20
    options.connectionReceiveWindow = 64 << 20
    options.datagramReceiveBuffer = 16 << 20
    return options
}

/// A number as the servers read it.
func bytes(_ value: Int) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: value >> (56 - 8 * $0)) } }

/// swurl's WebTransport client in the scenarios of ../../../README.md: by calls that wait, or ``Tasks``.
@main struct Ours: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ours")

    @Argument var scenario: Scenario
    @Option var url: String
    @Option var count: Int?
    @Option var size: Int?
    @Option var parallel: Int?
    @Option(help: "Calls that wait on this thread, or tasks.") var runtime = Runtime.waits
    @Option(help: "Not looked at: any certificate is trusted.") var certificateHash: String?

    private static let name = "ours (waits)"
    private static let payload = [UInt8](repeating: 0x61, count: 64 << 10)

    private func connect(_ path: String) throws -> WebTransportClient {
        try WebTransportClient.connect(to: url + path, options(resumes: scenario == .setupResumed), until: after(milliseconds: 10_000))
    }

    func run() async throws {
        if runtime == .async {
            let isTransfer = scenario == .download || scenario == .upload, isSmall = [.datagramTrip, .streamTrip, .messageTrip].contains(scenario)
            let count = count ?? (isTransfer ? 256 << 20 : [.setup, .setupResumed].contains(scenario) ? 200 : isSmall ? 10_000 : scenario == .streams ? 20_000 : 100_000)
            try await Tasks(url: url, resumes: scenario == .setupResumed).run(
                scenario, count: count, size: size ?? (isSmall ? 32 : scenario == .streams ? 1_024 : 1_000), parallel: parallel ?? (scenario == .streams ? 100 : 1)
            )
        } else { try wait() }
        fflush(stdout)
        _exit(0)
    }

    private func wait() throws {
        switch scenario {
        case .echo:
            var session = try connect("/echo")
            let stream = try open(&session)
            session.write(("hello" as StaticString).bytes, to: stream, isLast: true)
            session.sendDatagram(("datagram" as StaticString).bytes)
            var back: [UInt8] = [], datagram: [UInt8]?
            while !session.isOver(stream) || datagram == nil {
                switch try session.next(until: after(milliseconds: 1_000)) {
                case .datagrams: while session.readDatagram({ datagram = [UInt8](copying: $0) }) {}
                case .readable: while session.read(from: stream, { back.append(copying: $0); return $0.byteCount }) > 0 {}
                default: break
                }
            }
            print("\(Self.name)\techo\tstream \(back == Array("hello".utf8) ? "ok" : "WRONG")\tdatagram \(datagram == Array("datagram".utf8) ? "ok" : "WRONG")")
        case .setup, .setupResumed:
            let count = count ?? 200
            var fullCount = 0
            for _ in 0..<min(max(count / 10, 1), 20) {
                var session = try connect("/echo")
                if !session.isResumed { fullCount += 1 }
                session.close()
            }
            var trips: [UInt64] = []
            trips.reserveCapacity(count)
            let measure = Measure()
            for _ in 0..<count {
                let start = time()
                var session = try connect("/echo")
                trips.append(time() - start)
                if !session.isResumed { fullCount += 1 }
                session.close(until: Deadline(time: 0))
            }
            measure.end(Self.name, scenario.rawValue, count, trips: trips)
            tell(fullHandshakes: fullCount)
        case .datagramTrip:
            let count = count ?? 10_000, size = size ?? 32
            var session = try connect("/echo")
            _ = try datagramTrips(&session, from: 0, count / 10, size)
            let measure = Measure()
            let (trips, lost) = try datagramTrips(&session, from: count, count, size)
            measure.end(Self.name, scenario.rawValue, count, trips: trips, lost: lost)
        case .streamTrip:
            let count = count ?? 10_000, size = size ?? 32
            var session = try connect("/echo")
            for _ in 0..<count / 10 { try streams(&session, 1, size, 1) }
            var trips: [UInt64] = []
            trips.reserveCapacity(count)
            let measure = Measure()
            for _ in 0..<count {
                let start = time()
                try streams(&session, 1, size, 1)
                trips.append(time() - start)
            }
            measure.end(Self.name, scenario.rawValue, count, trips: trips)
        case .messageTrip:
            let count = count ?? 10_000, size = size ?? 32
            var session = try connect("/echo")
            let stream = try open(&session)
            for _ in 0..<count / 10 { try message(&session, stream, size) }
            var trips: [UInt64] = []
            trips.reserveCapacity(count)
            let measure = Measure()
            for _ in 0..<count {
                let start = time()
                try message(&session, stream, size)
                trips.append(time() - start)
            }
            measure.end(Self.name, scenario.rawValue, count, trips: trips)
        case .streams:
            let count = count ?? 20_000, size = size ?? 1_024, parallel = parallel ?? 100
            var session = try connect("/echo")
            try streams(&session, count / 10, size, parallel)
            let measure = Measure()
            try streams(&session, count, size, parallel)
            measure.end(Self.name, scenario.rawValue, count)
        case .download, .upload:
            let count = count ?? 256 << 20, parallel = parallel ?? 1, isDownload = scenario == .download
            var session = try connect(isDownload ? "/source" : "/sink")
            func transfer(_ count: Int) throws { try isDownload ? download(&session, count, parallel) : upload(&session, count, parallel) }
            try transfer(count / 8)
            let measure = Measure()
            try transfer(count)
            measure.end(Self.name, "\(scenario.rawValue)-\(parallel)", count / parallel * parallel)
        case .datagramsIn:
            let count = count ?? 100_000, size = size ?? 1_000
            var session = try connect("/datagram-source")
            _ = try datagramsIn(&session, count / 10, size)
            let measure = Measure()
            let (got, last) = try datagramsIn(&session, count, size)
            measure.end(Self.name, scenario.rawValue, got, last: last, lost: count - got)
        case .datagramsOut:
            let count = count ?? 100_000, size = size ?? 1_000
            var session = try connect("/datagram-sink")
            let (before, _) = try datagramsOut(&session, count / 10, size, whole: count / 10)
            let measure = Measure()
            let (got, last) = try datagramsOut(&session, count, size, whole: before + count)
            measure.end(Self.name, scenario.rawValue, got - before, last: last, lost: max(0, count - (got - before)))
        }
    }

    private func open(_ session: inout WebTransportClient) throws -> WebTransportStreamID {
        while true {
            if let stream = try session.openStream() { return stream }
            _ = try session.next()
        }
    }

    private func message(_ session: inout WebTransportClient, _ stream: WebTransportStreamID, _ size: Int) throws {
        session.write(Self.payload.span.bytes.extracting(first: size), to: stream)
        var left = size
        while left > 0 {
            guard case .readable = try session.next() else { continue }
            while left > 0 {
                let count = session.read(from: stream) { $0.byteCount }
                guard count > 0 else { break }
                left -= count
            }
        }
    }

    private func datagramTrips(_ session: inout WebTransportClient, from first: Int, _ count: Int, _ size: Int) throws -> ([UInt64], lost: Int) {
        var trips: [UInt64] = [], lost = 0, payload = [UInt8](repeating: 0x61, count: size)
        trips.reserveCapacity(count)
        for index in first..<first + count {
            payload.replaceSubrange(..<8, with: bytes(index))
            let start = time()
            var isBack = false
            while !isBack {
                session.sendDatagram(payload.span.bytes)
                let limit = after(milliseconds: 100)
                while !isBack {
                    do throws(WebTransportFailure) { _ = try session.next(until: limit) } catch {
                        guard case .timedOut = error else { throw error }
                        lost += 1
                        break
                    }
                    while session.readDatagram({ if $0.unsafeLoadUnaligned(as: UInt64.self).bigEndian == UInt64(index) { isBack = true } }) {}
                }
            }
            trips.append(time() - start)
        }
        return (trips, lost)
    }

    /// `parallel` at a time.
    private func streams(_ session: inout WebTransportClient, _ count: Int, _ size: Int, _ parallel: Int) throws {
        var opened = 0, over = 0, bytes = 0
        func start() throws -> Bool {
            guard opened < count, let stream = try session.openStream() else { return false }
            opened += 1
            guard session.write(Self.payload.span.bytes.extracting(first: size), to: stream, isLast: true) == size else { throw Failure(description: "a new stream without room") }
            return true
        }
        while opened < min(parallel, count), try start() {}
        while over < count {
            switch try session.next() {
            case let .readable(stream):
                while true {
                    let count = session.read(from: stream) { $0.byteCount }
                    guard count > 0 else { break }
                    bytes += count
                }
                if session.isOver(stream) {
                    over += 1
                    _ = try start()
                }
            case .streamsAvailable: while opened - over < parallel, try start() {}
            default: break
            }
        }
        guard bytes == count * size else { throw Failure(description: "\(bytes) bytes came back of \(count * size)") }
    }

    private func download(_ session: inout WebTransportClient, _ count: Int, _ parallel: Int) throws {
        let share = count / parallel, ask = bytes(share)
        for _ in 0..<parallel { try session.write(ask.span.bytes, to: open(&session), isLast: true) }
        var over = 0, bytes = 0
        while over < parallel {
            guard case let .readable(stream) = try session.next() else { continue }
            while true {
                let count = session.read(from: stream) { $0.byteCount }
                guard count > 0 else { break }
                bytes += count
            }
            if session.isOver(stream) { over += 1 }
        }
        guard bytes == share * parallel else { throw Failure(description: "\(bytes) bytes came of \(share * parallel)") }
    }

    private func upload(_ session: inout WebTransportClient, _ count: Int, _ parallel: Int) throws {
        let share = count / parallel
        var left: [WebTransportStreamID: Int] = [:], over = 0
        func fill(_ stream: WebTransportStreamID) {
            var rest = left[stream] ?? 0
            while rest > 0 {
                let next = min(rest, Self.payload.count), count = session.write(Self.payload.span.bytes.extracting(first: next), to: stream, isLast: next == rest)
                rest -= count
                if count < next { break }
            }
            left[stream] = rest
        }
        for _ in 0..<parallel {
            let stream = try open(&session)
            left[stream] = share
            fill(stream)
        }
        while over < parallel {
            switch try session.next() {
            case let .writable(stream): fill(stream)
            case let .readable(stream):
                while session.read(from: stream, { $0.byteCount }) > 0 {}
                if session.isOver(stream) { over += 1 }
            default: break
            }
        }
        guard left.values.allSatisfy({ $0 == 0 }) else { throw Failure(description: "answered too early") }
    }

    /// Those that came, and when the last did: over when the server has ended its stream and none came for 50 ms.
    private func datagramsIn(_ session: inout WebTransportClient, _ count: Int, _ size: Int) throws -> (Int, last: UInt64) {
        let stream = try open(&session)
        let ask = bytes(count) + bytes(size)
        session.write(ask.span.bytes, to: stream, isLast: true)
        var got = 0, last = time()
        while got < count {
            do throws(WebTransportFailure) {
                switch try session.next(until: after(milliseconds: 50)) {
                case .datagrams:
                    while session.readDatagram({ if $0.byteCount == size { got += 1 } }) {}
                    last = time()
                case .readable: while session.read(from: stream, { $0.byteCount }) > 0 {}
                default: break
                }
            } catch {
                guard case .timedOut = error else { throw error }
                if session.isOver(stream) { return (got, last) }
            }
        }
        return (got, last)
    }

    /// The server's count once all are there (`whole`) or it hasn't grown for 100 ms, and when it was first told.
    private func datagramsOut(_ session: inout WebTransportClient, _ count: Int, _ size: Int, whole: Int) throws -> (Int, last: UInt64) {
        for _ in 0..<count { while session.sendDatagram(Self.payload.span.bytes.extracting(first: size)) == .full { _ = try session.next() } }
        var told = 0, at = time()
        while told < whole, time() - at < 100_000_000 {
            let stream = try open(&session)
            session.finish(stream)
            var answer = 0
            while !session.isOver(stream) {
                _ = try session.next()
                while session.read(from: stream, { bytes in
                    for index in 0..<bytes.byteCount { answer = answer << 8 | Int(bytes.unsafeLoad(fromByteOffset: index, as: UInt8.self)) }
                    return bytes.byteCount
                }) > 0 {}
            }
            if answer != told { (told, at) = (answer, time()) }
            if told < whole { usleep(5_000) }
        }
        return (told, at)
    }
}
