internal import Bytes
package import BytesSockets
internal import Darwin
public import HTTPBytes
internal import Synchronization

/// `--doh-url`: names looked up by asking a server over HTTPS (RFC 8484) in place of the system.
public struct NameServiceOptions: Sendable {
    /// The server, an `https` URL. Its own name is the system's to look up, or `--resolve`'s.
    public var url: HTTPURL
    /// `--doh-insecure`: `false` to take any certificate. The transfer's own `-k` says nothing of this server.
    public var verifies = true
    /// `--doh-cert-status`: it must send word from its certificate's issuer. The transfer's own `--cert-status` says nothing of this server, either.
    public var asksStatus = false

    public init(url: HTTPURL) { self.url = url }
}

/// Names looked up for all threads that make a client's connections: each has to wait for its own, and all of them share the connection to the server, one question for each name, and
/// what it said for a minute (as curl does).
///
/// Both kinds of address are asked for at once, and several names too: on one connection if the server speaks HTTP/2, on more otherwise. A thread of the service's own asks. It's started by the
/// first question, and goes, its connection with it, after a while without any, or with ``close()``.
package final class SecureNameService: Sendable {
    /// What an answer counts for: whom to ask, and how it's made sure that it's them.
    fileprivate struct Service: Equatable, Sendable {
        var url: HTTPURL, verifies: Bool, asksStatus: Bool
        var rootFiles: [[UInt8]], rootDirectories: [[UInt8]], revocationFile: [UInt8]?, asksSystem: Bool
        var overrides: [ConnectionOptions.AddressOverride], localEnd: LocalEnd?, trafficClass: Int32

        init(_ service: NameServiceOptions, _ options: TransferOptions) {
            (url, verifies, asksStatus) = (service.url, service.verifies, service.asksStatus)
            (rootFiles, rootDirectories, revocationFile, asksSystem) = (options.tls.rootFiles, options.tls.rootDirectories, options.tls.revocationFile, options.tls.asksSystem)
            (overrides, localEnd, trafficClass) = (options.connection.overrides, options.connection.localEnd, options.connection.trafficClass)
        }

        /// A question's request. (Its time is its own: whoever asked first may have less than those who wait along with them.)
        func request(_ message: [UInt8], within limit: UInt64) -> TransferOptions {
            var request = TransferOptions()
            request.connection.transferTimeout = .nanoseconds(limit)
            request.request.kind = .post
            request.request.contentType = "application/dns-message"
            request.request.body = .bytes(message)
            request.schemes = .secureOnly
            request.connection.overrides = overrides
            request.connection.localEnd = localEnd
            request.connection.trafficClass = trafficClass
            request.tls.offersHTTP2 = true
            request.tls.verifies = verifies
            request.tls.asksStatus = asksStatus
            request.tls.rootFiles = rootFiles
            request.tls.rootDirectories = rootDirectories
            request.tls.asksSystem = asksSystem
            request.tls.revocationFile = revocationFile
            return request.gathering(atMost: DNSMessage.maximumByteCount)
        }
    }

    /// One question, whoever waits for its answer.
    fileprivate final class Question: Sendable {
        private let service: Service, host: [UInt8]
        let type: DNSMessage.RecordType, message: [UInt8]
        var url: HTTPURL { service.url }
        func request(within limit: UInt64) -> TransferOptions { service.request(message, within: limit) }

        private init(_ service: Service, _ host: [UInt8], _ type: DNSMessage.RecordType, _ message: [UInt8]) { (self.service, self.host, self.type, self.message) = (service, host, type, message) }

        /// `nil` if `host` can't be a name in DNS.
        fileprivate static func make(_ service: Service, _ host: [UInt8], _ type: DNSMessage.RecordType) -> Question? {
            DNSMessage.query(host, type).map { Question(service, host, type, $0) }
        }

        fileprivate func isAbout(_ service: Service, _ host: [UInt8], _ type: DNSMessage.RecordType) -> Bool {
            // (A copy of the reference: a span can't borrow a property.)
            let own = self.host
            return type == self.type && own.span.bytes.equalsIgnoringASCIICase(host.span.bytes) && service == self.service
        }
    }

    /// Somebody who waits, until they look what came of it.
    private struct Asker {
        let number: Int
        /// (Used with the lock only: the queue it wakes goes once the asker has left the list.)
        let waker: EventQueue.Waker
        /// How many answers are still to come.
        var missingCount: Int
        var addresses: [(type: DNSMessage.RecordType, addresses: [[UInt8]])] = []
    }

    private struct State {
        /// Good answers, and until when they count.
        var known: [(question: Question, addresses: [[UInt8]], until: UInt64)] = []
        /// Questions without an answer, and who waits for each.
        var open: [(question: Question, askers: [Int])] = []
        var askers: [Asker] = [], lastNumber = 0
        /// Those that the thread hasn't taken yet, and those that nobody waits for any more.
        var arrived: [Question] = [], givenUp: [Question] = []
        /// Whether there's a thread, or one is about to be; and what wakes it, while it can hear.
        var hasThread = false, waker: EventQueue.Waker?
        var isClosed = false
    }

    private let state = Mutex(State())
    private let context: ConnectionContext
    private static let lifetime: UInt64 = 60_000_000_000
    private static let maximumKnownCount = 1000
    /// How long the other kind of address is waited for, once there are some of one kind (RFC 8305, 3): a server that says nothing of the other mustn't cost the whole time there is.
    private static let patience: UInt64 = 50_000_000

    /// How a server is noticed that went away, or the network to it: what's asked then goes to another connection, and what was asked is asked there once more.
    private let silence: SilenceWatch.Limits

    /// How long a question's first try may take; each later one twice as long. (One that got stuck, on its stream or on the way to the server, would keep whoever asks for the same name from ever
    /// having an answer.)
    fileprivate let firstLimit: UInt64

    package init(_ context: ConnectionContext, silence: SilenceWatch.Limits = SecureNameService.silence, firstLimit: UInt64 = 5_000_000_000) {
        (self.context, self.silence, self.firstLimit) = (context, silence, firstLimit)
    }

    package static var silence: SilenceWatch.Limits {
        var limits = SilenceWatch.Limits()
        // (Somebody waits for a name, and asking twice does nothing.)
        limits.longestDoubt = 1_000_000_000
        return limits
    }

    /// Nobody asks any more: whoever waits is told that the name wasn't found, and so is whoever asks from now on. The thread ends, and its connection.
    package func close() {
        state.withLock { state in
            state.isClosed = true
            (state.open, state.arrived, state.known) = ([], [], [])
            for asker in state.askers { asker.waker.wake() }
            state.waker?.wake()
        }
    }

    // MARK: Who asks

    /// What the server says of `host`. A kind it gives no good answer about isn't there, and the next request asks for it again: only good answers are kept, that there's none among them.
    ///
    /// - Parameters:
    ///   - options: The transfer's.
    ///   - abort: What ends the wait from another thread.
    package func addresses(
        of host: [UInt8], port: UInt16, _ wanted: ConnectionOptions.Family, _ nameService: NameServiceOptions, _ options: TransferOptions, deadline: Deadline, abort: HandshakeAbort?
    ) throws(Resolver.Failure) -> [SocketAddress] {
        // IPv6 first, as the system has them.
        let types: [DNSMessage.RecordType] = switch wanted { case .any: [.aaaa, .a]; case .v4: [.a]; case .v6: [.aaaa] }
        // (A server that says nothing isn't waited for without end. Without a descriptor to be had there's no connection either.)
        let deadline = Client.setupDeadline(deadline), service = Service(nameService, options)
        guard var queue = EventQueue(eventCapacity: 1) else { throw .notFound }
        let waker = queue.waker, (number, needsThread) = state.withLock { Self.ask(types.compactMap { Question.make(service, host, $0) }, service, host, waker, &$0) }
        if needsThread { startThread() }
        abort?.begin(waking: waker)
        // (Both before the queue goes.)
        defer { abort?.end() }
        var limit = deadline.time
        while true {
            let (isOver, hasSome) = state.withLock { state in
                let asker = state.askers.first { $0.number == number }!
                return (state.isClosed || asker.missingCount == 0, asker.addresses.contains { !$0.addresses.isEmpty })
            }
            // (The abort is asked without the service's lock: it has its own while it wakes.)
            if isOver || abort?.isAborted ?? false { break }
            let time = now()
            if hasSome, limit == deadline.time { limit = Swift.min(limit, time &+ Self.patience) }
            if time >= limit { break }
            _ = queue.wait(until: Deadline(time: limit))
        }
        let (asker, isClosed) = state.withLock { (Self.leave(number, &$0), $0.isClosed) }
        let found = types.flatMap { type in asker.addresses.first { $0.type == type }?.addresses ?? [] }
        guard !found.isEmpty else { throw asker.missingCount > 0 && !isClosed && now() >= deadline.time ? .timedOut : .notFound }
        return found.compactMap { SocketAddress(bytes: $0, port: port) }
    }

    /// Notes what somebody wants to know: what's known they have, and where a question is open they wait along.
    ///
    /// - Returns: Their number, and whether there's to be a thread.
    private static func ask(
        _ questions: [Question], _ service: Service, _ host: [UInt8], _ waker: EventQueue.Waker, _ state: inout State
    ) -> (number: Int, needsThread: Bool) {
        state.lastNumber += 1
        var asker = Asker(number: state.lastNumber, waker: waker, missingCount: 0)
        let time = now()
        state.known.removeAll { $0.until <= time }
        for question in questions where !state.isClosed {
            if let known = state.known.first(where: { $0.question.isAbout(service, host, question.type) }) {
                asker.addresses.append((question.type, known.addresses))
                continue
            }
            asker.missingCount += 1
            if let index = state.open.firstIndex(where: { $0.question.isAbout(service, host, question.type) }) {
                state.open[index].askers.append(asker.number)
            } else {
                state.open.append((question, [asker.number]))
                state.arrived.append(question)
            }
        }
        state.askers.append(asker)
        guard !state.arrived.isEmpty else { return (asker.number, false) }
        state.waker?.wake()
        defer { state.hasThread = true }
        return (asker.number, !state.hasThread)
    }

    /// Somebody has heard enough. What nobody else waits for is given up.
    private static func leave(_ number: Int, _ state: inout State) -> Asker {
        for index in state.open.indices.reversed() {
            guard let place = state.open[index].askers.firstIndex(of: number) else { continue }
            state.open[index].askers.remove(at: place)
            guard state.open[index].askers.isEmpty else { continue }
            let question = state.open.remove(at: index).question
            if let place = state.arrived.firstIndex(where: { $0 === question }) { state.arrived.remove(at: place) } else {
                state.givenUp.append(question)
                state.waker?.wake()
            }
        }
        return state.askers.remove(at: state.askers.firstIndex { $0.number == number }!)
    }

    // MARK: The thread

    private func startThread() {
        if !startDetachedThread(quality: QOS_CLASS_USER_INITIATED, { [self] in run() }) { giveUp() }
    }

    private func run() {
        var limits = ParallelLimits()
        limits.endsUnwantedConnecting = true
        limits.hasSupplyTimes = true
        limits.silence = silence
        guard let client = ParallelClient(Client(context: context), limits) else { return giveUp() }
        state.withLock { $0.waker = client.waker }
        client.run(Questions(self, client))
    }

    /// There's nobody to ask: no thread, or nothing to wait with.
    private func giveUp() {
        state.withLock { state in
            state.hasThread = false
            state.arrived = []
            for (question, _) in state.open { Self.end(question, nil, &state) }
        }
    }

    fileprivate enum Next { case question(Question), wait, over }

    /// The next question, if there is one.
    ///
    /// - Parameter isPatient: Whether the thread stays though there's none. It's decided with the lock that takes new ones: once it's over, the next question starts another.
    fileprivate func next(isPatient: Bool) -> Next {
        state.withLock { state in
            if !state.isClosed {
                if !state.arrived.isEmpty { return .question(state.arrived.removeFirst()) }
                if isPatient || !state.open.isEmpty { return .wait }
            }
            // (Nobody wakes the queue from here on, which goes soon.)
            (state.waker, state.hasThread, state.givenUp) = (nil, false, [])
            return .over
        }
    }

    fileprivate func takeGivenUp() -> [Question] {
        state.withLock { state in
            defer { state.givenUp = [] }
            return state.givenUp
        }
    }

    /// Whether anybody waits for the answer.
    fileprivate func isOpen(_ question: Question) -> Bool { state.withLock { $0.open.contains { $0.question === question } } }
    /// - Parameter addresses: `nil` without a good answer.
    fileprivate func end(_ question: Question, _ addresses: [[UInt8]]?) { state.withLock { Self.end(question, addresses, &$0) } }

    private static func end(_ question: Question, _ addresses: [[UInt8]]?, _ state: inout State) {
        guard let index = state.open.firstIndex(where: { $0.question === question }) else { return }
        let numbers = state.open.remove(at: index).askers
        if let addresses {
            if state.known.count == maximumKnownCount { state.known.removeFirst() }
            state.known.append((question, addresses, now() &+ lifetime))
        }
        for place in state.askers.indices where numbers.contains(state.askers[place].number) {
            state.askers[place].missingCount -= 1
            if let addresses { state.askers[place].addresses.append((question.type, addresses)) }
            state.askers[place].waker.wake()
        }
    }

    /// For tests: whether there's a thread.
    package var isAsking: Bool { state.withLock { $0.hasThread } }
    /// For tests: how many wait.
    package var askerCount: Int { state.withLock { $0.askers.count } }
}

