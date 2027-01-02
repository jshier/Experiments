internal import Bytes
internal import BytesQUIC
internal import BytesSockets
internal import Darwin
internal import HTTP2
internal import HTTP3
public import HTTPBytes

/// Where the response of one of many transfers goes: what ``ResponseHandler`` and ``TransferObserver`` say, for an object. (``TransferObserver/progress(_:)`` isn't
/// called: ``ParallelSupply/tick(_:)`` is, for all of them.)
public protocol ParallelHandler: AnyObject, ResponseHandler, TransferObserver {}

/// Where a ``ParallelClient``'s transfers come from, and what becomes of them. ``didAbandon(_:)``, ``tick(_:)``, ``didWake()``, and ``willWait()`` do nothing unless
/// implemented; one that's misspelt does nothing either, and the compiler says so only where the conformance is an extension with the methods in it.
public protocol ParallelSupply: AnyObject {
    /// The next transfer, asked for once there's been room for the one before it.
    func nextTransfer() -> ParallelNext
    /// A transfer is over.
    ///
    /// - Parameter failure: Why it failed, or `nil`.
    func didEnd(_ transfer: ParallelTransfer, failure: TransferError?) -> ParallelVerdict
    /// A transfer won't be made, or not again, since everything stops.
    func didAbandon(_ transfer: ParallelTransfer)
    /// Half a second passed, or the first thing happened (``ParallelLimits/ticks``).
    func tick(_ transfers: ParallelProgress)
    /// Another thread woke the client: maybe there's a next transfer now, where there was only ``ParallelNext/wait``.
    func didWake()
    /// The client has done all there was to do, and waits for something to happen. (Only with a `bodyWindow`: a command has no use for it.)
    ///
    /// - Returns: Whether that's no longer so: ``didWake()`` is called without a wait, or after a look at the sockets.
    func willWait() -> Bool
    /// When it has something to do though nothing comes, or `.max`: ``isTime()`` is called then, or soon after. (Only with a `bodyWindow`, or if it's asked for.)
    var wakeTime: UInt64 { get }
    func isTime()
}

public extension ParallelSupply {
    var wakeTime: UInt64 { .max }
    func isTime() {}
    func didAbandon(_: ParallelTransfer) {}
    func tick(_: ParallelProgress) {}
    func didWake() {}
    func willWait() -> Bool { false }
}

/// What a ``ParallelSupply`` has next.
public enum ParallelNext {
    case transfer(ParallelTransfer)
    case none
    /// None now, and maybe one later: it's asked again when another thread wakes the client. Until something else is said ``ParallelClient/run(_:)`` goes on.
    case wait
    /// Something's wrong with what comes next: all that's under way is abandoned.
    case stop
}

/// What follows from a transfer's end.
public enum ParallelVerdict: Sendable {
    case done
    /// It's made again, so many nanoseconds from now.
    case again(after: UInt64)
    /// Every other one is given up, too.
    case stop
}

/// The transfers there are.
public struct ParallelProgress {
    /// Those started and not over, and those waiting to be made again.
    public var transfers: [ParallelTransfer]
    /// How many are under way.
    public var runningCount: Int
    /// How many were started, tries counted one by one.
    public var startedCount: Int

    public init(transfers: [ParallelTransfer], runningCount: Int, startedCount: Int) {
        self.transfers = transfers
        self.runningCount = runningCount
        self.startedCount = startedCount
    }
}

/// curl's limits on transfers side by side.
public struct ParallelLimits: Sendable {
    /// `--parallel-max`.
    public var maximumCount = 50
    /// `--parallel-max-host`: connections to one host and port; 0 for any number.
    public var maximumConnectionsPerHost = 0
    /// `--parallel-immediate`: a connection is made rather than waiting for one that might be shared.
    public var connectsImmediately = false
    /// Whether ``ParallelSupply/tick(_:)`` is called.
    public var ticks = false
    /// How long a server that has ended a connection's last stream may take to allow another, beyond two round trips, in nanoseconds: then another connection is tried.
    package var streamAllowance = HTTP3State.streamAllowance

    // For a client that lives as long as its program. A command's needs none of them.

