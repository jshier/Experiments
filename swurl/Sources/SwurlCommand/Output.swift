import Bytes
internal import BytesSockets
import Darwin
import FileBytes
import HTTPBytes
import SwurlCore

/// Where one URL's response goes, and everything shown on the way: `-o`, `-O`, `-J`, `-i`, `-D`, `-v`, and the progress meter.
///
/// Body bytes are written from where they were received. What one read brought (a head shown with `-i` and the body after it,
/// or many chunks) is collected and leaves in one `writev`.
@safe
struct Output: ~Copyable, ResponseHandler, TransferObserver {
    /// (Kilobytes, asked at every step.)
    private let staysInPlace = StaysInPlace()

    /// Where the body goes.
    enum Destination {
        case standardOutput
        /// `/dev/null`, by that name, or `--out-null`: nothing is written at all.
        case nothing([UInt8]?)
        /// A file, made when there's something to put in it.
        case file([UInt8])
    }

    struct Settings {
        var showsHeaders = false
        /// `--suppress-connect-headers`.
        var hidesConnectHeaders = false
        /// `-v`, `--trace`, `--trace-ascii`.
        var trace: Trace?
        /// `-f`.
        var failsOnError = false
        /// `-C`: the file is added to, and the server must answer with the rest.
        var resumeOffset = 0
        /// `-C -` with something in the file: another try goes on where the last one ended, rather than from there.
        var resumesTries = false
        /// `-J`: the server may name the file.
        var takesServerName = false
        var createsDirectories = false
        /// `--no-clobber` (`false`), `--clobber`, or neither.
        var clobbers: Bool?
        var directory: [UInt8] = []
        /// `-D`'s descriptor, or -1.
        var headerDescriptor: Int32 = -1
        /// Whether the body goes to a terminal, unasked (`-o -` asks).
        var guardsTerminal = false
        /// Header names in bold.
        var stylesHeaders = false
        var showsMeter = false
        var showsBar = false
        var keepsLastModified = false
        /// `--compressed`, `--tr-encoding`: a body is decoded, and so checked, wherever it goes.
        var decodes = false
        /// `--max-filesize`.
        var limitsSize = false
        /// `-z`.
        var timeCondition: TimeCondition?
        /// `-r`: a part, which `-z` says nothing about.
        var asksForRange = false
        /// `--etag-save`.
        var savesETag = false
        /// `ws:`, `wss:`: what's written are messages, and nothing else said of a response holds for them.
        var isWebSocket = false
    }

    private(set) var settings: Settings
    let messages: Messages
    private(set) var destination: Destination
    /// The open file, or -1.
    private var descriptor: Int32 = -1
    /// Bytes written to the output, headers shown in it included.
    private(set) var writtenByteCount = 0
    /// Body bytes among them.
    private(set) var bodyByteCount = 0
    /// The last response's `Last-Modified`, for `-R`.
    private(set) var lastModified: HTTPDate?
    /// The last `ETag` of a response that isn't an error, as it came.
    private(set) var etag: [UInt8]?
    private var newETag: [UInt8]?
    /// The document isn't one `-z` asks for, whatever the server says: as good as a 304.
    private(set) var isUnmodified = false
    private var status = 0
    /// The next field starts another head.
    private var isHeadDone = false
    /// The file is named by the server (`-J`).
    private var isServerNamed = false
    private var serverName: [UInt8]?
    /// The name the last `Location` ends with, which `-J` takes when nothing better comes.
    private var locationName: [UInt8]?
    /// Where the bytes of a `Content-Range` start, and the whole's size.
    private var rangeStart: Int?, rangeTotal: Int?
    /// `Retry-After` in seconds, or 0.
    private(set) var retryAfter = 0
    private var hasLocation = false
    private var retryDate: HTTPDate?

    // MARK: Collected writes

