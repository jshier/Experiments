internal import Bytes
internal import Darwin
internal import FileBytes
internal import HTTPBytes

/// The form of `-F` and `--form-string`, by curl 8.24's rules: fields as given on the command line, then the
/// `multipart/form-data` body they make, laid out without reading its files.
///
/// ```swift
/// var form = MultipartForm()
/// try form.add(Array("picture=@me.png;type=image/png".utf8))
/// let body = try form.body()
/// // Content-Type: body.contentType, Content-Length: body.byteCount, then each of body.segments
/// ```
public struct MultipartForm: Sendable {
    /// `--form-escape`: names in quotes escape `"` and `\` with a backslash, instead of `"`, CR, and LF as `%22`, `%0D`,
    /// and `%0A`.
    public var escapesWithBackslash = false
    /// What curl warns about, one line each, without its `Warning: `.
    public private(set) var warnings: [[UInt8]] = []

    /// Every part, a group (`name=(`, or several files) before those in it; the first is the form.
    private var parts = [Part(content: .group)]
    /// The groups being filled, the form first.
    private var open = [0]

    /// The deepest a group can be, the form included.
    static let maximumDepth = 40

    private struct Part: Sendable {
        var content: Content
        /// The parts of a group: indices in `parts`.
        var children: [Int] = []
        var name: [UInt8]?
        var filename: [UInt8]?
        var type: [UInt8]?
        var encoder: [UInt8]?
        var headers: [[UInt8]] = []
    }

    private enum Content: Sendable {
        case bytes([UInt8])
        /// `path` is `-` for standard input. An upload (`@`) has a file name, a field from a file (`<`) none.
        case file(path: [UInt8], isUpload: Bool)
        case group
    }

    public init() {}

    /// Whether nothing was added.
    public var isEmpty: Bool { parts.count == 1 }

    // MARK: Fields

    /// Adds the field of `-F ARGUMENT`, or of `--form-string ARGUMENT` when `isLiteral`: then all after the first `=` is
    /// the value.
    ///
    /// - Throws: `.failedInitialization` (curl's exit code 2) for an argument without `=`, `=)` without its `=(`, and a
    ///   file of headers with a line past 8 KB.
    public mutating func add(_ argument: [UInt8], isLiteral: Bool = false) throws(TransferError) {
        guard let equals = argument.firstIndex(of: UInt8(ascii: "=")) else {
            warnings.append(Array("Illegally formatted input field".utf8))
            throw Self.badUse
        }
        let name = equals > 0 ? Array(argument[..<equals]) : nil
        var parser = FieldParser(argument, from: equals + 1)
        let group = open[open.count - 1]

        if isLiteral {
            append(Part(content: .bytes(Array(argument[(equals + 1)...])), name: name), to: group)
            return
        }
        switch parser.byte {
        case UInt8(ascii: "("):
            let field = try parser.field(endingAt: nil)
            warn(field, allowsFilename: false, allowsEncoder: false)
            open.append(append(Part(content: .group, name: name, type: field.type, headers: field.headers), to: group))
        case UInt8(ascii: ")") where name == nil && argument.count == equals + 2:
            guard open.count > 1 else {
                warnings.append(Array("no multipart to terminate".utf8))
                throw Self.badUse
            }
            open.removeLast()
        case UInt8(ascii: "@"):
            // One file is a part; several are a group, which has the name.
            var files: [Part] = []
            repeat {
                parser.position += 1
                let field = try parser.field(endingAt: UInt8(ascii: ","))
                warn(field)
                files.append(Part(content: .file(path: field.value, isUpload: true), filename: field.filename, type: field.type,
                                  encoder: field.encoder, headers: field.headers))
            } while parser.byte == UInt8(ascii: ",")
            if files.count == 1 {
                files[0].name = name
                append(files[0], to: group)
            } else {
                let several = append(Part(content: .group, name: name), to: group)
                for file in files {
                    append(file, to: several)
                }
            }
        case UInt8(ascii: "<"):
            parser.position += 1
            let field = try parser.field(endingAt: nil)
            warn(field, allowsFilename: false)
            append(Part(content: .file(path: field.value, isUpload: false), name: name, type: field.type, encoder: field.encoder,
                        headers: field.headers), to: group)
            warnOfRest(parser)
        default:
            let field = try parser.field(endingAt: nil)
            warn(field)
            append(Part(content: .bytes(field.value), name: name, filename: field.filename, type: field.type, encoder: field.encoder,
                        headers: field.headers), to: group)
            warnOfRest(parser)
        }
    }

