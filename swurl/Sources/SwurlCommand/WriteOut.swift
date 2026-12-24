internal import Bytes
internal import Darwin
internal import HTTPBytes
public import SwurlCore

/// Where a piece of `--write-out`'s output goes.
public enum WriteOutDestination: Sendable, Equatable {
    case standardOutput, standardError
    /// `%output{…}`. When the file can't be opened the caller keeps writing where it was, as curl does.
    case file(name: [UInt8], appends: Bool)
}

public struct WriteOutSegment: Sendable, Equatable {
    public var destination: WriteOutDestination
    public var bytes: [UInt8]
}

/// What `--write-out` can say about one transfer.
public struct WriteOutContext: Sendable {
    public var info: TransferInfo
    public var exitCode: Int32
    /// The error's sentence, empty after success.
    public var errorMessage: [UInt8]
    /// The URL as given, after globbing.
    public var url: [UInt8]
    public var urlNumber: Int
    /// The `-o` or `-O` file, or `nil`.
    public var fileName: [UInt8]?
    public var referer: [UInt8] = []
    /// `%{json}`'s `curl_version`.
    public var version: [UInt8] = []
    public var pathAsIs = false

    public init(info: TransferInfo, exitCode: Int32 = 0, errorMessage: [UInt8] = [], url: [UInt8], urlNumber: Int = 0, fileName: [UInt8]? = nil) {
        self.info = info
        self.exitCode = exitCode
        self.errorMessage = errorMessage
        self.url = url
        self.urlNumber = urlNumber
        self.fileName = fileName
    }
}

/// curl 8.24's `--write-out` formats.
public enum WriteOut {
    /// The output of `format`, in order, split where its destination changes.
    public static func expand(_ format: [UInt8], _ context: WriteOutContext) -> [WriteOutSegment] {
        var writer = WriteOutWriter(context: context)
        writer.run(format)
        writer.flush()
        return writer.segments
    }
}

/// The variables, in curl's (and `%{json}`'s) order.
private enum Variable: CaseIterable {
    case certs, connID, contentType, errorMessage, exitCode, fileName, ftpEntryPath, headerJSON, httpCode, httpConnect
    case httpVersion, json, localIP, localPort, method, numCerts, numConnects, numHeaders, numRedirects, numRetries, onError
    case proxySSLVerifyResult, proxyUsed, redirectURL, referer, remoteIP, remotePort, responseCode, scheme, sizeDelivered
    case sizeDownload, sizeHeader, sizeRequest, sizeUpload, speedDownload, speedUpload, sslVerifyResult, standardError
    case standardOutput, timeAppConnect, timeConnect, timeNameLookup, timePostTransfer, timePreTransfer, timeQueue
    case timeRedirect, timeStartTransfer, timeTotal, tlsEarlyData, url, urlFragment, urlHost, urlOptions, urlPassword
    case urlPath, urlPort, urlQuery, urlScheme, urlUser, urlZoneID, urlEffective, urleFragment, urleHost, urleOptions
    case urlePassword, urlePath, urlePort, urleQuery, urleScheme, urleUser, urleZoneID, urlNumber, transferID