    private static let vectorCapacity = 64
    private var vectors: InlineArray<64, iovec>
    private var vectorCount = 0
    private var vectorByteCount = 0
    /// Small pieces, copied here one after the other; made when there are some.
    private var small: RawStorage?
    private var smallCount = 0
    private static let smallByteCount = 512, smallCapacity = 16 << 10

    // MARK: What's shown

    private var meter: ProgressMeter?
    private var bar: ProgressBar?
    /// `-v` has announced the body's direction (`{ [N bytes data]`) since the last header line.
    private var hasShownBody = false

    init(_ destination: Destination, _ settings: Settings, _ messages: Messages) {
        self.destination = destination
        self.settings = settings
        self.messages = messages
        unsafe vectors = InlineArray(repeating: iovec())
    }

    deinit { if descriptor > STDERR_FILENO { close(descriptor) } }

    // MARK: Receiving

    /// Forgets the last response's fields, once another's come: a redirect's `Content-Range` says nothing about the next answer.
    private mutating func beginHead() {
        guard isHeadDone else { return }
        isHeadDone = false
        rangeStart = nil
        rangeTotal = nil
        retryAfter = 0
        retryDate = nil
        lastModified = nil
        newETag = nil
    }

    mutating func receiveField(_ field: HTTPFieldView) {
        beginHead()
        guard let name = field.knownName else { return }
        switch name {
        case .contentDisposition where settings.takesServerName:
            if serverName == nil { serverName = Self.fileName(inDisposition: field.value) }
        case .location where settings.takesServerName:
            locationName = Self.fileName(inLocation: field.value)
        case .lastModified where settings.keepsLastModified || settings.timeCondition != nil: lastModified = Self.date(field.value)
        case .eTag where settings.savesETag: newETag = [UInt8](copying: field.value)
        case .retryAfter:
            retryAfter = HTTPToken.decimal(field.value) ?? 0
            retryDate = retryAfter == 0 ? Self.date(field.value) : nil
        case .contentRange:
            guard let range = try? HTTPContentRange(parsing: field.value) else { return }
            rangeStart = range.range?.lowerBound
            rangeTotal = range.completeLength
        default: break
        }
    }

    /// HTTP's date, or what else curl takes for one: some servers write their own.
    private static func date(_ value: RawSpan) -> HTTPDate? {
        if let date = try? HTTPDate(parsing: value) { return date }
        return LooseDate.parse([UInt8](copying: value)).map { HTTPDate(secondsSince1970: Int64($0)) }
    }

