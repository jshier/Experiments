public import Bytes
internal import HTTP1
internal import HTTPBytes
internal import HTTPPayload

/// An HTTP/1 response read from the bytes that have arrived, in any pieces: heads (interim ones too), then the body in
/// whichever way it's framed. No I/O: whoever drives it receives into the buffer and calls ``process(_:handler:info:)``.
///
/// Nothing is copied on the way: the head is parsed, and the body handed on, where `recv` put them.
public struct ResponseReader: ~Copyable {
    /// (Kilobytes, asked at every step.)
    private let staysInPlace = StaysInPlace()

    public enum Phase {
        case head
        case length(Int)
        case untilClose
        case chunked
        /// Until the stream it comes on ends (HTTP/2, HTTP/3).
        case streamed
        case done
    }

    public struct Codings: OptionSet, Sendable {
        public var rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        /// `--compressed`: `Content-Encoding`.
        public static let content = Codings(rawValue: 1)
        /// `--tr-encoding`: what's coded for the way only (`Transfer-Encoding: gzip, chunked`).
        public static let transfer = Codings(rawValue: 2)
    }

    /// What the request and the options say about the response.
    public struct Expectations: Sendable {
        public var isHead = false
        /// `-L`: a redirect with a `Location` is followed, its body dropped.
        public var followsRedirects = false
        /// What's decompressed. (One value to look at: nearly always there's nothing.)
        public var decodes: Codings = []
        /// `--raw`: chunked framing is handed on too.
        public var keepsFraming = false
        /// `--ignore-content-length`.
        public var ignoresLength = false
        /// `--http0.9`: an answer without a head is all body.
        var acceptsHeadless = false
        /// The connection has answered before, with a head: every answer has one.
        var isReused = false
        /// ``ResponseReader/strictHosts`` learns from `Strict-Transport-Security`.
        var learnsStrictHosts = false
        /// ``ResponseReader/alternatives`` learns from `Alt-Svc`, for those who ask in this version.
        var learnsAlternatives = false, version = AlternativeServices.Version.http1
        /// `--max-filesize`, or `.max`.
        public var maximumBodyByteCount = Int.max
        /// The request has `Expect: 100-continue`: a 417's body isn't shown, as the request is made again without it.
        public var dropsRefusedExpectation = false
        /// The request went as early data: a 425 is for it to be made again (``ResponseReader/isTooEarly``).
        public var dropsTooEarly = false
        /// The request is a `CONNECT`: a 2xx answer has no body, and what follows its head is the tunnel.
        public var isTunnel = false
        /// Whether there's a jar for `Set-Cookie`.
        public var keepsCookies = false
        /// `-w`: whether ``TransferInfo``'s content type and header lines are wanted.
        public var keepsDetails = false
        /// Whether a head that comes as fields is written out as text.
        public var keepsHeadText = true
        /// Someone's asking: ``ResponseReader/authentication`` gets the challenges, and says whether the request is made again for them. (A flag:
        /// a reference here is counted for every response.)
        var authenticates = false
        /// The request is of a kind with a body.
        var sendsBody = false

        public init() {}
    }

    /// Who's asking, for ``Expectations/authenticates``.
    var authentication: Authentication?
    /// Who learns, for ``Expectations/learnsStrictHosts`` and ``Expectations/learnsAlternatives``, and the host that's asked.
    var strictHosts: StrictHosts?, alternatives: AlternativeServices?, strictHost: [UInt8] = [], port: UInt16 = 0

    /// curl's limit on a response's heads.
    static let maximumHeadByteCount = 300 << 10

    public internal(set) var phase = Phase.head
    private var parser: HTTP1ResponseParser
    private var framing = HTTP1Framing()
    private var chunks = HTTP1ChunkedDecoder(allowsBareLineFeed: true)
    /// The head of a response that came as events, written out.
    var headText: [UInt8] = []
    /// How long that is, or would be.
    var headTextByteCount = 0
    var statusLine = (version: HTTPVersion.http1_1, status: HTTPStatus.ok)
    /// The head being read has got as far as its first line's end.
    private var hasStatusLine = false
    private var fieldCount = 0
    /// Bytes of this request's heads so far.
    private var headsByteCount = 0
    /// Body bytes given to the handler, decoded if they had to be.
    private var deliveredByteCount = 0
    private var disposition = BodyDisposition.deliver
    /// Undoes the content coding (`--compressed`), kept from one response to the next.
    private var decoder: ContentDecoder?
    private var isDecoding = false
    private var decoded = ByteBuffer(capacity: 0)
    public var expectations = Expectations()

