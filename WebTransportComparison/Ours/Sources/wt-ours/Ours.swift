import ArgumentParser
import ArgumentParserMacros
import Bytes
import BytesSockets
import Darwin
import SwurlCore
import Synchronization

enum Scenario: String, ExpressibleByArgument, CaseIterable {
    case echo, setup, setupResumed = "setup-resumed", datagramTrip = "datagram-trip", streamTrip = "stream-trip", messageTrip = "message-trip", streams, download, upload
    case datagramsIn = "datagrams-in", datagramsOut = "datagrams-out"
    case setupParallel = "setup-parallel", setupServers = "setup-servers", openMany = "open-many", downloadSessions = "download-sessions", tripBesideLoad = "trip-beside-load"

    var isTransfer: Bool { [.download, .upload, .downloadSessions].contains(self) }
    var isTrip: Bool { [.datagramTrip, .streamTrip, .messageTrip, .tripBesideLoad].contains(self) }
    var count: Int {
        switch self {
        case .echo, .setup, .setupResumed, .setupServers: 200
        case .setupParallel: 400
        case .openMany: 1_000
        case .tripBesideLoad: 2_000
        case .datagramTrip, .streamTrip, .messageTrip: 10_000
        case .streams: 20_000
        case .datagramsIn, .datagramsOut: 100_000
        case .download, .upload, .downloadSessions: 256 << 20
        }
    }

    var parallel: Int {
        switch self {
        case .streams: 100
        case .setupParallel, .openMany: 16
        case .downloadSessions: 8
        default: 1
        }
    }
}

func time() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
func after(milliseconds: UInt64) -> Deadline { Deadline(after: milliseconds * 1_000_000, from: time()) }

/// What the connections were, for `compare`, which says what everybody did.
final class Connections: Sendable {
    private let full = Atomic(0), sockets = Atomic(0)

    func count(isResumed: Bool, _ use: DatagramSocketUse) {
        if !isResumed { full.add(1, ordering: .relaxed) }
        if use == .own { sockets.add(1, ordering: .relaxed) }
    }

    func tell() { fputs("full handshakes: \(full.load(ordering: .relaxed))\nsockets: \(sockets.load(ordering: .relaxed) + sharedCount)\n", stderr) }

    /// Those that connections have in common are still there at the end.
    private var sharedCount: Int {
        guard sockets.load(ordering: .relaxed) == 0 else { return 0 }
        return (0..<getdtablesize()).count { descriptor in
            var kind: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
            return getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &kind, &size) == 0 && kind == SOCK_DGRAM
        }
    }
}

/// The URL of the server that many ports further.
func address(_ url: String, server: Int, _ path: String) -> String {
    guard server > 0, let colon = url.lastIndex(of: ":"), let port = Int(url[url.index(after: colon)...]) else { return url + path }
    return "\(url[...colon])\(port + server)\(path)"
}

/// Where the threads of a scenario put what they measured.
final class Times: Sendable {
    private let times = Mutex([UInt64]())
    var all: [UInt64] { times.withLock(\.self) }
    func append(_ more: [UInt64]) { times.withLock { $0 += more } }
}

struct Failure: Error, CustomStringConvertible { var description: String }

enum Runtime: String, ExpressibleByArgument, CaseIterable { case waits, async, oneThread = "one-thread" }
enum Sockets: String, ExpressibleByArgument, CaseIterable {
    case own, handedOn = "handed-on", shared, sharedByAll = "shared-all"

    var use: DatagramSocketUse {
        switch self {
        case .own: .own
        case .handedOn: .handedOn
        case .shared: .sharedPerServer
        case .sharedByAll: .sharedByAll
        }
    }
}

/// What the clients in Rust and Go have too.
///
/// - Parameter resumes: Whether TLS sessions are kept for the next connection, swurl's default. Else each shakes hands in full.
func options(resumes: Bool, _ sockets: Sockets) -> WebTransportClientOptions {
    var options = WebTransportClientOptions()
    options.transfer.tls.verifies = false
    options.transfer.tls.keepsSessions = resumes
    options.transfer.connection.datagramSockets = sockets.use
    options.streamReceiveWindow = 32 << 20
    options.connectionReceiveWindow = 64 << 20
    options.datagramReceiveBuffer = 16 << 20
    return options
}

/// A number as the servers read it.
func bytes(_ value: Int) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: value >> (56 - 8 * $0)) } }