    /// How much of a body a server may send ahead of its reader, over HTTP/2 and HTTP/3; 0 for as much as curl allows, whether it's read or not. With it a transfer can be
    /// held back (``ParallelTransfer/holdBack()``): what's kept of one then is that and a quarter of a megabyte at most.
    ///
    /// A long body's server is told of less, once more would only wait on the path, and what else comes over that behind it.
    package var bodyWindow = 0
    /// Whether ``ParallelSupply/wakeTime`` is looked at without a ``bodyWindow``, too.
    var hasSupplyTimes = false

    /// Connections being made at once, over all hosts, each by a thread of its own; 0 for any number.
    package var maximumConnecting = 0
    /// Connections that nothing is on; `nil` for as many as there may be transfers.
    package var maximumIdleCount: Int?
    /// How long one is kept then, in nanoseconds; 0 for as long as there's room.
    package var maximumIdleAge: UInt64 = 0
    /// Of how many places it's remembered that a connection there isn't one to share.
    package var maximumUnsharedRouteCount = 1000

    /// Whether the making of a connection ends when nobody waits for it any more (``ParallelClient/cancel(_:)``).
    package var endsUnwantedConnecting = false

    /// How connections are noticed that die without a word, and left (ParallelSilence.swift); `nil` for as curl, which waits.
    package var silence: SilenceWatch.Limits?

    /// Whether it matters since when a connection is idle.
    var countsIdleTime: Bool { maximumIdleCount != nil || maximumIdleAge > 0 }

    public init() {}
}

/// One of a ``ParallelClient``'s transfers: what's asked for, where the answer goes, and how far it is.
public final class ParallelTransfer {
    public let url: HTTPURL
    /// (Changed before another try (``ParallelVerdict/again(after:)``), they're that one's.)
    public var options: TransferOptions
    public let handler: any ParallelHandler
    /// Since when its time counts, if that's before its start.
    private let askedFor: UInt64?
    /// What happened, up to date at any time.
    public internal(set) var info = TransferInfo()

    // MARK: The client's

    var course: TransferCourse
    var reader = ResponseReader()
    var target: HandlerReference
    /// Whether its course is as it was made.
    private var isFresh = true
    /// Its place among those under way.
    var index = -1
    /// Taken away when it leaves, or the connection does.
    var connection: ParallelConnection? { didSet { if connection != nil { hasHadConnection = true } } }
    /// The connection that's being made for it, and for this try: an earlier one's comes too late.
    var job: ConnectionMaker.Job?
    var stream = HTTP2StreamID.connection
    /// Over HTTP/3.
    var quicStream: QUICStreamID?
    /// Whether it has its connection's first stream, or none.
    var isFirstStream: Bool { quicStream.map { $0.rawValue == 0 } ?? (stream.rawValue <= 1) }
    /// All of the stream's bytes have come, read or not.
    var isStreamFinished = false
    /// The request had a body, which the server must have, or not want.
    var sendsBody = false
    /// The server wants no more of the body, and why.
    var stopCode: HTTP3ErrorCode?
    /// What its connection had carried before it.
    var use = Client.ConnectionUse.new
    /// Whether the request at hand has had its chance to go along with a handshake: whatever became of it, another try waits.
    private var hasHadConnection = false
    /// Whether it may.
    var maySendEarly: Bool { course.options.sendsEarlyData && !hasHadConnection && Client.isSafe(course.options.request, course.writer.kind) }
    /// Whether its connection was in doubt with it.
    var wasDoubted = false
    /// How often the request at hand was made again.
    var resends = 0
    /// As ``Client/retryDeadline``.
    var retryDeadline = Deadline.none
    var consumedStream = false
    /// The request's body, until it's all in the connection's hands.
    var body: OutgoingBody?
    var sending = Sending.done
    /// The server wants no more of the body.
    var isBodyUnwanted = false
    /// 417 came before the body was out: the same again without `Expect`.
    var isRefused = false
    /// It was given bytes, or fields, that it must be done with before the receive buffer is used again.
    var isTouched = false
    /// What holds the request to its speed, when there's something to.
    var pacing: Pacing?
    /// Whether it may have to wait for its ``pacing``: one that's only not to be too slow is like any other.
    var isPaced: Bool { pacing.map(\.options.holdsBack) ?? false }
    /// Until when it does nothing, having been too fast.
    var resumeTime: UInt64?
    /// Whether its connection was read from before that.
    var wasReading = false
    var outcome: Outcome?
    /// Nobody wants it any more: nothing follows its request.
    var isCancelled = false
    /// Its handler wants nothing more for now.
    package internal(set) var isHeldBack = false
    /// Since when, for its ``pacing``.
    var heldSince: UInt64 = 0
    /// Over HTTP/2: how much it was given that its server hasn't been told of (``HTTP2State/holdsWindows``).
    var untoldByteCount = 0