    /// The last head's `Location`, or empty; its first, should there be several alike.
    public private(set) var location: [UInt8] = []
    private var contentEncoding: [UInt8] = []
    private var transferEncoding: [UInt8] = []
    /// The head being read has been put right once.
    private var isRepaired = false
    /// The final head's `Set-Cookie` values.
    public private(set) var cookies: [[UInt8]] = []
    /// A 100 (Continue) came.
    public private(set) var continues = false
    /// The final status, once its head has been read: 0 before.
    public private(set) var finalStatus = 0
    /// Whether the server wants the request, which went as early data, again after the handshake.
    public var isTooEarly: Bool { finalStatus == 425 && expectations.dropsTooEarly }
    /// Whether the connection can take another request after this response.
    public var isPersistent: Bool { allowsReuse && !isAbandoned && !hasUnusableLength }
    private var allowsReuse = false
    private var isAbandoned = false
    /// A `Content-Length` too large to be one.
    private var hasUnusableLength = false
    /// What has come so far could be the start of an HTTP/1 response.
    private var isHTTP = true
    /// The fields that come are trailers (a response that comes as events).
    var isReadingTrailers = false
    /// Whether any byte of a response has been seen.
    public private(set) var hasBegun = false

    public init() {
        var options = HTTP1ParserOptions()
        options.maximumHeadByteCount = Self.maximumHeadByteCount
        options.maximumFieldCount = 5000 // curl's
        // As curl: real servers end lines with a bare LF, and nothing here forwards a message to a parser that would
        // see its end elsewhere.
        options.allowsBareLineFeed = true
        // An empty line first is no status line to curl either.
        options.skipsLeadingEmptyLines = false
        parser = HTTP1ResponseParser(options: options)
    }

    public var isDone: Bool { if case .done = phase { true } else { false } }

    /// Whether a request on a stream is over. A success that comes before all of the body is out doesn't mean that the rest isn't wanted, unless the server
    /// says so (RFC 9113 §8.1, RFC 9114 §4.1); an error does.
    ///
    /// - Parameter isBodyWanted: Whether some of the request's body isn't out, or not delivered, and the server hasn't said that it can do without.
    func isOver(isBodyWanted: Bool) -> Bool { isDone && (finalStatus >= 300 || !isBodyWanted) }

    /// Starts the next response.
    public mutating func reset(_ expectations: Expectations) {
        self.expectations = expectations
        phase = .head
        resetHead()
        // What a response that failed midway left decoded isn't this one's.
        decoded.removeAll()
        headsByteCount = 0
        isReadingTrailers = false
        deliveredByteCount = 0
        disposition = .deliver
        isDecoding = false
        continues = false
        finalStatus = 0
        allowsReuse = false
        isAbandoned = false
        hasBegun = false
        isHTTP = true
        hasUnusableLength = false
    }

    mutating func resetHead() {
        hasStatusLine = false
        isRepaired = false
        transferEncoding.removeAll(keepingCapacity: true)
        parser.reset()
        framing = HTTP1Framing()
        fieldCount = 0
        location.removeAll(keepingCapacity: true)
        contentEncoding.removeAll(keepingCapacity: true)
        cookies.removeAll(keepingCapacity: true)
    }

    /// Uses what it can of `buffer`'s unread bytes; what's left is the start of something that hasn't all arrived.
    ///
    /// What the handler was given is flushed before this returns or throws: the caller may then receive into the buffer again.
    public mutating func process(_ buffer: inout ByteBuffer, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        do {
            try processAvailable(&buffer, handler: &handler, info: &info)
        } catch {
            // What came before the failure is part of the response; the failure is what's reported.
            try? handler.flush()
            throw error
        }
        try handler.flush()
        // A head that fills the buffer needs a larger one (the parser has its own limit). Moving it is safe now: nothing refers
        // to it.
        if case .head = phase, buffer.isFull { buffer.reserveCapacity(buffer.capacity &* 2) }
    }