    mutating func receiveHead(_ head: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition {
        beginHead()
        isHeadDone = true
        status = head.status.code
        hasShownBody = false
        if let newETag, !newETag.isEmpty, status / 100 == 2 || status / 100 == 3 { etag = newETag }
        if let trace = settings.trace {
            if head.isFollowed, head.contentLength != 0 {
                let end = bytes.byteCount &- (bytes.byteCount > 1 && bytes.byte(at: bytes.byteCount &- 2) == 0x0D ? 2 : 1)
                trace.head(bytes.extracting(first: end), isSent: false)
                note("Ignoring the response-body")
                trace.head(bytes.extracting(droppingFirst: end), isSent: false)
            } else {
                trace.head(bytes, isSent: false)
            }
        }
        try dump([UInt8](copying: bytes))
        if settings.takesServerName, status / 100 == 2 || status / 100 == 3, case .file = destination, descriptor < 0, let name = serverName ?? locationName {
            isServerNamed = true
            destination = .file(settings.directory + name)
        }
        if settings.isWebSocket {
            // (As curl has it, which shows no such head with `-i` either.)
            if head.status == .switchingProtocols { note("Received 101, Switching to WebSocket") }
            return .deliver
        }
        if settings.showsHeaders, !isDiscarding {
            if settings.stylesHeaders { try writeStyled(bytes) } else { try collect(bytes) }
        }
        guard head.status.kind != .informational else { return .deliver }
        // (A refused `Expect` is a failure to curl, too, though it asks again without `-f`.)
        if settings.failsOnError, status >= 400, !head.isFollowed || status == 417, !(settings.resumeOffset > 0 && status == 416) {
            try flush()
            throw .httpError(status)
        }
        if settings.resumeOffset > 0, !head.isFollowed {
            // What comes is appended, so it must be what follows what's there: an error page isn't, nor another range.
            if status == 416 {
                guard rangeTotal == nil || rangeTotal == settings.resumeOffset else {
                    throw TransferError(.rangeError, "Cannot resume: remote file size differs from offset")
                }
                return .discard
            }
            guard status == 206, rangeStart == settings.resumeOffset else {
                // The whole document, no longer than what's there: nothing is missing.
                if head.contentLength == settings.resumeOffset { return .stop }
                throw TransferError(.rangeError, "HTTP server does not seem to support byte ranges. Cannot resume.")
            }
        }
        if !head.isFollowed, settings.resumeOffset == 0, !settings.asksForRange, let condition = settings.timeCondition, let lastModified, !condition.holds(for: lastModified) {
            note("The requested document is not \(condition.wantsOlder ? "old" : "new") enough")
            note("Simulate an HTTP 304 response")
            isUnmodified = true
            return .stop
        }
        // (A limit on the size holds for what goes nowhere, too, and only what's delivered is held to it.)
        return isDiscarding && !settings.limitsSize ? .discard : .deliver
    }

    /// `-D`.
    private func dump(_ head: @autoclosure () -> [UInt8]) throws(TransferError) {
        guard settings.headerDescriptor >= 0, !writeAll(settings.headerDescriptor, head()) else { return }
        throw .unwritable(errno)
    }

    private var isDiscarding: Bool { if case .nothing = destination { settings.trace == nil && !settings.decodes } else { false } }

    mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) {
        if let trace = settings.trace {
            if !hasShownBody { trace.summarize(bytes.byteCount, isSent: false) }
            hasShownBody = true
            trace.received(bytes)
        }
        if settings.guardsTerminal, writtenByteCount &+ vectorByteCount < 2000, bytes.containsByte(where: { $0.matching(0) }) {
            messages.warning("Binary output can mess up your terminal. Use \"--output -\" to tell swurl to output it to your terminal anyway, or consider \"--output <FILE>\" to save to a file.")
            throw .unwritable(ofByteCount: bytes.byteCount)
        }
        bodyByteCount &+= bytes.byteCount
        if case .nothing = destination { return }
        try collect(bytes)
    }

    mutating func receiveTrailer(_ field: HTTPFieldView) throws(TransferError) {
        guard settings.showsHeaders || settings.trace != nil || settings.headerDescriptor >= 0 else { return }
        var line = [UInt8](copying: field.name)
        line.append(ascii: ": ")
        line.append(copying: field.value)
        line.append(ascii: "\r\n")
        settings.trace?.head(line.span.bytes, isSent: false)
        try dump(line)
        if settings.showsHeaders, !isDiscarding {
            try collect(line.span.bytes)
            // The line is this call's.
            try flush()
        }
    }

    // MARK: Writing