/// swurl's WebTransport client in the scenarios of ../../../README.md: by calls that wait, or ``Tasks``.
@DirectParsing
@main struct Ours: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ours")

    @Argument var scenario: Scenario
    @Option var url: String
    @Option var count: Int?
    @Option var size: Int?
    @Option var parallel: Int?
    @Option(help: "Calls that wait on this thread, tasks on the threads they have without asking, or tasks on the one that waits for the sockets.") var runtime = Runtime.waits
    @Option(help: "How connections come by their sockets.") var sockets = Sockets.own
    @Option(help: "How many servers there are, at the URL's port and those after it.") var servers = 1
    @Option(help: "Not looked at: any certificate is trusted.") var certificateHash: String?

    private static let name = "ours (waits)"
    private static let payload = [UInt8](repeating: 0x61, count: 64 << 10)

    private func connect(_ path: String, server: Int = 0, _ tally: Connections? = nil) throws -> WebTransportClient {
        let session = try WebTransportClient.connect(to: address(url, server: server, path), options(resumes: scenario == .setupResumed, sockets), until: after(milliseconds: 10_000))
        tally?.count(isResumed: session.isResumed, session.socketUse)
        return session
    }

    func run() async throws {
        // (macOS gives a shell's programs 256 descriptors.)
        var limit = rlimit()
        getrlimit(RLIMIT_NOFILE, &limit)
        limit.rlim_cur = min(limit.rlim_max, 10_240)
        setrlimit(RLIMIT_NOFILE, &limit)
        if runtime == .waits { try wait() } else {
            let tasks = Tasks(name: runtime == .async ? "ours (async)" : "ours (async, one thread)", url: url, resumes: scenario == .setupResumed, sockets: sockets, servers: servers)
            try await withTaskExecutorPreference(runtime == .async ? nil : AsyncWebTransport.executor) {
                try await tasks.run(
                    scenario, count: count ?? scenario.count, size: size ?? (scenario.isTrip ? 32 : scenario == .streams ? 1_024 : 1_000), parallel: parallel ?? scenario.parallel
                )
            }
        }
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
        case .setup, .setupResumed, .setupServers:
            let count = count ?? 200, tally = Connections()
            for index in 0..<min(max(count / 10, 1), 20) {
                var session = try connect("/echo", server: index % servers, tally)
                session.close()
            }
            var trips: [UInt64] = []
            trips.reserveCapacity(count)
            let measure = Measure()
            for index in 0..<count {
                let start = time()
                var session = try connect("/echo", server: index % servers, tally)
                trips.append(time() - start)
                session.close(until: Deadline(time: 0))
            }
            measure.end(Self.name, scenario.rawValue, count, trips: trips)
            tally.tell()
        case .setupParallel:
            let count = count ?? scenario.count, parallel = parallel ?? scenario.parallel, tally = Connections()
            // `parallel` at a time, each closed before that thread's next.
            func run(_ count: Int) -> [UInt64] {
                let started = Atomic(0), times = Times()
                threads(parallel) {
                    var trips: [UInt64] = []
                    while started.add(1, ordering: .relaxed).oldValue < count {
                        let start = time()
                        var session = try connect("/echo", tally)
                        trips.append(time() - start)
                        session.close(until: Deadline(time: 0))
                    }
                    times.append(trips)
                }
                return times.all
            }
            _ = run(count / 10)
            let measure = Measure(), trips = run(count)
            measure.end(Self.name, scenario.rawValue, count, trips: trips)
            tally.tell()
        case .openMany: throw Failure(description: "A thread waits for one session: --runtime async")
        case .downloadSessions:
            let parallel = parallel ?? scenario.parallel, share = (count ?? scenario.count) / parallel, tally = Connections()
            let warm = Atomic(0), measure = Mutex<Measure?>(nil)
            threads(parallel) {
                var session = try connect("/source", tally)
                try download(&session, share / 8, 1)
                // All begin together.
                if warm.add(1, ordering: .acquiringAndReleasing).newValue == parallel {
                    measure.withLock { $0 = Measure() }
                    warm.store(.max, ordering: .releasing)
                }
                while warm.load(ordering: .acquiring) != .max { usleep(100) }
                try download(&session, share, 1)
            }
            measure.withLock { $0! }.end(Self.name, scenario.rawValue, share * parallel)
            tally.tell()
        case .tripBesideLoad:
            let count = count ?? scenario.count, size = size ?? 32, tally = Connections()
            var session = try connect("/echo", tally)
            startDetachedThread {
                guard var busy = try? connect("/source", tally) else { return }
                while (try? download(&busy, 64 << 20, 1)) != nil {}
            }
            _ = try datagramTrips(&session, from: 0, count / 10, size)
            let measure = Measure(), (trips, lost) = try datagramTrips(&session, from: count, count, size)
            measure.end(Self.name, scenario.rawValue, count, trips: trips, lost: lost)
            tally.tell()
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

    /// Runs `body` on that many threads, and waits for them.
    private func threads(_ count: Int, _ body: @escaping @Sendable () throws -> Void) {
        guard count > 0 else { return }
        let thread = JoinableThread {
            do { try body() } catch {
                fputs("\(error)\n", stderr)
                _exit(1)
            }
        }
        guard let thread else { fatalError("No thread left") }
        threads(count - 1, body)
        thread.join()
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