    /// Goes through the bytes there are. Those consumed stay where they are until the caller receives again.
    private mutating func processAvailable(_ buffer: inout ByteBuffer, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        if !hasBegun, !buffer.isEmpty {
            let count = Swift.min(buffer.unreadByteCount, 5)
            isHTTP = buffer.unread.extracting(first: count).bytesEqual(("HTTP/" as StaticString).bytes.extracting(first: count))
            begin(&info)
        }
        while true {
            switch phase {
            case .head where !isHTTP && (expectations.isReused || expectations.acceptsHeadless):
                guard !expectations.isReused else { throw TransferError(.weirdServerReply, "Invalid status line") }
                // (Only a head could have answered that.)
                guard !expectations.isHead else { throw TransferError(.gotNothing, "Empty reply from server") }
                info.expectedDownload = -1
                phase = .untilClose
            case .head:
                switch try readHead(buffer.unread, handler: &handler, info: &info) {
                case let .end(byteCount): buffer.consume(byteCount)
                case .needsMore: return
                case let .needsRepair(byteCount):
                    // What's shown is what was sent.
                    headText.removeAll(keepingCapacity: true)
                    headText.append(copying: buffer.unread.extracting(first: byteCount))
                    buffer.withMutableUnread { Self.repairHead(&$0, byteCount) }
                    // From its start: what was read of it is read again.
                    resetHead()
                    isRepaired = true
                }
            case let .length(remaining):
                let count = Swift.min(remaining, buffer.unreadByteCount)
                guard count > 0 else { return }
                try deliver(buffer.unread.extracting(0..<count), handler: &handler, info: &info)
                phase = count == remaining ? .done : .length(remaining &- count)
                if count == remaining { try finishBody(handler: &handler) }
                buffer.consume(count)
            case .untilClose:
                guard !buffer.isEmpty else { return }
                try deliver(buffer.unread, handler: &handler, info: &info)
                buffer.removeAll()
            case .chunked:
                let byteCount = try readChunks(buffer.unread, handler: &handler, info: &info)
                buffer.consume(byteCount)
                return
            case .streamed, .done: return
            }
        }
    }

    mutating func begin(_ info: inout TransferInfo) {
        hasBegun = true
        info.firstByte = now()
    }

    // MARK: The head

    private enum HeadProgress {
        /// The head ended, this long.
        case end(Int)
        case needsMore
        /// All of the head is there, this long, and it's written in a way that must be put right first (`repairHead`).
        case needsRepair(Int)
    }

    private mutating func readHead(_ bytes: RawSpan, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) -> HeadProgress {
        // After an interim head comes another, whatever its bytes were cut into.
        if headsByteCount > 0, !hasStatusLine {
            let prefix = ("HTTP/" as StaticString).bytes, count = Swift.min(bytes.byteCount, prefix.byteCount)
            guard bytes.extracting(first: count).bytesEqual(prefix.extracting(first: count)) else {
                throw TransferError(.weirdServerReply, "Invalid status line")
            }
        }
        while true {
            let event: HTTP1ResponseEvent
            do { event = try parser.next(in: bytes) } catch {
                // Folded fields, blanks before a colon, and bytes that belong in no field: servers send them, and a client that
                // shows or keeps a response reads on (RFC 9112 §5.2 has it replace a fold with spaces). That takes the whole head.
                // (Not a NUL or a lone carriage return, which curl refuses too.)
                guard error == .obsoleteLineFolding || error == .invalidFieldName || error == .invalidFieldValue, !isRepaired,
                      !Self.isBeyondRepair(bytes) else { throw Self.headError(error, bytes) }
                guard let end = Self.headEnd(bytes) else {
                    guard bytes.byteCount < Self.maximumHeadByteCount else { throw Self.headError(.headTooLarge, bytes) }
                    return .needsMore
                }
                return .needsRepair(end)
            }
            switch event {
            case let .statusLine(line):
                statusLine = (line.version, line.status)
                hasStatusLine = true
            case let .field(field):
                try receive(field, handler: &handler, info: &info)
            case let .end(byteCount):
                if isRepaired {
                    // (Copied to where it stays until the handler has written it.)
                    var text: [UInt8] = []
                    swap(&text, &headText)
                    defer { swap(&text, &headText) }
                    try endHead(text.span.bytes, handler: &handler, info: &info)
                    try handler.flush()
                } else {
                    try endHead(bytes.extracting(0..<byteCount), handler: &handler, info: &info)
                }
                return .end(byteCount)
            case .needsMore: return .needsMore
            }
        }
    }