/// A question on its way to the server, and its answer.
private final class Exchange {
    let question: SecureNameService.Question, transfer: ParallelTransfer
    /// It was asked once more, on another connection than the one that took it along.
    var isRepeated = false
    private var limit: UInt64
    private let gathering: Gathering

    private final class Gathering: ParallelHandler {
        var gatherer = ResponseGatherer()

        func receiveField(_ field: HTTPFieldView) { gatherer.receiveField(field) }
        func receiveHead(_ head: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition { try gatherer.receiveHead(head, bytes: bytes) }
        func receiveBody(_ bytes: RawSpan) throws(TransferError) { try gatherer.receiveBody(bytes) }
        func willSend(_ head: RawSpan) { gatherer.willSend(head) }
    }

    init(_ question: SecureNameService.Question, within limit: UInt64) {
        (self.question, self.limit) = (question, limit)
        gathering = Gathering()
        transfer = ParallelTransfer(question.url, question.request(within: limit), handler: gathering)
    }

    /// Whether it's worth asking again, which it's made ready for.
    func mayBeAskedAgain(after failure: TransferError) -> Bool {
        if failure.isTimeout {
            limit = Swift.min(limit &* 2, 60_000_000_000)
            transfer.options = question.request(within: limit)
            return true
        }
        // (A connection that was there already may have been dead, or about to go. A new one's failure is the server's.)
        guard transfer.info.isConnectionReused, !isRepeated else { return false }
        isRepeated = true
        return true
    }