    @discardableResult
    private mutating func append(_ part: Part, to group: Int) -> Int {
        parts.append(part)
        parts[group].children.append(parts.count - 1)
        return parts.count - 1
    }

    private mutating func warn(_ field: FieldParser.Field, allowsFilename: Bool = true, allowsEncoder: Bool = true) {
        warnings.append(contentsOf: field.warnings)
        if !allowsFilename, let filename = field.filename { warnings.append(Array("Field filename not allowed here: ".utf8) + filename) }
        if !allowsEncoder, let encoder = field.encoder { warnings.append(Array("Field encoder not allowed here: ".utf8) + encoder) }
    }

    private mutating func warnOfRest(_ parser: FieldParser) {
        guard parser.byte != nil else { return }
        warnings.append(Array("garbage at end of field specification: ".utf8) + parser.argument[parser.position...])
    }

    private static var badUse: TransferError { TransferError(.failedInitialization, "option -F: is badly used here") }

    // MARK: The body

    /// The body, its files' sizes read. Standard input is read now, unless it's a file.
    ///
    /// - Parameter contentType: The value of the user's own `Content-Type` (`-H`), sent with the boundary added. Parts are
    ///   `form-data` only in `multipart/form-data`.
    /// - Throws: `.readError` for a file that isn't there; `.badArgument` for a line break in a name with
    ///   ``escapesWithBackslash``, or an unknown encoder; `.notBuiltIn` for `7bit`, `base64`, and `quoted-printable`;
    ///   `.tooLarge` for groups more than 40 deep.
    public func body(contentType: [UInt8]? = nil) throws(TransferError) -> MultipartBody {
        var layout = Layout(form: self)
        let given = contentType ?? Array("multipart/form-data".utf8)
        let boundary = Self.boundary()
        layout.body.contentType = given + Array("; boundary=".utf8) + boundary
        try layout.write(group: 0, boundary: boundary, disposition: Self.isFormData(given) ? "form-data" : "attachment", depth: 1)
        return layout.finished()
    }

    /// 24 dashes and 22 random letters and digits.
    private static func boundary() -> [UInt8] {
        var boundary = [UInt8](repeating: UInt8(ascii: "-"), count: 24)
        boundary.append(randomLettersAndDigits: 22)
        return boundary
    }

    private static func isFormData(_ type: [UInt8]) -> Bool {
        let formData: StaticString = "multipart/form-data"
        let count = formData.utf8CodeUnitCount
        guard type.count >= count, type.span.bytes.extracting(0..<count).equalsIgnoringASCIICase(formData) else { return false }
        return type.count == count || [0x09, 0x0A, 0x0D, 0x20, UInt8(ascii: ";")].contains(type[count])
    }

    /// The type of a file by its name's extension, by curl's list.
    static func type(ofFile name: [UInt8]) -> StaticString? {
        func ends(_ text: StaticString) -> Bool {
            let start = name.count - text.utf8CodeUnitCount
            return start >= 0 && name.span.bytes.extracting(droppingFirst: start).equalsIgnoringASCIICase(text)
        }
        if ends(".gif") { return "image/gif" }
        if ends(".jpg") || ends(".jpeg") { return "image/jpeg" }
        if ends(".png") { return "image/png" }
        if ends(".svg") { return "image/svg+xml" }
        if ends(".txt") { return "text/plain" }
        if ends(".htm") || ends(".html") { return "text/html" }
        if ends(".pdf") { return "application/pdf" }
        if ends(".xml") { return "application/xml" }
        return nil
    }

    /// A body being laid out.
    private struct Layout {
        let form: MultipartForm
        var body = MultipartBody()
        /// Where the bytes not yet in a segment start.
        var start = 0

        init(form: MultipartForm) { self.form = form }