    /// Where a head ends: after its empty line.
    private static func headEnd(_ bytes: RawSpan) -> Int? {
        var position = 0
        while let newline = bytes.firstByteOffset(where: { $0.matching(0x0A) }, from: position) {
            position = newline &+ 1
            if position < bytes.byteCount, bytes.byte(at: position) == 0x0A { return position &+ 1 }
            if position &+ 1 < bytes.byteCount, bytes.byte(at: position) == 0x0D, bytes.byte(at: position &+ 1) == 0x0A { return position &+ 2 }
        }
        return nil
    }

    /// A NUL, or a carriage return within a line: curl refuses both, and what reads either as a line's end sees another head.
    private static func isBeyondRepair(_ bytes: RawSpan) -> Bool {
        let head = bytes.extracting(first: headEnd(bytes) ?? bytes.byteCount)
        if head.containsByte(where: { $0.matching(0) }) { return true }
        var position = 0
        while let found = head.firstByteOffset(where: { $0.matching(0x0D) }, from: position) {
            position = found &+ 1
            guard position < head.byteCount else { return false }
            if head.byte(at: position) != 0x0A { return true }
        }
        return false
    }

    /// Puts a head right in place, its length unchanged: a line end that a line starting with a blank follows becomes spaces;
    /// blanks between a name and its colon move after the colon; a byte no name has becomes an `x`, which makes it the name of
    /// nothing known; and a control character in a value a space.
    static func repairHead(_ bytes: inout MutableRawSpan, _ count: Int) {
        var line = 0, isFirst = true
        while line < count {
            var end = line
            while end < count, bytes.bytes.byte(at: end) != 0x0A { end &+= 1 }
            // Folds: this line goes on in the next.
            while !isFirst, end &+ 1 < count, bytes.bytes.byte(at: end &+ 1) == 0x20 || bytes.bytes.byte(at: end &+ 1) == 0x09 {
                bytes.storeBytes(of: 0x20 as UInt8, toByteOffset: end, as: UInt8.self)
                if end > line, bytes.bytes.byte(at: end &- 1) == 0x0D { bytes.storeBytes(of: 0x20 as UInt8, toByteOffset: end &- 1, as: UInt8.self) }
                while end < count, bytes.bytes.byte(at: end) != 0x0A { end &+= 1 }
            }
            if !isFirst {
                var colon = line
                while colon < end, bytes.bytes.byte(at: colon) != 0x3A { colon &+= 1 }
                var name = colon
                while name > line, bytes.bytes.byte(at: name &- 1) == 0x20 || bytes.bytes.byte(at: name &- 1) == 0x09 { name &-= 1 }
                if colon < end, name < colon, name > line {
                    bytes.storeBytes(of: 0x3A as UInt8, toByteOffset: name, as: UInt8.self)
                    bytes.storeBytes(of: 0x20 as UInt8, toByteOffset: colon, as: UInt8.self)
                }
                for offset in line..<name where colon < end && !HTTPCharacters.token.contains(bytes.bytes.byte(at: offset)) {
                    bytes.storeBytes(of: UInt8(ascii: "x"), toByteOffset: offset, as: UInt8.self)
                }
                for offset in colon..<end {
                    let byte = bytes.bytes.byte(at: offset)
                    // (A carriage return ends the line, if a line feed follows; alone it's refused.)
                    guard byte < 0x20 || byte == 0x7F, byte != 0x09, byte != 0x0D else { continue }
                    bytes.storeBytes(of: 0x20 as UInt8, toByteOffset: offset, as: UInt8.self)
                }
            }
            isFirst = false
            line = end &+ 1
        }
    }

    mutating func receive(_ field: HTTPFieldView, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        fieldCount &+= 1
        try observe(field, info: &info)
        handler.receiveField(field)
    }