    /// Notes `bytes` for the next ``flush()``, which comes before their memory is used again.
    private mutating func collect(_ bytes: RawSpan) throws(TransferError) {
        guard bytes.byteCount > 0 else { return }
        // Room for one more first: a flush gives up everything collected, the copies below among it.
        if vectorCount == Self.vectorCapacity || smallCount &+ Self.smallByteCount > Self.smallCapacity { try flush() }
        var bytes = bytes
        // Many small pieces (tiny chunks) go together as copies: a vector each would be a system call for every 64 of them.
        if bytes.byteCount < Self.smallByteCount, vectorCount > 0 || smallCount > 0 {
            if small == nil { small = RawStorage(byteCount: Self.smallCapacity) }
            let offset = smallCount, count = bytes.byteCount
            // Unsafe: copies into the gathering buffer. Safe: there's room (checked above), and nothing else has these
            // bytes: the vectors' are all before `offset`.
            bytes.withUnsafeBytes { unsafe small!.pointer(offset).copyMemory(from: $0.baseAddress!, byteCount: count) }
            smallCount &+= count
            // Unsafe: a span whose memory is `small`'s. Safe: it's used below, and `small` stays.
            bytes = unsafe RawSpan(_unsafeStart: small!.pointer(offset), byteCount: count)
        }
        // Unsafe: keeps the span's address past this call. Safe: `ResponseHandler` promises that the memory stays as it is until
        // `flush()`, which drops the address; `small`'s stays too.
        let isJoined = bytes.withUnsafeBytes { piece in
            guard vectorCount > 0, unsafe vectors[vectorCount &- 1].iov_base + vectors[vectorCount &- 1].iov_len == UnsafeMutableRawPointer(mutating: piece.baseAddress!)
            else { return false }
            unsafe vectors[vectorCount &- 1].iov_len &+= piece.count
            return true
        }
        vectorByteCount &+= bytes.byteCount
        guard !isJoined else { return }
        bytes.withUnsafeBytes { unsafe vectors[vectorCount] = iovec(iov_base: UnsafeMutableRawPointer(mutating: $0.baseAddress), iov_len: $0.count) }
        vectorCount &+= 1
    }