    /// `nil` without a good answer.
    func takeAddresses() -> [[UInt8]]? {
        guard let answer = gathering.gatherer.takeResponse(from: transfer.url, transfer.info), answer.status == .ok else { return nil }
        return DNSMessage.addresses(question.type, in: answer.body)
    }
}

/// What the service's thread does.
private final class Questions {
    private let service: SecureNameService
    private unowned let client: ParallelClient
    private var exchanges: [Exchange] = []
    /// When the thread goes, if nobody asks until then.
    private(set) var wakeTime = UInt64.max
    private var isPatient = true
    /// (The next name is often asked for soon: a page's, a command's.)
    private static let patience: UInt64 = 15_000_000_000

    init(_ service: SecureNameService, _ client: ParallelClient) { (self.service, self.client) = (service, client) }
}

extension Questions: ParallelSupply {
    func nextTransfer() -> ParallelNext {
        switch service.next(isPatient: isPatient) {
        case let .question(question):
            let exchange = Exchange(question, within: service.firstLimit)
            exchanges.append(exchange)
            (isPatient, wakeTime) = (true, .max)
            return .transfer(exchange.transfer)
        case .wait:
            if exchanges.isEmpty, wakeTime == .max { wakeTime = now() &+ Self.patience }
            return .wait
        case .over: return .stop
        }
    }