        mutating func finished() -> MultipartBody {
            endBytes()
            return body
        }

        mutating func endBytes() {
            guard body.bytes.count > start else { return }
            body.segments.append(.bytes(start..<body.bytes.count))
            body.add(body.bytes.count - start)
            start = body.bytes.count
        }

        mutating func append(_ segment: MultipartBody.Segment, count: Int?) {
            endBytes()
            body.segments.append(segment)
            if let count { body.add(count) } else { body.byteCount = nil }
        }

        mutating func write(group: Int, boundary: [UInt8], disposition: StaticString, depth: Int) throws(TransferError) {
            guard depth <= MultipartForm.maximumDepth else { throw TransferError(.tooLarge, "A value or data field grew larger than allowed") }
            for (offset, child) in form.parts[group].children.enumerated() {
                body.bytes.append(ascii: offset == 0 ? "--" : "\r\n--")
                body.bytes.append(contentsOf: boundary)
                body.bytes.append(ascii: "\r\n")
                try write(part: form.parts[child], at: child, disposition: disposition, depth: depth)
            }
            body.bytes.append(ascii: form.parts[group].children.isEmpty ? "--" : "\r\n--")
            body.bytes.append(contentsOf: boundary)
            body.bytes.append(ascii: "--\r\n")
        }

        mutating func write(part: Part, at index: Int, disposition: StaticString, depth: Int) throws(TransferError) {
            let encoder: StaticString?
            do throws(TransferError) {
                encoder = try Self.encoder(part.encoder)
            } catch {
                // A missing file comes first, as in curl.
                if case let .file(path, _) = part.content, path != [UInt8(ascii: "-")], !FileIO.exists(path) { throw Self.unreadable(errno) }
                throw error
            }
            var filename = part.filename
            var guessed: [UInt8]?
            var boundary: [UInt8]?
            switch part.content {
            case .group:
                boundary = MultipartForm.boundary()
                guessed = Array("multipart/mixed".utf8)
            case .bytes:
                if let filename { guessed = Self.bytes(MultipartForm.type(ofFile: filename)) }
            case let .file(path, isUpload):
                if path.elementsEqual([UInt8(ascii: "-")]) {
                    if isUpload, filename == nil { filename = path }
                    if let filename { guessed = Self.bytes(MultipartForm.type(ofFile: filename)) }
                } else {
                    if isUpload, filename == nil { filename = Self.lastComponent(path) }
                    if let filename { guessed = Self.bytes(MultipartForm.type(ofFile: filename)) }
                    if guessed == nil { guessed = Self.bytes(MultipartForm.type(ofFile: path)) }
                    if guessed == nil, filename != nil { guessed = Array("application/octet-stream".utf8) }
                }
            }
            // Text without a file name is what a part is when nothing's said.
            if filename == nil, guessed == Array("text/plain".utf8) { guessed = nil }
            let type = part.type ?? Self.value(of: "content-type", in: part.headers) ?? guessed

            if Self.value(of: "content-disposition", in: part.headers) == nil {
                try writeDisposition(disposition, part: part, filename: filename, type: type)
            }
            if let type {
                body.bytes.append(ascii: "Content-Type: ")
                body.bytes.append(contentsOf: type)
                if let boundary {
                    body.bytes.append(ascii: "; boundary=")
                    body.bytes.append(contentsOf: boundary)
                }
                body.bytes.append(ascii: "\r\n")
            }
            if let encoder, Self.value(of: "content-transfer-encoding", in: part.headers) == nil {
                body.bytes.append(ascii: "Content-Transfer-Encoding: ")
                body.bytes.append(ascii: encoder)
                body.bytes.append(ascii: "\r\n")
            }
            for header in part.headers where Self.value(of: "content-type", in: [header]) == nil {
                body.bytes.append(contentsOf: header)
                body.bytes.append(ascii: "\r\n")
            }
            body.bytes.append(ascii: "\r\n")

            switch part.content {
            case let .bytes(bytes): body.bytes.append(contentsOf: bytes)
            case let .file(path, _): try write(file: path)
            case .group:
                let isFormData = type.map { MultipartForm.isFormData($0) } ?? false
                try write(group: index, boundary: boundary ?? [], disposition: isFormData ? "form-data" : "attachment", depth: depth + 1)
            }
        }