    /// How a request over HTTP/1.1 goes out, when that takes more than one call.
    enum Sending {
        case done
        /// The head, which asks whether to go on.
        case head
        /// The server's answer to that, until a time.
        case awaitingContinue(UInt64)
        case body
        /// Sending failed; the server may have said why.
        case failed(SocketFailure)
    }

    /// How the request at hand ended.
    enum Outcome {
        case complete
        /// 417: the same again without `Expect`.
        case refusedExpectation
        case failed(Client.ExchangeFailure)
    }

    /// - Parameter time: Since when its time counts, if that's before it starts: others may come first.
    public init(_ url: HTTPURL, _ options: TransferOptions, handler: any ParallelHandler, since time: UInt64? = nil) {
        self.url = url
        askedFor = time
        self.options = options
        self.handler = handler
        target = HandlerReference(handler: handler)
        course = TransferCourse(url, options)
    }

    /// Before the first try, and each other one.
    func start() throws(TransferError) {
        let askedFor = isFresh ? askedFor : nil
        if !isFresh {
            let retries = info.retryCount
            info = TransferInfo()
            info.retryCount = retries
            course = TransferCourse(url, options, supplied: course.writer.supplied)
            try course.writer.checkBodyIsWhole(consumedStream: false)
        }
        isFresh = false
        try course.begin(&info, since: askedFor)
        beginHop()
    }

    func beginHop() {
        course.beginHop(&info)
        pacing = course.options.pacing.isActive ? Pacing(course.options.pacing, started: info.requestStarted) : nil
        resumeTime = nil
        course.writer.omitsExpect = false
        consumedStream = false
        resends = 0
        retryDeadline = .none
        hasHadConnection = false
    }

    /// Before the request at hand is made again: its time starts over.
    func restartPacing() {
        resumeTime = nil
        if pacing != nil { pacing = Pacing(course.options.pacing, started: now()) }
    }

    /// Has its server wait: its handler has enough. For the handler itself, of a head that isn't followed or of a body's bytes, or for anyone on the client's thread;
    /// ``ParallelClient/goOn(with:)`` ends it, or the response's end. The request goes on, and so does its time limit. What's at hand still comes: the rest of a
    /// receive over HTTP/1.1, and over HTTP/2 a window (`bodyWindow`, without which nothing stops there).
    package func holdBack() {
        if pacing != nil, !isHeldBack { heldSince = now() }
        isHeldBack = true
    }

    /// Whether its HTTP/2 stream has nothing left to do.
    var isStreamComplete: Bool { reader.isOver(isBodyWanted: body != nil && !isBodyUnwanted) }

    /// Before its request goes on a QUIC stream.
    func beginStream(sendsBody: Bool) {
        (self.sendsBody, quicStream, isStreamFinished, stopCode) = (sendsBody, nil, false, nil)
    }

    /// Lets go of the body, having noted what it took from its source.
    func dropBody() {
        guard let body else { return }
        consumedStream = body.upload.consumedStream
        body.transfer = nil
        body.watch?.forget(body)
        body.upload.supplied?.didStop(answeredWith: reader.finalStatus, course.options, authenticates: course.writer.authentication != nil)
        self.body = nil
    }
}

/// The handler as the reader wants it: a structure, for which the reader's functions are compiled.
struct HandlerReference: ResponseHandler, TransferObserver {
    var handler: any ParallelHandler