    var name: StaticString {
        switch self {
        case .certs: "certs"
        case .connID: "conn_id"
        case .contentType: "content_type"
        case .errorMessage: "errormsg"
        case .exitCode: "exitcode"
        case .fileName: "filename_effective"
        case .ftpEntryPath: "ftp_entry_path"
        case .headerJSON: "header_json"
        case .httpCode: "http_code"
        case .httpConnect: "http_connect"
        case .httpVersion: "http_version"
        case .json: "json"
        case .localIP: "local_ip"
        case .localPort: "local_port"
        case .method: "method"
        case .numCerts: "num_certs"
        case .numConnects: "num_connects"
        case .numHeaders: "num_headers"
        case .numRedirects: "num_redirects"
        case .numRetries: "num_retries"
        case .onError: "onerror"
        case .proxySSLVerifyResult: "proxy_ssl_verify_result"
        case .proxyUsed: "proxy_used"
        case .redirectURL: "redirect_url"
        case .referer: "referer"
        case .remoteIP: "remote_ip"
        case .remotePort: "remote_port"
        case .responseCode: "response_code"
        case .scheme: "scheme"
        case .sizeDelivered: "size_delivered"
        case .sizeDownload: "size_download"
        case .sizeHeader: "size_header"
        case .sizeRequest: "size_request"
        case .sizeUpload: "size_upload"
        case .speedDownload: "speed_download"
        case .speedUpload: "speed_upload"
        case .sslVerifyResult: "ssl_verify_result"
        case .standardError: "stderr"
        case .standardOutput: "stdout"
        case .timeAppConnect: "time_appconnect"
        case .timeConnect: "time_connect"
        case .timeNameLookup: "time_namelookup"
        case .timePostTransfer: "time_posttransfer"
        case .timePreTransfer: "time_pretransfer"
        case .timeQueue: "time_queue"
        case .timeRedirect: "time_redirect"
        case .timeStartTransfer: "time_starttransfer"
        case .timeTotal: "time_total"
        case .tlsEarlyData: "tls_earlydata"
        case .url: "url"
        case .urlFragment: "url.fragment"
        case .urlHost: "url.host"
        case .urlOptions: "url.options"
        case .urlPassword: "url.password"
        case .urlPath: "url.path"
        case .urlPort: "url.port"
        case .urlQuery: "url.query"
        case .urlScheme: "url.scheme"
        case .urlUser: "url.user"
        case .urlZoneID: "url.zoneid"
        case .urlEffective: "url_effective"
        case .urleFragment: "urle.fragment"
        case .urleHost: "urle.host"
        case .urleOptions: "urle.options"
        case .urlePassword: "urle.password"
        case .urlePath: "urle.path"
        case .urlePort: "urle.port"
        case .urleQuery: "urle.query"
        case .urleScheme: "urle.scheme"
        case .urleUser: "urle.user"
        case .urleZoneID: "urle.zoneid"
        case .urlNumber: "urlnum"
        case .transferID: "xfer_id"
        }
    }
}

private enum Value {
    case number(Int)
    /// A status code: three digits outside JSON.
    case code(Int)
    /// Nanoseconds, printed as seconds with six decimals.
    case time(UInt64)
    case text([UInt8])
    case null
}

private struct WriteOutWriter {
    let context: WriteOutContext
    var segments: [WriteOutSegment] = []
    var destination = WriteOutDestination.standardOutput
    var out: [UInt8] = []
    /// The given and the effective URL, split once.
    var given: URLParts??
    var effective: URLParts??

    mutating func flush() {
        if !out.isEmpty { segments.append(WriteOutSegment(destination: destination, bytes: out)) }
        out = []
    }

    mutating func switchTo(_ new: WriteOutDestination) {
        flush()
        // A file is opened (and truncated) even when nothing is written to it.
        if case .file = new { segments.append(WriteOutSegment(destination: new, bytes: [])) }
        destination = new
    }

    mutating func emit(_ text: StaticString) { out.append(text) }