    private mutating func observe(_ field: HTTPFieldView, info: inout TransferInfo) throws(TransferError) {
        // curl's limit on a line.
        guard field.name.byteCount &+ field.value.byteCount < 100 << 10 else { throw TransferError(.tooLarge, "A value or data field grew larger than allowed") }
        guard let name = field.knownName else { return }
        switch name {
        case .contentLength where expectations.ignoresLength: break
        case .contentLength:
            // More than 63 bits: no number to go by, so the body lasts until the connection ends (curl's reading). It isn't kept.
            if field.value.byteCount > 18, Self.isNumber(field.value), HTTPToken.decimal(field.value) == nil {
                expectations.ignoresLength = true
                framing.forgetContentLength()
                hasUnusableLength = true
                return
            }
            do { try framing.observe(field) } catch { throw TransferError(.weirdServerReply, "Invalid Content-Length: value") }
        case .transferEncoding, .connection:
            if name == .transferEncoding {
                if !transferEncoding.isEmpty { transferEncoding.append(UInt8(ascii: ",")) }
                transferEncoding.append(copying: field.value)
            }
            // Neither throws.
            try? framing.observe(field)
        case .location:
            if location.isEmpty {
                location.append(copying: field.value)
            } else if !location.span.bytes.bytesEqual(field.value) {
                throw TransferError(.weirdServerReply, "Multiple Location headers")
            }
        case .contentEncoding where field.value.equalsIgnoringASCIICase("none"): break // `identity`, to some servers.
        case .contentEncoding:
            // Several fields are one list (RFC 9110 §5.3).
            if !contentEncoding.isEmpty { contentEncoding.append(UInt8(ascii: ",")) }
            contentEncoding.append(copying: field.value)
        case .setCookie where expectations.keepsCookies: cookies.append([UInt8](copying: field.value))
        case .wwwAuthenticate where expectations.authenticates && statusLine.status.code == 401 && !expectations.isTunnel: authentication?.receiveChallenge(field.value, isProxy: false)
        case .proxyAuthenticate where expectations.authenticates && statusLine.status.code == 407: authentication?.receiveChallenge(field.value, isProxy: true)
        case .strictTransportSecurity where expectations.learnsStrictHosts && !expectations.isTunnel && statusLine.status.code >= 200:
            strictHosts?.receive(field.value, host: strictHost.span.bytes)
        case .altSvc where expectations.learnsAlternatives && !expectations.isTunnel && statusLine.status.code >= 200:
            alternatives?.receive(field.value, host: strictHost.span.bytes, port: port, version: expectations.version)
        case .contentType where expectations.keepsDetails:
            info.contentType.removeAll(keepingCapacity: true)
            info.contentType.append(copying: field.value)
        default: break
        }
    }

    private static func isNumber(_ bytes: RawSpan) -> Bool {
        for offset in 0..<bytes.byteCount where bytes.byte(at: offset) &- 0x30 > 9 { return false }
        return true
    }

    /// - Parameters:
    ///   - byteCount: The head's size, where `bytes` haven't been written out.
    ///   - isStreamed: The body ends with its stream, whatever the fields say.
    mutating func endHead(_ bytes: RawSpan, byteCount: Int? = nil, isStreamed: Bool = false, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        let (version, status) = statusLine
        info.status = status.code
        info.version = version
        info.headerCount = fieldCount
        let byteCount = byteCount ?? bytes.byteCount
        info.headerByteCount &+= byteCount
        if expectations.keepsDetails {
            info.headerLines.removeAll(keepingCapacity: true)
            info.headerLines.append(copying: bytes)
        }
        // One request's heads together (interim ones are endless otherwise), and a whole transfer's.
        headsByteCount &+= byteCount
        guard headsByteCount <= Self.maximumHeadByteCount, info.headerByteCount <= 20 &* Self.maximumHeadByteCount else {
            throw TransferError(.receiveError, "Too large response headers: \(headsByteCount) > \(Self.maximumHeadByteCount)")
        }
        var head = ResponseHead(version: version, status: status, contentLength: framing.contentLength)
        // An interim response (RFC 9110 §15.2): the final one follows. 101 is final (nothing here asks for an upgrade).
        if status.kind == .informational, status != .switchingProtocols {
            _ = try handler.receiveHead(head, bytes: bytes)
            if status == .continue { continues = true }
            resetHead()
            return
        }
        finalStatus = status.code
        let isEarly = isTooEarly, isRefused = isEarly || status.code == 417 && expectations.dropsRefusedExpectation
        head.isFollowed = expectations.followsRedirects && status.kind == .redirection && !location.isEmpty
        if expectations.authenticates, let authentication, authentication.judge(status: status.code, hasBody: expectations.sendsBody, isTunnel: expectations.isTunnel) { head.isFollowed = true }
        // (Asked for again after the handshake, whatever the handler makes of a 425.)
        if isEarly { head.isFollowed = true }
        let body: HTTP1BodyLength
        do {
            // 101 to a request that asked for nothing of the kind: whatever follows, until the end.
            body = isStreamed || status == .switchingProtocols ? .untilClose : try framing.clientResponseBody(status: status, requestMethod: expectations.isTunnel ? .connect : expectations.isHead ? .head : .get)
        } catch { body = try codedBody() }
        // (A stream's end leaves the connection to the others.)
        allowsReuse = isStreamed || framing.isPersistent(version: version, body: body)
        disposition = try handler.receiveHead(head, bytes: bytes)
        if head.isFollowed || isRefused { disposition = .discard }
        if case .stop = disposition {
            // The rest isn't wanted, nor the connection it would come on.
            info.expectedDownload = 0
            phase = .done
            allowsReuse = false
            return
        }
        switch body {
        case .none, .length(0):
            info.expectedDownload = 0
            phase = .done
        case let .length(count):
            info.expectedDownload = count
            if count > expectations.maximumBodyByteCount, case .deliver = disposition {
                throw TransferError(.fileSizeExceeded, "Maximum file size exceeded")
            }
            phase = .length(count)
        case .untilClose where isStreamed:
            info.expectedDownload = framing.contentLength ?? -1
            if let count = framing.contentLength, count > expectations.maximumBodyByteCount, case .deliver = disposition {
                throw TransferError(.fileSizeExceeded, "Maximum file size exceeded")
            }
            phase = .streamed
        case .untilClose:
            info.expectedDownload = -1
            phase = .untilClose
        case .chunked:
            info.expectedDownload = -1
            chunks = HTTP1ChunkedDecoder(allowsBareLineFeed: true)
            phase = .chunked
        }
        if !expectations.decodes.isEmpty, case .deliver = disposition, !isDone {
            if expectations.decodes.contains(.transfer) { addTransferCodings(isStreamed: isStreamed) }
            if !contentEncoding.isEmpty { try prepareDecoder() }
        }
    }