    mutating func receiveField(_ field: HTTPFieldView) { handler.receiveField(field) }
    mutating func receiveHead(_ head: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition { try handler.receiveHead(head, bytes: bytes) }
    mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) { try handler.receiveBody(bytes) }
    mutating func receiveTrailer(_ field: HTTPFieldView) throws(TransferError) { try handler.receiveTrailer(field) }
    mutating func flush() throws(TransferError) { try handler.flush() }
    mutating func willConnect(to host: RawSpan, port: UInt16) { handler.willConnect(to: host, port: port) }
    mutating func didConnect(_ info: TransferInfo, isReused: Bool) { handler.didConnect(info, isReused: isReused) }
    mutating func didOpenTunnel(_ head: RawSpan) { handler.didOpenTunnel(head) }
    mutating func didSecure(_ summary: String) { handler.didSecure(summary) }
    mutating func didReceiveCertificates(_ certificates: ServerCertificates) { handler.didReceiveCertificates(certificates) }
    mutating func willSend(_ head: RawSpan) { handler.willSend(head) }
    mutating func didSend(_ info: TransferInfo) { handler.didSend(info) }
    mutating func willFollow(_ url: borrowing HTTPURL) { handler.willFollow(url) }
    mutating func didFinish(_ info: TransferInfo, keepsConnection: Bool) { handler.didFinish(info, keepsConnection: keepsConnection) }
}

/// The bodies of a ``ParallelClient`` whose source is waited for: a descriptor, or -1 for a ``BodySource``, which wakes the client itself.
final class WatchedBodies {
    private var bodies: [(descriptor: Int32, body: OutgoingBody)] = []

    func add(_ body: OutgoingBody, _ descriptor: Int32) {
        body.watch = self
        bodies.append((descriptor, body))
    }

    func forget(_ body: OutgoingBody) {
        body.watch = nil
        bodies.removeAll { $0.body === body }
    }

    /// Gives those that something has come for, and doesn't wait for them any more.
    func take(where isReady: (Int32, OutgoingBody) -> Bool) -> [OutgoingBody] {
        let ready = bodies.filter { isReady($0.descriptor, $0.body) }.map(\.body)
        for body in ready { forget(body) }
        return ready
    }
}

/// A request's body on its way out.
final class OutgoingBody {
    var upload: Upload
    /// Whose it is; `nil` once that's over, when what's left of a frame is all that goes out.
    ///
    /// (Each has the other until ``ParallelTransfer/dropBody()``, which every end of a request comes by. A weak reference cost a small upload 2% of its instructions.)
    var transfer: ParallelTransfer?
    /// The body's next bytes, which frames are sent from (over HTTP/2).
    var window = UploadWindow()
    /// How many of them are in frames already.
    var framedByteCount = 0
    /// Body bytes that went before it was made.
    var sentBefore = 0
    /// The body's end is in `window`, or has been framed.
    var isRead = false, isFramed = false
    /// Its source has something, or has ended.
    var isSourceReady = false
    /// Among whose it's waited for, if it is.
    var watch: WatchedBodies?
    var isSourceWatched: Bool { watch != nil }

    /// Whether there's more of it to be read at once.
    var mayGoOn: Bool { window.isEmpty && !isRead && !isSourceWatched && transfer.map { $0.resumeTime == nil && $0.outcome == nil } ?? false }

    init(head: RawSpan, _ body: RequestBody, isChunked: Bool, _ transfer: ParallelTransfer, observer: any SentBodyObserver?) {
        // (Until it's open there's a request's head to send.)
        let webSocket = transfer.course.writer.webSocket.flatMap { $0.isOpen ? $0 : nil }
        upload = Upload(head: head, body: body, isChunked: isChunked, isHeadSecret: transfer.course.writer.hasCredentials,
                        supplied: transfer.course.writer.supplied, webSocket: webSocket, observer: observer)
        self.transfer = transfer
    }
}

/// One of a ``ParallelClient``'s connections: with one request at a time, or, over HTTP/2 and HTTP/3, a stream for each.
final class ParallelConnection {
    let connection: Connection
    var isReadingWatched = false, isWritingWatched = false
    /// It can send more when a proxy's window opens, whatever room the socket has.
    var awaitsWindow = false
    /// Requests made on it.
    var servedCount = 0
    /// Whether one of them has its whole response.
    var hasAnswered = false
    /// Closed, or about to be: nothing goes on it any more.
    var isLost = false
    /// It may have died without a word: no new request goes on it (``ParallelClient/lookAtSilence(_:)``).
    var isInDoubt: Bool { silence?.isInDoubt == true }
    /// What says so, once something was awaited on it; and whether something has come since it was last looked at.
    var silence: SilenceWatch?, hasHeard = false
    /// Its handshake waits for a request, or a helper sees to both: nothing else touches it.
    var isSecuring: Bool
    /// It has something to send at the end of the turn.
    var isWaitingToSend = false
    /// Its transfer is held to a speed, and was too fast.
    var isPaused = false
    /// When its last request was over, where that's asked for (``ParallelLimits/countsIdleTime``).
    var idleSince: UInt64 = 0
    /// Receives in a row that brought nothing of use.
    var fruitlessCount = 0