    func didEnd(_ transfer: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
        guard let index = exchanges.firstIndex(where: { $0.transfer === transfer }) else { return .done }
        let exchange = exchanges[index]
        if let failure, service.isOpen(exchange.question), exchange.mayBeAskedAgain(after: failure) { return .again(after: 0) }
        exchanges.remove(at: index)
        service.end(exchange.question, failure == nil ? exchange.takeAddresses() : nil)
        if exchanges.isEmpty { wakeTime = now() &+ Self.patience }
        return .done
    }

    func isTime() {
        (isPatient, wakeTime) = (false, .max)
        // (That's when the next is asked for.)
        client.waker.wake()
    }

    func didWake() {
        for question in service.takeGivenUp() {
            guard let index = exchanges.firstIndex(where: { $0.question === question }) else { continue }
            _ = client.cancel(exchanges.remove(at: index).transfer)
        }
        if exchanges.isEmpty, wakeTime == .max { wakeTime = now() &+ Self.patience }
    }
}

/// As much of DNS's messages (RFC 1035) as asking for a name's addresses takes.
package enum DNSMessage {
    package enum RecordType: UInt16, Sendable { case a = 1, aaaa = 28 }

    static let maximumByteCount = 1 << 16

    /// The question; `nil` if `host` can't be a name in DNS.
    package static func query(_ host: [UInt8], _ type: RecordType) -> [UInt8]? {
        // No number of its own (a cache may answer), "recursion desired", one question.
        var message: [UInt8] = [0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]
        var labels = host.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        if labels.count > 1, labels.last?.isEmpty ?? false { labels.removeLast() }
        for label in labels {
            guard 1...63 ~= label.count else { return nil }
            message.append(sectionPrefixedBy: UInt8.self) { $0 += label }
        }
        message.append(0)
        guard message.count - 12 <= 255 else { return nil }
        message += [0, UInt8(type.rawValue), 0, 1]
        return message
    }

    /// The addresses of that type in an answer, whichever names they're for: a server follows the aliases itself. None if it has none, or says
    /// that there's no such name; `nil` of an answer that's cut short, or says that something went wrong.
    package static func addresses(_ type: RecordType, in message: [UInt8]) -> [[UInt8]]? {
        guard message.count >= 12, message[2] & 0x80 != 0, [0, 3].contains(message[3] & 0x0F) else { return nil }
        func number(_ offset: Int) -> Int { Int(message[offset]) << 8 | Int(message[offset + 1]) }
        var position = 12, found: [[UInt8]] = []
        /// Passes over a name: labels, and a zero or a pointer to the rest.
        func skipName() -> Bool {
            while position < message.count {
                let length = Int(message[position])
                if length >= 0xC0 { position += 1 }
                position += 1
                if length == 0 || length >= 0xC0 { return position <= message.count }
                guard length < 64 else { return false }
                position += length
            }
            return false
        }
        for _ in 0..<number(4) {
            guard skipName(), position + 4 <= message.count else { return nil }
            position += 4
        }
        for _ in 0..<number(6) {
            guard skipName(), position + 10 <= message.count else { return nil }
            let record = number(position), `class` = number(position + 2), byteCount = number(position + 8)
            position += 10
            guard position + byteCount <= message.count else { return nil }
            if record == Int(type.rawValue), `class` == 1, byteCount == (type == .a ? 4 : 16) { found.append(Array(message[position..<position + byteCount])) }
            position += byteCount
        }
        return found
    }
}