    mutating func flush() throws(TransferError) {
        guard vectorCount > 0 else { return }
        if descriptor < 0 { try open() }
        var first = 0, left = vectorByteCount
        defer {
            vectorCount = 0
            vectorByteCount = 0
            smallCount = 0
        }
        while left > 0 {
            let descriptor = descriptor, count = vectorCount
            var span = unsafe vectors.mutableSpan
            // Unsafe: `writev` reads the vectors from `first` on, and what they point to. Safe: they're the ones collected,
            // `count` in all, whose memory is still there (see `collect`).
            let written = span.withUnsafeMutableBufferPointer { vectors in
                unsafe count &- first == 1 ? write(descriptor, vectors[first].iov_base, vectors[first].iov_len)
                    : writev(descriptor, vectors.baseAddress! + first, Int32(count &- first))
            }
            if written < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN {
                    var entry = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    // Unsafe: one entry. Safe: its count is 1.
                    _ = unsafe poll(&entry, 1, -1)
                    continue
                }
                throw TransferError(.writeError, "Failure writing output to destination, passed \(left) returned 0", systemError: errno)
            }
            writtenByteCount &+= written
            left &-= written
            // Past what was written, for a pipe that took some of it.
            var done = written
            while done > 0, first < count {
                let length = unsafe vectors[first].iov_len
                if done < length {
                    unsafe vectors[first].iov_base += done
                    unsafe vectors[first].iov_len = length &- done
                    break
                }
                done &-= length
                first &+= 1
            }
        }
    }

    /// Opens the destination.
    private mutating func open() throws(TransferError) {
        guard case let .file(path) = destination else {
            descriptor = STDOUT_FILENO
            return
        }
        if settings.createsDirectories, !createDirectories(of: path) {
            messages.error("Failed to create directory for '\(CommandLineText.string(path))': \(String(systemError: errno))")
            throw .unwritable(ofByteCount: vectorByteCount)
        }
        // A server's choice of name never replaces a file, unless the user said so.
        if settings.resumeOffset > 0 {
            descriptor = FileIO.open(path, O_WRONLY | O_CREAT | O_APPEND)
        } else if settings.clobbers == false || isServerNamed && settings.clobbers != true {
            descriptor = FileIO.open(path, O_WRONLY | O_CREAT | O_EXCL)
            var number = 1
            while descriptor < 0, errno == EEXIST, settings.clobbers == false {
                let numbered = Self.numbered(path, number)
                descriptor = FileIO.open(numbered, O_WRONLY | O_CREAT | O_EXCL)
                if descriptor >= 0 { destination = .file(numbered) }
                number += 1
            }
        } else {
            descriptor = FileIO.open(path, O_WRONLY | O_CREAT | O_TRUNC)
        }
        guard descriptor >= 0 else {
            messages.warning("Failed to open the file \(CommandLineText.string(path)): \(String(systemError: errno))")
            throw .unwritable(ofByteCount: vectorByteCount)
        }
    }

    // MARK: Ends

    /// The file's name, for `%{filename_effective}`.
    var fileName: [UInt8]? {
        switch destination {
        case .standardOutput: nil
        case let .nothing(name): name
        case let .file(path): path
        }
    }

    /// `--xattr`: says in the file's extended attributes where it's from. Before it's closed; one that had nothing to open it for gets none, as with curl.
    func describeFile(_ url: HTTPURL, referer: [UInt8], type: [UInt8]) {
        guard descriptor > STDERR_FILENO, case let .file(path) = destination else { return }
        var origin = (try? [UInt8](alignedByteCapacity: url.byteCountWithoutUserInfo, writing: { writer throws(BytesError) in try url.writeWithoutUserInfo(to: &writer) })) ?? []
        // (`ws` for `http`, as it was given.)
        if settings.isWebSocket { origin.replaceSubrange(..<4, with: "ws".utf8) }
        for (name, value) in [("user.creator", [UInt8]("curl".utf8)), ("user.xdg.referrer.url", referer), ("user.mime_type", type), ("user.xdg.origin.url", origin)] where !value.isEmpty {
            // Unsafe: `fsetxattr` reads the name and the value. Safe: the name ends in a zero, and it's told the value's size.
            guard value.withUnsafeBytes({ unsafe fsetxattr(descriptor, name, $0.baseAddress, $0.count, 0, 0) }) == 0 else {
                messages.warning("Error setting extended attributes on '\(CommandLineText.string(path))': \(String(systemError: errno))")
                return
            }
        }
    }

    /// After a transfer that went well: an empty file for an empty body, and the server's date.
    mutating func succeed() throws(TransferError) {
        if case let .file(path) = destination {
            // (Nothing new: what's there stays.)
            if descriptor < 0, isUnmodified || status == 304 { return }
            if descriptor < 0 { try open() }
            if settings.keepsLastModified, let lastModified {
                let time = timeval(tv_sec: Int(lastModified.secondsSince1970), tv_usec: 0)
                var times = (time, time)
                let descriptor = descriptor
                // Unsafe: two times next to each other, as `futimes` takes them. Safe: a pair is that array.
                let failed = withUnsafeBytes(of: &times) { unsafe futimes(descriptor, $0.baseAddress!.assumingMemoryBound(to: timeval.self)) } != 0
                if failed { messages.warning("Failed to set filetime \(lastModified.secondsSince1970) on '\(CommandLineText.string(path))': \(String(systemError: errno))") }
            }
            // What a network file system couldn't keep is told only now.
            let open = descriptor
            descriptor = -1
            guard close(open) == 0 || errno == EINTR else { throw .unwritable(errno) }
        }
    }

    /// `--remove-on-error`: only a regular file, as curl does; a pipe or a device stays.
    func removeFile() {
        guard case let .file(path) = destination, descriptor >= 0, FileIO.isRegular(descriptor) else { return }
        _ = unsafe FileIO.withPath(path) { unsafe unlink($0) }
        messages.note("Removed output file: \(CommandLineText.string(path))")
    }

    /// Before another try: what this one wrote to a file goes, or is what the next goes on from.
    mutating func startOver() {
        guard case .file = destination, descriptor >= 0, writtenByteCount > 0 else { return }
        var information = stat()
        // Unsafe: `fstat` fills the structure. Safe: it's one of its own.
        guard unsafe fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFREG else { return }
        if settings.resumesTries {
            // (Only what follows what's there is ever added to it: ``receiveHead(_:bytes:)``.)
            settings.resumeOffset &+= writtenByteCount
        } else {
            messages.note("Throwing away \(writtenByteCount) bytes")
            _ = ftruncate(descriptor, off_t(settings.resumeOffset))
            lseek(descriptor, 0, SEEK_END)
        }
        writtenByteCount = 0
        bodyByteCount = 0
    }

    /// How long the server asked to be left alone, in seconds.
    func retryDelay(unixTime: Int) -> Int {
        if let retryDate { return Swift.max(0, Int(retryDate.secondsSince1970) - unixTime) }
        return retryAfter
    }

    // MARK: Headers

    /// The file name in a `Content-Disposition`, as curl finds it: real headers often aren't the grammar's (no type, blanks in
    /// a bare name, a quote that doesn't close), so this looks for `filename=` among what `;` separates. `filename*` isn't
    /// looked at.
    static func fileName(inDisposition value: RawSpan) -> [UInt8]? {
        let count = value.byteCount
        var position = 0
        while true {
            while position < count, (value.byte(at: position) | 0x20) &- 0x61 >= 26 { position += 1 }
            guard position + 9 < count else { return nil }
            guard value.extracting(position..<position + 9).bytesEqual(("filename=" as StaticString).bytes) else {
                while position < count, value.byte(at: position) != UInt8(ascii: ";") { position += 1 }
                continue
            }
            position += 9
            while position < count, value.byte(at: position).isASCIIBlank { position += 1 }
            guard position < count else { return nil }
            var end = UInt8(ascii: ";")
            if case let quote = value.byte(at: position), quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
                end = quote
                position += 1
            }
            let rest = [UInt8](copying: value.extracting(droppingFirst: position))
            return lastComponent(rest.prefix { $0 != end })
        }
    }

    /// The file name a `Location` ends with.
    static func fileName(inLocation value: RawSpan) -> [UInt8]? {
        lastComponent([UInt8](copying: value).prefix { $0 != UInt8(ascii: "?") && $0 != UInt8(ascii: "#") })
    }

    /// What follows the last separator, of either kind, so that a server's name can't leave the folder; `nil` for what no file
    /// is called.
    private static func lastComponent(_ path: ArraySlice<UInt8>) -> [UInt8]? {
        let start = path.lastIndex { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") }.map { $0 + 1 } ?? path.startIndex
        let name = Array(path[start...])
        guard !name.isEmpty, name != [0x2E], name != [0x2E, 0x2E], !name.contains(0) else { return nil }
        return name
    }

    /// `path` with a number in it: before the extension, or at the end without one.
    static func numbered(_ path: [UInt8], _ number: Int) -> [UInt8] {
        let base = path.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 } ?? 0
        var numbered: [UInt8]
        if let dot = path.lastIndex(of: UInt8(ascii: ".")), dot > base, dot + 1 < path.count {
            numbered = Array(path[..<dot])
            numbered.append(ascii: "-")
            numbered.append(asciiDecimal: number)
            numbered.append(contentsOf: path[dot...])
        } else {
            numbered = path
            numbered.append(ascii: ".")
            numbered.append(asciiDecimal: number)
        }
        return numbered
    }

    /// Writes a head with its fields' names in bold.
    private mutating func writeStyled(_ bytes: RawSpan) throws(TransferError) {
        var styled: [UInt8] = []
        styled.reserveCapacity(bytes.byteCount * 2)
        forEachLine(bytes) { line in
            if let colon = line.firstByteOffset(where: { $0.matching(0x3A) }) {
                styled.append(ascii: "\u{1B}[1m")
                styled.append(copying: line.extracting(first: colon))
                styled.append(ascii: "\u{1B}[0m")
                styled.append(copying: line.extracting(droppingFirst: colon))
            } else {
                styled.append(copying: line)
            }
        }
        try collect(styled.span.bytes)
        try flush()
    }
}