    /// The request on it, without streams.
    var transfer: ParallelTransfer?

    // MARK: Streams

    /// The transfers with a stream each: where its number says, or, if another is there, in `others`.
    private var slots: [ParallelTransfer?] = []
    private var others: [ParallelTransfer] = []
    private(set) var streamCount = 0
    /// Bodies with something still to be framed, in the order of their turns.
    var bodies: [OutgoingBody] = []
    /// The one frames are being sent from: one that's begun must be finished, or the connection is lost, whatever became of its transfer.
    var framedBody: OutgoingBody?
    /// Transfers whose request is all framed, to be told so once it's sent.
    var unsaid: [ParallelTransfer] = []

    // MARK: Over QUIC

    /// When it must be seen to, whatever comes: 0 for at once.
    var wakeTime = UInt64.max
    /// How many bytes must have come for the loop to be told of them, and whether that many are being waited for: not longer than ``burstTime``.
    /// (Over TLS too, but not on a socket that others have.)
    var lowWaterMark = 1, burstTime = UInt64.max
    /// How many bytes of small responses are worth waiting for, and whether it's those that are being waited for.
    var responseBatching = ReceiveBatching(smallest: 64, largest: 16 << 10, longestWait: 200_000)
    var isBatchingResponses = false
    /// The loop's last turn in which such a wait, or one for a large body, ended with all of it there.
    var answeredTurn = 0
    /// Receives until responses are waited for again, and how many that is after the next wait that expires: twice as many each time, and half after some that
    /// didn't. (From a server that's a millisecond away, responses come in clumps: their rate says that more is on its way, and it isn't.)
    private var unbatchedCount = 0, nextUnbatchedCount = 1, fullWaitCount = 0
    /// Its streams that are over, and what it had received when they were first counted.
    var finishedCount = 0, uncountedByteCount = -1
    /// Transfers that wait for the server to allow another stream.
    var waiting: [ParallelTransfer] = []
    /// Until when they do, once nothing else is on the connection.
    var allowanceTime = UInt64.max
    /// Whether a silent server is to be asked if it's still there.
    var isAwaited: Bool { !isIdle || !waiting.isEmpty }
    /// Those with a response, and a body the server hasn't all of yet.
    var undelivered: [ParallelTransfer] = []
    /// Streams that can go on, and those to be given up, once the bytes at hand are used.
    var unblocked: [QUICStreamID] = [], refused: [(stream: QUICStreamID, code: HTTP3ErrorCode)] = []

    init(_ connection: Connection) {
        self.connection = connection
        isSecuring = connection.isDeferred
        guard connection.isMultiplexed else { return }
        slots = Array(repeating: nil, count: Self.slotCount)
        guard connection.http2 != nil else { return }
        // (Requests leave at once, whatever hasn't been acknowledged.)
        connection.prepareToUpload(of: 0)
    }

    /// curl's limit on streams, below which the server's own holds.
    static let maximumStreamCount = 100
    private static let slotCount = 256

    private static func slot(_ stream: HTTP2StreamID) -> Int { Int(stream.rawValue &>> 1) & (slotCount &- 1) }
    private static func slot(_ stream: QUICStreamID) -> Int { Int(truncatingIfNeeded: stream.rawValue &>> 2) & (slotCount &- 1) }
    private static func slot(_ transfer: ParallelTransfer) -> Int { transfer.quicStream.map(slot) ?? slot(transfer.stream) }

    /// Whether another request can go on it now.
    var hasRoom: Bool {
        guard !isLost, !isSecuring, !isInDoubt else { return false }
        if let http3 = connection.http3 { return streamCount < Self.maximumStreamCount && !http3.connection.isClosingOrFailed && http3.session.quic.availableStreamCount() > 0 }
        guard let http2 = connection.http2 else { return transfer == nil }
        return !isTaken && streamCount < Self.maximumStreamCount && http2.connection.canOpenStream
    }