    /// The codings of the way go on top of the content's own, if those are to be decoded.
    @inline(never)
    private mutating func addTransferCodings(isStreamed: Bool) {
        var codings = expectations.decodes.contains(.content) ? contentEncoding : []
        defer { contentEncoding = codings }
        guard !isStreamed else { return }
        HTTPList.forEachElement(of: transferEncoding.span.bytes) {
            let name = HTTPToken.prefix($0, upTo: 0x3B)
            guard !name.equalsIgnoringASCIICase("chunked"), !name.equalsIgnoringASCIICase("identity") else { return }
            if !codings.isEmpty { codings.append(UInt8(ascii: ",")) }
            codings.append(copying: name)
        }
    }

    /// How a body is framed that's coded for the way: an error, unless that was asked for, or it's kept as it comes.
    @inline(never)
    private func codedBody() throws(TransferError) -> HTTP1BodyLength {
        guard expectations.decodes.contains(.transfer) || expectations.keepsFraming else { throw transferCodingError(.unsupportedTransferCoding) }
        do { return try framing.clientResponseBody(status: statusLine.status, requestMethod: .get, acceptsCodings: true) } catch { throw transferCodingError(error) }
    }

    private func transferCodingError(_ error: HTTP1Error) -> TransferError {
        if case .invalidTransferEncoding = error { return TransferError(.badContentEncoding, "Reject response due to 'chunked' not being the last Transfer-Encoding") }
        var isChunked = false, first: (name: String, isLate: Bool)?
        HTTPList.forEachElement(of: transferEncoding.span.bytes) {
            let name = HTTPToken.prefix($0, upTo: 0x3B)
            if name.equalsIgnoringASCIICase("chunked") { isChunked = true } else if first == nil, !name.equalsIgnoringASCIICase("identity") {
                first = (String(decoding: [UInt8](copying: name), as: UTF8.self), isChunked)
            }
        }
        let name = first?.name ?? ""
        return TransferError(.badContentEncoding, first?.isLate == true ? "A Transfer-Encoding (\(name)) was listed after chunked" : "Unsolicited Transfer-Encoding (\(name)) found")
    }