    mutating func run(_ format: [UInt8]) {
        var i = 0
        let end = format.count
        while i < end {
            let byte = format[i]
            if byte == UInt8(ascii: "%"), i + 1 < end {
                let next = format[i + 1]
                if next == UInt8(ascii: "%") {
                    out.append(next)
                    i += 2
                } else if next == UInt8(ascii: "{") {
                    guard let close = format[(i + 2)...].firstIndex(of: UInt8(ascii: "}")) else {
                        emit("%{")
                        i += 2
                        continue
                    }
                    let name = format[(i + 2)..<close]
                    i = close + 1
                    guard let variable = Variable.allCases.first(where: { equals(name, $0.name) }) else {
                        let previous = destination
                        switchTo(.standardError)
                        emit("swurl: unknown --write-out variable: '")
                        out += name
                        emit("'\n")
                        flush()
                        destination = previous
                        continue
                    }
                    switch variable {
                    case .onError: if context.exitCode == 0 { return }
                    case .standardOutput: switchTo(.standardOutput)
                    case .standardError: switchTo(.standardError)
                    case .json: writeJSON()
                    case .headerJSON: writeHeaderJSON()
                    default: write(value(variable))
                    }
                } else if matches(format, at: i + 1, "header{") {
                    i = writeHeader(format, from: i + 8)
                } else if matches(format, at: i + 1, "time{") {
                    i = writeClock(format, from: i + 6)
                } else if matches(format, at: i + 1, "output{") {
                    var start = i + 8
                    let appends = matches(format, at: start, ">>")
                    if appends { start += 2 }
                    if let close = format[start...].firstIndex(of: UInt8(ascii: "}")) {
                        if close - start < 512 { switchTo(.file(name: Array(format[start..<close]), appends: appends)) }
                        i = close + 1
                    } else {
                        emit("%output{")
                        i = start
                    }
                } else {
                    out.append(byte)
                    out.append(next)
                    i += 2
                }
            } else if byte == UInt8(ascii: "\\"), i + 1 < end {
                switch format[i + 1] {
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "t"): out.append(0x09)
                case let other:
                    out.append(byte)
                    out.append(other)
                }
                i += 2
            } else {
                out.append(byte)
                i += 1
            }
        }
    }

    mutating func write(_ value: Value) {
        switch value {
        case let .number(number): out.appendDecimal(number)
        case let .code(code): out.appendDecimal(code, width: 3)
        case let .time(nanoseconds): writeSeconds(nanoseconds)
        case let .text(text): out += text
        case .null: break
        }
    }

    mutating func writeSeconds(_ nanoseconds: UInt64) {
        let microseconds = nanoseconds / 1000
        out.appendDecimal(Int(microseconds / 1_000_000))
        out.append(UInt8(ascii: "."))
        out.appendDecimal(Int(microseconds % 1_000_000), width: 6)
    }

    /// From the transfer's start to `moment`, 0 for what didn't happen.
    func since(_ moment: UInt64) -> Value {
        .time(moment > context.info.started ? moment - context.info.started : 0)
    }

    func speed(_ count: Int) -> Int {
        let info = context.info
        let microseconds = info.ended > info.started ? Int((info.ended - info.started) / 1000) : 0
        if microseconds < 1 { return count &* 1_000_000 }
        let (scaled, overflow) = count.multipliedReportingOverflow(by: 1_000_000)
        return overflow ? count / max(microseconds / 1_000_000, 1) : scaled / microseconds
    }

    mutating func urlPart(_ variable: Variable) -> Value {
        let isEffective: Bool
        let part: KeyPath<URLParts, [UInt8]?>
        switch variable {
        case .urlScheme, .urleScheme: part = \.scheme
        case .urlUser, .urleUser: part = \.user
        case .urlPassword, .urlePassword: part = \.password
        case .urlHost, .urleHost: part = \.host
        case .urlPort, .urlePort: part = \.port
        case .urlPath, .urlePath: part = \.path
        case .urlQuery, .urleQuery: part = \.query
        case .urlFragment, .urleFragment: part = \.fragment
        case .urlZoneID, .urleZoneID: part = \.zoneID
        default: return .null
        }
        switch variable {
        case .urleScheme, .urleUser, .urlePassword, .urleHost, .urlePort, .urlePath, .urleQuery, .urleFragment, .urleZoneID:
            isEffective = true
        default: isEffective = false
        }
        let parts: URLParts?
        if isEffective {
            if effective == nil { effective = .some(URLParts(context.info.effectiveURL, pathAsIs: context.pathAsIs)) }
            parts = effective ?? nil
        } else {
            if given == nil { given = .some(URLParts(context.url, pathAsIs: context.pathAsIs)) }
            parts = given ?? nil
        }
        guard let text = parts?[keyPath: part] else { return .null }
        return .text(text)
    }

    mutating func value(_ variable: Variable) -> Value {
        let info = context.info
        let isConnected = !info.remoteAddress.isEmpty
        switch variable {
        case .certs: return .text([])
        case .connID: return .number(info.connectionNumber)
        case .numCerts, .proxySSLVerifyResult, .sslVerifyResult: return .number(0)
        case .proxyUsed: return .number(info.usesProxy ? 1 : 0)
        case .tlsEarlyData: return .number(info.earlyDataByteCount)
        case .contentType: return info.contentType.isEmpty ? .null : .text(info.contentType)
        case .errorMessage: return context.exitCode == 0 ? .null : .text(context.errorMessage)
        case .exitCode: return .number(Int(context.exitCode))
        case .fileName: return context.fileName.map(Value.text) ?? .null
        case .ftpEntryPath: return .null
        case .headerJSON, .json, .onError, .standardError, .standardOutput: return .null
        case .httpCode, .responseCode: return .code(info.status)
        case .httpConnect: return .code(info.connectStatus)
        case .httpVersion:
            guard let version = info.version else { return .text([UInt8(ascii: "0")]) }
            var text: [UInt8] = []
            text.appendDecimal(Int(version.major))
            if version.major == 1 {
                text.append(UInt8(ascii: "."))
                text.appendDecimal(Int(version.minor))
            }
            return .text(text)
        case .localIP: return .text(Array(info.localAddress.utf8))
        case .localPort: return .number(isConnected ? info.localPort : -1)
        case .method: return info.method.isEmpty ? .null : .text(info.method)
        case .numConnects: return .number(info.connectionCount)
        case .numHeaders: return .number(info.headerCount)
        case .numRedirects: return .number(info.redirectCount)
        case .numRetries: return .number(info.retryCount)
        case .redirectURL: return info.redirectURL.isEmpty ? .null : .text(info.redirectURL)
        case .referer: return context.referer.isEmpty ? .null : .text(context.referer)
        case .remoteIP: return .text(Array(info.remoteAddress.utf8))
        case .remotePort: return .number(isConnected ? info.remotePort : -1)
        case .scheme:
            let url = info.effectiveURL.isEmpty ? context.url : info.effectiveURL
            guard let parts = URLParts(url, pathAsIs: context.pathAsIs), let scheme = parts.scheme else { return .null }
            return .text(scheme)
        case .sizeDelivered, .sizeDownload: return .number(info.downloaded)
        case .sizeHeader: return .number(info.headerByteCount)
        case .sizeRequest: return .number(info.requestByteCount)
        case .sizeUpload: return .number(info.uploaded)
        case .speedDownload: return .number(speed(info.downloaded))
        case .speedUpload: return .number(speed(info.uploaded))
        case .timeAppConnect: return since(info.secured)
        case .timeConnect: return since(info.connected)
        case .timeNameLookup: return since(info.resolved)
        case .timePostTransfer: return since(info.sent)
        case .timePreTransfer: return since(info.readyToSend)
        case .timeQueue: return .time(0)
        case .timeRedirect: return info.redirectCount > 0 ? since(info.requestStarted) : .time(0)
        case .timeStartTransfer: return since(info.firstByte)
        case .timeTotal: return since(info.ended)
        case .url: return .text(context.url)
        case .urlEffective: return info.effectiveURL.isEmpty ? .null : .text(info.effectiveURL)
        case .urlNumber, .transferID: return .number(context.urlNumber)
        case .urlFragment, .urlHost, .urlOptions, .urlPassword, .urlPath, .urlPort, .urlQuery, .urlScheme, .urlUser,
             .urlZoneID, .urleFragment, .urleHost, .urleOptions, .urlePassword, .urlePath, .urlePort, .urleQuery, .urleScheme,
             .urleUser, .urleZoneID:
            return urlPart(variable)
        }
    }

    mutating func writeJSON() {
        out.append(UInt8(ascii: "{"))
        for variable in Variable.allCases {
            switch variable {
            case .headerJSON, .json, .onError, .standardError, .standardOutput: continue
            default: break
            }
            out.append(UInt8(ascii: "\""))
            out.append(variable.name)
            emit("\":")
            switch value(variable) {
            case let .number(number), let .code(number): out.appendDecimal(number)
            case let .time(nanoseconds): writeSeconds(nanoseconds)
            case let .text(text): writeQuoted(text[...])
            case .null: emit("null")
            }
            out.append(UInt8(ascii: ","))
        }
        emit("\"curl_version\":")
        writeQuoted(context.version[...])
        out.append(UInt8(ascii: "}"))
    }

    /// A JSON string: controls and bytes that aren't UTF-8 as `\u00XX`.
    mutating func writeQuoted(_ text: ArraySlice<UInt8>, lowercased: Bool = false) {
        out.append(UInt8(ascii: "\""))
        appendJSON(text, lowercased: lowercased, to: &out)
        out.append(UInt8(ascii: "\""))
    }

    /// The last response's fields: names and values without the blanks around them.
    func fields() -> [(name: ArraySlice<UInt8>, value: ArraySlice<UInt8>)] {
        context.info.headerLines.split(separator: 0x0A).compactMap { line in
            guard let colon = line.firstIndex(of: UInt8(ascii: ":")) else { return nil }
            var value = line[(colon + 1)...]
            while let first = value.first, first == 0x20 || first == 0x09 { value.removeFirst() }
            while let last = value.last, last == 0x20 || last == 0x09 || last == 0x0D { value.removeLast() }
            return (line[line.startIndex..<colon], value)
        }
    }

    mutating func writeHeaderJSON() {
        let fields = fields()
        out.append(UInt8(ascii: "{"))
        var isFirst = true
        for (index, field) in fields.enumerated() where !fields[..<index].contains(where: { sameName($0.name, field.name) }) {
            if !isFirst { emit(",\n") }
            isFirst = false
            writeQuoted(field.name, lowercased: true)
            emit(":[")
            var separated = false
            for other in fields[index...] where sameName(other.name, field.name) {
                if separated { out.append(UInt8(ascii: ",")) }
                separated = true
                writeQuoted(other.value)
            }
            out.append(UInt8(ascii: "]"))
        }
        emit("\n}")
    }

    /// `%header{name}` or `%header{name:all:separator}`; returns where the format goes on.
    mutating func writeHeader(_ format: [UInt8], from start: Int) -> Int {
        var search = start
        var close: Int?
        while search < format.count, let found = format[search...].firstIndex(of: UInt8(ascii: "}")) {
            close = found
            guard found > 0, format[found - 1] == UInt8(ascii: "\\") else { break }
            close = nil
            search = found + 1
        }
        guard let close else {
            emit("%header{")
            return start
        }
        var name = format[start..<close]
        var separator: ArraySlice<UInt8>?
        if let colon = name.firstIndex(of: UInt8(ascii: ":")), matches(format, at: colon + 1, "all:"), colon + 5 <= close {
            separator = format[(colon + 5)..<close]
            name = format[start..<colon]
        }
        var found = false
        for field in fields() where sameName(field.name, name) {
            guard let separator else {
                out += field.value
                break
            }
            if found { writeSeparator(separator) }
            out += field.value
            found = true
        }
        return close + 1
    }

    mutating func writeSeparator(_ separator: ArraySlice<UInt8>) {
        var i = separator.startIndex
        while i < separator.endIndex {
            guard separator[i] == UInt8(ascii: "\\") else {
                out.append(separator[i])
                i += 1
                continue
            }
            if i + 1 < separator.endIndex {
                switch separator[i + 1] {
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "}"): out.append(UInt8(ascii: "}"))
                case let other:
                    out.append(UInt8(ascii: "\\"))
                    out.append(other)
                }
            }
            i += 2
        }
    }

    /// `%time{strftime format}`, UTC, with `%f` for microseconds.
    mutating func writeClock(_ format: [UInt8], from start: Int) -> Int {
        guard start <= format.count, let close = format[start...].firstIndex(of: UInt8(ascii: "}")) else {
            emit("%time{")
            return start
        }
        let now = Timestamp.now
        var pattern: [UInt8] = []
        var i = start
        while i < close {
            if format[i] == UInt8(ascii: "%"), i + 1 < close {
                switch format[i + 1] {
                case UInt8(ascii: "f"): pattern.appendDecimal(Int(now.nanoseconds / 1000), width: 6)
                case UInt8(ascii: "s"): pattern.appendDecimal(Int(now.seconds))
                case UInt8(ascii: "Z"): pattern.append("UTC")
                case UInt8(ascii: "z"): pattern.append("+0000")
                case UInt8(ascii: "%"): pattern.append("%%")
                default:
                    pattern.append(format[i])
                    i += 1
                    continue
                }
                i += 2
            } else {
                pattern.append(format[i])
                i += 1
            }
        }
        if !pattern.isEmpty {
            pattern.append(0)
            var seconds = Int(now.seconds)
            var parts = unsafe tm()
            // Both point to locals for the call's duration.
            _ = unsafe gmtime_r(&seconds, &parts)
            var buffer = [UInt8](repeating: 0, count: 256)
            let written = buffer.withUnsafeMutableBytes { output in
                pattern.withUnsafeBytes { input in
                    // `input` ends in NUL, and `strftime` writes at most `output.count` bytes.
                    unsafe strftime(output.baseAddress!.assumingMemoryBound(to: CChar.self), output.count, input.baseAddress!.assumingMemoryBound(to: CChar.self), &parts)
                }
            }
            out += buffer[..<written]
        }
        return close + 1
    }
}