    /// Whether it would have room if its server allowed another stream, which it does as others end: it's to say when.
    var awaitsStreams: Bool {
        guard !isLost, !isSecuring, !isInDoubt, let http3 = connection.http3, http3.session.quic.isEstablished, !http3.connection.isClosingOrFailed else { return false }
        return streamCount < Self.maximumStreamCount && http3.session.quic.openStream() == nil
    }

    /// Its transfer is one that shares it with no other.
    private var isTaken = false

    var isIdle: Bool { transfer == nil && streamCount == 0 }

    /// After a wait for ``lowWaterMark`` bytes.
    func didWait(wasFull: Bool) {
        guard isBatchingResponses else {
            connection.tls?.batching.didWait(for: lowWaterMark, wasFull: wasFull)
            return
        }
        responseBatching.didWait(for: lowWaterMark, wasFull: wasFull)
        fullWaitCount = wasFull ? fullWaitCount &+ 1 : 0
        if !wasFull {
            unbatchedCount = nextUnbatchedCount
            nextUnbatchedCount = Swift.min(nextUnbatchedCount &* 2, 256)
        } else if fullWaitCount == 16 {
            fullWaitCount = 0
            nextUnbatchedCount = Swift.max(nextUnbatchedCount / 2, 1)
        }
    }

    /// How many bytes of small responses to wait for, after a receive; 1 for any.
    ///
    /// - Parameter received: What the connection has received, ever.
    func responseMark(received: Int, now: UInt64) -> Int {
        guard uncountedByteCount >= 0 else {
            (uncountedByteCount, finishedCount) = (received, 0)
            return 1
        }
        // Half of what's asked for, by what a response took until now: nobody waits for the last of them.
        let mean = (received &- uncountedByteCount) / Swift.max(finishedCount, 1)
        if finishedCount >= 256 {
            // The last few hundred count most.
            finishedCount /= 2
            uncountedByteCount = received &- mean &* finishedCount
        }
        let mark = responseBatching.mark(expecting: mean &* streamCount / 2, total: received, now: now)
        guard unbatchedCount == 0 else {
            unbatchedCount &-= 1
            return 1
        }
        return mark
    }

    func add(_ transfer: ParallelTransfer) {
        let slot = Self.slot(transfer)
        if slots[slot] == nil { slots[slot] = transfer } else { others.append(transfer) }
        streamCount &+= 1
        // (Over QUIC a stream can be left alone by itself.)
        isTaken = transfer.course.isAlone && connection.http3 == nil
    }

    func remove(_ transfer: ParallelTransfer) {
        (isTaken, isPaused) = (false, false)
        if self.transfer === transfer { self.transfer = nil }
        guard connection.isMultiplexed else { return }
        finishedCount &+= 1
        let slot = Self.slot(transfer)
        if slots[slot] === transfer {
            slots[slot] = nil
            streamCount &-= 1
            // (What comes after a pause may be of another size.)
            if streamCount == 0 { uncountedByteCount = -1 }
        } else if let index = others.firstIndex(where: { $0 === transfer }) {
            others.remove(at: index)
            streamCount &-= 1
        }
        if let body = transfer.body { bodies.removeAll { $0 === body } }
    }

    func transfer(on stream: HTTP2StreamID) -> ParallelTransfer? {
        if let found = slots[Self.slot(stream)], found.stream == stream { return found }
        return others.isEmpty ? nil : others.first { $0.stream == stream }
    }

    func transfer(on stream: QUICStreamID) -> ParallelTransfer? {
        if let found = slots[Self.slot(stream)], found.quicStream == stream { return found }
        return others.isEmpty ? nil : others.first { $0.quicStream == stream }
    }

    /// Whether anybody on it isn't held back: nearly always the first who's looked at. (Asked for every request that waits for a stream, so not of ``transfers``.)
    var hasOneNotHeldBack: Bool {
        if let transfer { return !transfer.isHeldBack }
        for slot in slots { if let slot, !slot.isHeldBack { return true } }
        return others.contains { !$0.isHeldBack }
    }

    /// Everyone on it, in the order of their streams: an array for each look.
    var transfers: [ParallelTransfer] {
        (transfer.map { [$0] } ?? slots.compactMap(\.self) + others).sorted { ($0.quicStream?.rawValue ?? 0, $0.stream.rawValue) < ($1.quicStream?.rawValue ?? 0, $1.stream.rawValue) }
    }
}