        mutating func writeDisposition(_ disposition: StaticString, part: Part, filename: [UInt8]?, type: [UInt8]?) throws(TransferError) {
            // An attachment is one by its name; without one the field would say nothing.
            if part.name == nil, filename == nil, disposition.utf8CodeUnitCount == 10 { return }
            body.bytes.append(ascii: "Content-Disposition: ")
            body.bytes.append(ascii: disposition)
            if let name = part.name { try writeQuoted("; name=\"", name) }
            if let filename { try writeQuoted("; filename=\"", filename) }
            body.bytes.append(ascii: "\r\n")
        }

        /// What a quoted name has as it is.
        private static let quotable = HTTPPercentEncoding.ByteSet("\n\r\"").inverted

        mutating func writeQuoted(_ label: StaticString, _ text: [UInt8]) throws(TransferError) {
            body.bytes.append(ascii: label)
            if form.escapesWithBackslash {
                for byte in text {
                    // Nothing a backslash can say: written as it is, it would start a header of its own.
                    guard byte != 0x0A, byte != 0x0D else { throw Self.badArgument }
                    if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") { body.bytes.append(UInt8(ascii: "\\")) }
                    body.bytes.append(byte)
                }
            } else {
                HTTPPercentEncoding.append(text.span.bytes, keeping: Self.quotable, to: &body.bytes)
            }
            body.bytes.append(UInt8(ascii: "\""))
        }

        mutating func write(file path: [UInt8]) throws(TransferError) {
            var status = stat()
            if path.elementsEqual([UInt8(ascii: "-")]) {
                let offset = lseek(STDIN_FILENO, 0, SEEK_CUR)
                // Safe: `status` outlives the call.
                if offset >= 0, unsafe fstat(STDIN_FILENO, &status) == 0, status.st_mode & S_IFMT == S_IFREG {
                    let count = max(Int(status.st_size) - Int(offset), 0)
                    if count > 0 { append(.standardInput(offset: Int(offset), count: count), count: count) }
                } else {
                    do { try FileIO.readAll(STDIN_FILENO, into: &body.bytes) } catch { throw Self.unreadable(error.errorNumber) }
                }
                return
            }
            // Safe: `path` is NUL-terminated, and both are valid for the call.
            let result = unsafe FileIO.withPath(path) { path in unsafe stat(path, &status) }
            guard result == 0 else { throw Self.unreadable(errno) }
            guard status.st_mode & S_IFMT != S_IFDIR else { throw Self.unreadable(EISDIR) }
            if status.st_mode & S_IFMT == S_IFREG {
                let count = Int(status.st_size)
                if count > 0 { append(.file(path: path, count: count), count: count) }
            } else {
                append(.stream(path: path), count: nil)
            }
        }

        static func unreadable(_ error: Int32) -> TransferError {
            TransferError(.readError, "Failed to open/read local data from file/application", systemError: error)
        }

        static var badArgument: TransferError { TransferError(.badArgument, "A libcurl function was given a bad argument") }

        /// The encoder's name: only those that leave the content alone.
        static func encoder(_ name: [UInt8]?) throws(TransferError) -> StaticString? {
            guard let name else { return nil }
            func isNamed(_ text: StaticString) -> Bool { name.span.bytes.equalsIgnoringASCIICase(text) }
            if isNamed("binary") { return "binary" }
            if isNamed("8bit") { return "8bit" }
            guard isNamed("7bit") || isNamed("base64") || isNamed("quoted-printable") else { throw badArgument }
            var message = "encoder="
            for byte in name {
                message.unicodeScalars.append(Unicode.Scalar(byte))
            }
            throw TransferError(.notBuiltIn, message + " isn't supported by swurl")
        }

        static func bytes(_ text: StaticString?) -> [UInt8]? {
            guard let text else { return nil }
            var bytes: [UInt8] = []
            bytes.append(ascii: text)
            return bytes
        }