// MARK: - The transfer as it goes

extension Output {
    func note(_ text: String) { settings.trace?.note(text) }

    mutating func willConnect(to host: RawSpan, port: UInt16) {
        note("  Trying \(String(decoding: host, as: UTF8.self)):\(port)...")
    }

    mutating func didConnect(_ info: TransferInfo, isReused: Bool) {
        startProgress(info.started)
        guard let trace = settings.trace else { return }
        trace.connectionNumber = info.connectionNumber
        note(isReused ? "Reusing existing connection"
            : "Established connection to \(info.remoteAddress) port \(info.remotePort) from \(info.localAddress) port \(info.localPort)")
    }

    mutating func didOpenTunnel(_ head: RawSpan) {
        settings.trace?.head(head, isSent: false)
        if settings.headerDescriptor >= 0, !settings.hidesConnectHeaders { writeAll(settings.headerDescriptor, [UInt8](copying: head)) }
        // Copied: the head is the caller's for the call only.
        if settings.showsHeaders, !settings.hidesConnectHeaders, !isDiscarding {
            try? collect(head)
            try? flush()
        }
    }

    mutating func didSecure(_ summary: String) { note(summary) }

    mutating func didReceiveCertificates(_ certificates: ServerCertificates) {
        guard settings.trace != nil else { return }
        for line in certificates.summary { note(line) }
    }