    /// The sentence curl has for a head it can't read.
    private static func headError(_ error: HTTP1Error, _ bytes: RawSpan) -> TransferError {
        switch error {
        case .invalidVersion:
            // Not HTTP/1 at all: what HTTP/0.9 would look like.
            bytes.byteCount > 5 && bytes.byte(at: 5) == UInt8(ascii: "2")
                ? TransferError(.weirdServerReply, "Version mismatch (from HTTP/1 to HTTP/2)")
                : bytes.byteCount >= 5 && bytes.extracting(0..<5).bytesEqual(("HTTP/" as StaticString).bytes)
                ? TransferError(.unsupportedProtocol, "Unsupported HTTP version in response")
                : TransferError(.unsupportedProtocol, "Received HTTP/0.9 when not allowed")
        case .unsupportedVersion:
            bytes.byteCount > 5 && bytes.byte(at: 5) == UInt8(ascii: "2")
                ? TransferError(.weirdServerReply, "Version mismatch (from HTTP/1 to HTTP/2)")
                : TransferError(.unsupportedProtocol, "Unsupported HTTP version in response")
        // Fewer than three digits.
        case .invalidStatus where bytes.byteCount > 12 && bytes.byte(at: 9) == 0x30: TransferError(.unsupportedProtocol, "Unsupported response code in HTTP response")
        case .invalidStatus: TransferError(.unsupportedProtocol, "Unsupported HTTP/1 subversion in response")
        case .headTooLarge: TransferError(.receiveError, "Too large response headers: \(bytes.byteCount) > \(maximumHeadByteCount)")
        case .tooManyFields: TransferError(.tooLarge, "Too many response headers, 5000 is max")
        case .invalidFieldName: TransferError(.weirdServerReply, "Header without colon")
        case .invalidFieldValue: TransferError(.weirdServerReply, "Control character found in header")
        case .invalidLineEnding: TransferError(.weirdServerReply, "Carriage return found in header")
        case .obsoleteLineFolding: TransferError(.weirdServerReply, "Folded header, which RFC 9112 forbids")
        default: TransferError(.weirdServerReply, "Weird server reply")
        }
    }

    // MARK: The body

    /// - Returns: How many of the bytes were used.
    private mutating func readChunks(_ bytes: RawSpan, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) -> Int {
        var position = 0
        // Every event's slice of `bytes` is alive until the buffer changes, after the loop: a handler can write a read's
        // chunks with one call.
        loop: while true {
            var used = 0
            let event: HTTP1ChunkEvent
            do { event = try chunks.next(in: bytes.extracting(droppingFirst: position), consumed: &used) } catch { throw Self.chunkError(error, bytes.extracting(droppingFirst: position)) }
            if expectations.keepsFraming, used > 0 {
                try deliver(bytes.extracting(position..<position &+ used), handler: &handler, info: &info)
            }
            position &+= used
            switch event {
            case let .data(data): if !expectations.keepsFraming { try deliver(data, handler: &handler, info: &info) }
            case let .trailer(field): try handler.receiveTrailer(field)
            case .end:
                phase = .done
                try finishBody(handler: &handler)
                break loop
            case .needsMore: break loop
            }
        }
        return position
    }

    private static func chunkError(_ error: HTTP1Error, _ bytes: RawSpan) -> TransferError {
        switch error {
        case .invalidChunkSize where bytes.byteCount > 0 && hexadecimalValue(bytes.byte(at: 0)) == nil:
            TransferError(.receiveError, "chunk hex-length char not a hex digit: 0x\(String(bytes.byte(at: 0), radix: 16))")
        case .invalidChunkSize, .chunkExtensionsTooLong: TransferError(.receiveError, "invalid chunk size in chunked-encoding")
        case .invalidChunkEnd: TransferError(.receiveError, "Malformed encoding found in chunked-encoding")
        default: TransferError(.receiveError, "Failed reading the chunked-encoded stream")
        }
    }

    private static func hexadecimalValue(_ byte: UInt8) -> UInt8? {
        if byte &- 0x30 < 10 { return byte &- 0x30 }
        return (byte | 0x20) &- 0x61 < 6 ? (byte | 0x20) &- 0x57 : nil
    }

    mutating func deliver(_ bytes: RawSpan, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        info.downloaded &+= bytes.byteCount
        guard case .deliver = disposition else { return }
        // As much as is allowed is given, then it fails.
        let excess = info.downloaded &- expectations.maximumBodyByteCount
        if excess > 0 {
            info.downloaded &-= excess
            let allowed = bytes.extracting(first: Swift.max(bytes.byteCount &- excess, 0))
            if isDecoding { try decode(allowed, handler: &handler) } else { try handler.receiveBody(allowed) }
            throw TransferError(.fileSizeExceeded, "Exceeded the maximum allowed file size (\(expectations.maximumBodyByteCount)) with \(info.downloaded) bytes")
        }
        if isDecoding { try decode(bytes, handler: &handler) } else { try handler.receiveBody(bytes) }
    }