        /// What follows the last `/`.
        static func lastComponent(_ path: [UInt8]) -> [UInt8] {
            guard let separator = path.lastIndex(where: { $0 == UInt8(ascii: "/") }) else { return path }
            return Array(path[(separator + 1)...])
        }

        /// The value of the first header `name` (lowercase).
        static func value(of name: StaticString, in headers: [[UInt8]]) -> [UInt8]? {
            let count = name.utf8CodeUnitCount
            for header in headers where header.count > count && header[count] == UInt8(ascii: ":") {
                guard header.span.bytes.extracting(0..<count).equalsIgnoringASCIICase(name) else { continue }
                return Array(header[(count + 1)...].drop { $0 == 0x20 })
            }
            return nil
        }
    }
}

/// A form's body: its bytes, and the files between them, which whoever sends it opens in turn.
public struct MultipartBody: Sendable {
    public enum Segment: Sendable, Equatable {
        /// A range of ``MultipartBody/bytes``.
        case bytes(Range<Int>)
        /// `count` bytes from the start of the file at `path`: its size when the body was made. Fewer now is
        /// `.readError`; more aren't sent.
        case file(path: [UInt8], count: Int)
        /// `count` bytes of standard input, a file, from `offset`.
        case standardInput(offset: Int, count: Int)
        /// What the file at `path` (a pipe, a device) gives until its end.
        case stream(path: [UInt8])
    }

    /// The value of the request's `Content-Type`.
    public internal(set) var contentType: [UInt8] = []
    /// Everything but the files: with a single segment (or none), the whole body.
    public internal(set) var bytes: [UInt8] = []
    /// The body, in order; none is empty but a stream perhaps.
    public internal(set) var segments: [Segment] = []
    /// The body's size, or `nil` with a stream in it (sent chunked).
    public internal(set) var byteCount: Int? = 0

    mutating func add(_ count: Int) {
        guard let total = byteCount else { return }
        byteCount = total + count
    }
}

/// The part of a `-F` argument after its `=`: a value, then `;type=`, `;filename=`, `;headers=`, and `;encoder=`.
private struct FieldParser {
    struct Field {
        var value: [UInt8] = []
        var type: [UInt8]?
        var filename: [UInt8]?
        var encoder: [UInt8]?
        var headers: [[UInt8]] = []
        var warnings: [[UInt8]] = []
    }

    let argument: [UInt8]
    var position: Int

    init(_ argument: [UInt8], from position: Int) {
        self.argument = argument
        self.position = position
    }

    /// The byte at `position`, or `nil` at the end.
    var byte: UInt8? { position < argument.count ? argument[position] : nil }

    /// Reads a field up to `end`, the argument's end, or a byte its type can't have.
    mutating func field(endingAt end: UInt8?) throws(TransferError) -> Field {
        var field = Field()
        // The type can hold parameters, after `;` like everything else: it goes on until a word known here.
        var type: Range<Int>?
        var isTypeOpen = false
        field.value = word(endingAt: end, &field)
        while byte == UInt8(ascii: ";") {
            position += 1
            skipBlanks()
            if !isTypeOpen, take("type=") {
                skipBlanks()
                let start = position
                while let byte, !Self.endsType(byte) {
                    position += 1
                }
                type = start..<position
                isTypeOpen = true
            } else if take("filename=") {
                isTypeOpen = false
                field.filename = word(endingAt: end, &field)
            } else if take("headers=") {
                isTypeOpen = false
                if byte == UInt8(ascii: "@") || byte == UInt8(ascii: "<") {
                    position += 1
                    let path = word(endingAt: end, &field)
                    try readHeaders(path, into: &field)
                } else {
                    let header = word(endingAt: end, &field)
                    field.headers.append(header)
                }
            } else if take("encoder=") {
                isTypeOpen = false
                field.encoder = word(endingAt: end, &field)
            } else if isTypeOpen, let start = type?.lowerBound {
                var last = position
                while let byte, byte != UInt8(ascii: ";"), byte != end {
                    position += 1
                    if !Self.isBlank(byte) { last = position }
                }
                type = start..<last
            } else {
                let unknown = word(endingAt: end, &field, trimmed: false)
                if !unknown.isEmpty { field.warnings.append(Array("skip unknown form field: ".utf8) + unknown) }
            }
        }
        if let type { field.type = Array(argument[type]) }
        return field
    }