    mutating func willSend(_ head: RawSpan) {
        hasShownBody = false
        settings.trace?.head(head, isSent: true)
    }

    mutating func didSend(_ info: TransferInfo) {
        guard let trace = settings.trace else { return }
        if info.uploaded > 0 { trace.summarize(info.uploaded, isSent: true) }
        note("Request completely sent off")
    }

    mutating func willFollow(_ url: borrowing HTTPURL) {
        guard settings.trace != nil else { return }
        note("Issue another request to this URL: '\(String(decoding: url.bytes, as: UTF8.self))'")
    }

    mutating func didFinish(_: TransferInfo, keepsConnection: Bool) {
        note(keepsConnection ? "Connection left intact" : "Closing connection")
    }

    /// Readies the meter once there's a connection, or a second has passed: a refused one shows none.
    private mutating func startProgress(_ start: UInt64) {
        guard meter == nil, bar == nil else { return }
        if settings.showsBar { bar = ProgressBar(columns: TerminalWidth.columns, resumeOffset: settings.resumeOffset) }
        if settings.showsMeter { meter = ProgressMeter(started: start, resumeOffset: settings.resumeOffset) }
    }

    mutating func progress(_ info: TransferInfo) throws(TransferError) {
        guard settings.showsMeter || settings.showsBar else { return }
        startProgress(info.started)
        let time = now()
        if meter?.update(downloaded: info.downloaded, uploaded: info.uploaded, expectedDownload: info.expectedDownload,
                         expectedUpload: info.expectedUpload, now: time) == true { writeAll(messages.descriptor, meter!.output) }
        if bar?.update(downloaded: info.downloaded, uploaded: info.uploaded, expectedDownload: info.expectedDownload,
                       expectedUpload: info.expectedUpload, now: time) == true { writeAll(messages.descriptor, bar!.output) }
    }

    /// The last line, the totals.
    mutating func endProgress(_ info: TransferInfo) {
        if meter != nil {
            meter!.finish(downloaded: info.downloaded, uploaded: info.uploaded, expectedDownload: info.expectedDownload,
                          expectedUpload: info.expectedUpload, now: now())
            writeAll(messages.descriptor, meter!.output)
        }
        if bar != nil {
            _ = bar!.update(downloaded: info.downloaded, uploaded: info.uploaded, expectedDownload: info.expectedDownload,
                            expectedUpload: info.expectedUpload, now: now())
            if bar!.finish() { writeAll(messages.descriptor, bar!.output) }
        }
    }
}