private func equals(_ bytes: ArraySlice<UInt8>, _ text: StaticString) -> Bool {
    // The buffer is the literal's own, static.
    bytes.count == text.utf8CodeUnitCount && text.withUTF8Buffer { unsafe bytes.elementsEqual($0) }
}

private func matches(_ bytes: [UInt8], at index: Int, _ text: StaticString) -> Bool {
    index + text.utf8CodeUnitCount <= bytes.count && equals(bytes[index..<(index + text.utf8CodeUnitCount)], text)
}

private func sameName(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> Bool {
    a.count == b.count && a.elementsEqual(b) { x, y in (x &- 0x41 < 26 ? x | 0x20 : x) == (y &- 0x41 < 26 ? y | 0x20 : y) }
}

/// What a JSON string has between its quotes for `text`.
func appendJSON(_ text: some RandomAccessCollection<UInt8>, lowercased: Bool = false, to output: inout [UInt8]) {
    let text = ArraySlice(text)
    var index = text.startIndex
    while index < text.endIndex {
        let byte = text[index]
        let escape: UInt8 = switch byte {
        case UInt8(ascii: "\\"), UInt8(ascii: "\""): byte
        case 0x08: UInt8(ascii: "b")
        case 0x0C: UInt8(ascii: "f")
        case 0x0A: UInt8(ascii: "n")
        case 0x0D: UInt8(ascii: "r")
        case 0x09: UInt8(ascii: "t")
        default: 0
        }
        if escape != 0 {
            output += [UInt8(ascii: "\\"), escape]
        } else if byte >= 0x80, let length = utf8Length(text[index...]) {
            output += text[index..<(index + length)]
            index += length
            continue
        } else if byte < 32 || byte >= 0x80 {
            output += [UInt8]("\\u00".utf8)
            for digit in [byte >> 4, byte & 15] { output.append(digit < 10 ? 0x30 &+ digit : 0x57 &+ digit) }
        } else {
            output.append(lowercased && byte &- 0x41 < 26 ? byte | 0x20 : byte)
        }
        index += 1
    }
}

/// The length of the UTF-8 sequence `bytes` starts with, or `nil`.
private func utf8Length(_ bytes: ArraySlice<UInt8>) -> Int? {
    var iterator = bytes.prefix(4).makeIterator()
    var decoder = UTF8()
    guard case let .scalarValue(scalar) = decoder.decode(&iterator) else { return nil }
    return UTF8.width(scalar)
}