    private mutating func prepareDecoder() throws(TransferError) {
        do {
            if decoder == nil {
                decoder = try ContentDecoder(contentEncoding.span.bytes)
            } else {
                try decoder!.decoder.reset(contentEncoding: contentEncoding.span.bytes)
            }
        } catch {
            throw TransferError(.badContentEncoding, "Unrecognized content encoding type")
        }
        decoded.reserveCapacity(256 << 10)
        isDecoding = true
    }

    private mutating func decode(_ bytes: RawSpan, handler: inout some ResponseHandler & ~Copyable) throws(TransferError) {
        var position = 0
        while true {
            let progress: TransformProgress
            do { progress = try Self.decode(bytes.extracting(droppingFirst: position), &decoder!.decoder, into: &decoded) } catch { throw Self.contentError(error) }
            position &+= progress.consumed
            if !decoded.isEmpty {
                // The limit is on what's written: a few bytes can decode to any number.
                let room = expectations.maximumBodyByteCount &- deliveredByteCount
                let count = Swift.min(decoded.unreadByteCount, room)
                deliveredByteCount &+= count
                try handler.receiveBody(decoded.unread.extracting(first: count))
                try handler.flush()
                let isOver = count < decoded.unreadByteCount
                decoded.removeAll()
                if isOver { throw TransferError(.fileSizeExceeded, "Exceeded the maximum allowed file size (\(expectations.maximumBodyByteCount)) with \(deliveredByteCount) bytes") }
            }
            // The output filled up: there may be more, from no more input.
            if progress.status == .needsOutput { continue }
            guard position < bytes.byteCount, progress.status != .finished, progress.consumed > 0 || progress.produced > 0 else { return }
        }
    }

    private static func decode(_ bytes: RawSpan, _ decoder: inout HTTPContentDecoder, into buffer: inout ByteBuffer) throws(HTTPPayloadError) -> TransformProgress {
        try buffer.fill { output throws(HTTPPayloadError) in try decoder.decode(bytes, into: &output) }
    }

    /// What curl calls the coding undone first, for its messages.
    private var codingName: String {
        let last = contentEncoding.lastIndex(of: UInt8(ascii: ",")).map { contentEncoding[($0 + 1)...] } ?? contentEncoding[...]
        return switch last.first(where: { $0 != 0x20 && $0 != 0x09 }).map({ $0 | 0x20 }) {
        case UInt8(ascii: "b"): "Brotli"
        case UInt8(ascii: "z"): "Zstd"
        case UInt8(ascii: "d"): "Deflate"
        default: "Gzip"
        }
    }

    private static func contentError(_: HTTPPayloadError) -> TransferError {
        TransferError(.badContentEncoding, "Error while processing content unencoding: invalid data")
    }

    /// The body's last byte has come: a coded one must have ended too.
    mutating func finishBody(handler _: inout some ResponseHandler & ~Copyable) throws(TransferError) {
        guard isDecoding else { return }
        isDecoding = false
        do { try decoder!.decoder.finish() } catch { throw TransferError(.badContentEncoding, "\(codingName) stream ended before completion") }
    }

    /// The request wasn't sent whole: whatever the response says, the connection can't take another.
    public mutating func abandonConnection() { isAbandoned = true }

    /// The connection has ended: right for a body that lasts until then, an error for anything else.
    public mutating func finish(handler: inout some ResponseHandler & ~Copyable, info: TransferInfo) throws(TransferError) {
        switch phase {
        case .done: return
        case .untilClose:
            phase = .done
            try finishBody(handler: &handler)
        case .head:
            guard isHTTP else { throw TransferError(.unsupportedProtocol, "Received HTTP/0.9 when not allowed") }
            // (An interim response, or a piece of a line, is no answer.)
            throw hasStatusLine ? TransferError(.receiveError, "Connection closed before the response's headers ended")
                : TransferError(.gotNothing, "Empty reply from server")
        case let .length(remaining):
            throw TransferError(.partialFile, "end of response with \(remaining) bytes missing")
        case .streamed: throw TransferError(.partialFile, "transfer closed with outstanding read data remaining")
        case .chunked:
            throw TransferError(.partialFile, "transfer closed with outstanding read data remaining")
        }
    }
}

/// A decoder's 13 KB, out of the way of those who need none: a reader is made for each transfer of a ``ParallelClient``.
private final class ContentDecoder {
    var decoder: HTTPContentDecoder

    init(_ contentEncoding: RawSpan) throws(HTTPPayloadError) { decoder = try HTTPContentDecoder(contentEncoding: contentEncoding, maximumDecodedByteCount: .max) }
}