    /// A word: in quotes (`\"` and `\\` escaped), or up to `;` or `end`, without the blanks around it.
    private mutating func word(endingAt end: UInt8?, _ field: inout Field, trimmed: Bool = true) -> [UInt8] {
        if trimmed { skipBlanks() }
        let start = position
        if byte == UInt8(ascii: "\"") {
            var word: [UInt8] = []
            position += 1
            while let byte {
                if byte == UInt8(ascii: "\\"), position + 1 < argument.count,
                   argument[position + 1] == UInt8(ascii: "\\") || argument[position + 1] == UInt8(ascii: "\"") {
                    word.append(argument[position + 1])
                    position += 2
                    continue
                }
                position += 1
                if byte == UInt8(ascii: "\"") {
                    var hasMore = false
                    while let byte = self.byte, byte != UInt8(ascii: ";"), byte != end {
                        hasMore = hasMore || !(Self.isBlank(byte) || byte >= 0x0A && byte <= 0x0D)
                        position += 1
                    }
                    if hasMore { field.warnings.append(Array("Trailing data after quoted form parameter".utf8)) }
                    return word
                }
                word.append(byte)
            }
            // No closing quote: the first one is part of the word.
            position = start
        }
        while let byte, byte != UInt8(ascii: ";"), byte != end {
            position += 1
        }
        var last = position
        while trimmed, last > start, Self.isBlank(argument[last - 1]) {
            last -= 1
        }
        return Array(argument[start..<last])
    }

    /// Adds the headers of a file: a line each, `#` starting a comment, a line after a space going on with the one before.
    private func readHeaders(_ path: [UInt8], into field: inout Field) throws(TransferError) {
        let file: FileDescriptorOwner
        do { file = try FileDescriptorOwner(opening: path, O_RDONLY) } catch {
            // Safe: `strerror`'s text is NUL-terminated and copied at once.
            let reason = unsafe String(cString: strerror(error.errorNumber))
            field.warnings.append(Array("Cannot read from ".utf8) + path + Array(": \(reason)".utf8))
            return
        }
        var contents: [UInt8] = []
        do { try FileIO.readAll(file.descriptor, limit: 1 << 26, maximumLineByteCount: 8191, into: &contents) } catch { throw Self.unreadableHeaders }
        for line in contents.split(separator: 0x0A) {
            guard line.count < 8191 else { throw Self.unreadableHeaders }
            guard let first = line.first(where: { !Self.isBlank($0) }), first != UInt8(ascii: "#") else { continue }
            var end = line.endIndex
            while end > line.startIndex, Self.isBlank(line[end - 1]) || line[end - 1] == 0x0D {
                end -= 1
            }
            guard end > line.startIndex else { continue }
            if line.first == 0x20, !field.headers.isEmpty {
                field.headers[field.headers.count - 1].append(contentsOf: line[..<end])
            } else {
                field.headers.append(Array(line[..<end]))
            }
        }
    }

    private static var unreadableHeaders: TransferError { TransferError(.failedInitialization, "Failed to read field headers") }

    private mutating func skipBlanks() {
        while let byte, Self.isBlank(byte) {
            position += 1
        }
    }

    /// Moves past `keyword` (lowercase) if it's next, in any case.
    private mutating func take(_ keyword: StaticString) -> Bool {
        let end = position + keyword.utf8CodeUnitCount
        guard end <= argument.count, argument.span.bytes.extracting(position..<end).equalsIgnoringASCIICase(keyword) else { return false }
        position = end
        return true
    }

    private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }

    /// Whether `byte` can't be in `type/subtype`.
    private static func endsType(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x0A, 0x0D, 0x20, UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "@"),
             UInt8(ascii: ","), UInt8(ascii: ";"), UInt8(ascii: ":"), UInt8(ascii: "\\"), UInt8(ascii: "\""), UInt8(ascii: "["),
             UInt8(ascii: "]"), UInt8(ascii: "?"), UInt8(ascii: "="): true
        default: false
        }
    }
}
