internal import Darwin

/// Which of curl's data options a value was given to.
public enum DataOption: Sendable {
    case data, ascii, raw, binary, urlEncode, json

    /// How a message calls it.
    var name: String {
        switch self {
        case .data: "-d"
        case .ascii: "--data-ascii"
        case .raw: "--data-raw"
        case .binary: "--data-binary"
        case .urlEncode: "--data-urlencode"
        case .json: "--json"
        }
    }
}

/// A data option's file that can't be read.
public struct DataFileError: Error, Sendable, Equatable {
    public var name: [UInt8]
    var path: String { String(decoding: name, as: UTF8.self) }
    /// `Failed to open NAME`.
    public var message: String { "Failed to open " + String(decoding: name, as: UTF8.self) }
}

/// The bytes `-d` and its companions make: a body, or with `-G` a query.
public struct PostData: Sendable {
    public private(set) var bytes: [UInt8] = []
    /// A data option was given, even an empty one: the request is a POST.
    public private(set) var isGiven = false
    /// `--json` was used: it implies `Content-Type` and `Accept`.
    public private(set) var isJSON = false

    public init() {}

    /// - Throws: ``DataFileError`` for an `@file` that can't be read.
    public mutating func append(_ option: DataOption, _ value: [UInt8]) throws(DataFileError) {
        var piece: [UInt8]
        if option == .urlEncode {
            piece = try Self.urlEncoded(value)
        } else if option != .raw, value.first == 0x40 {
            piece = try DataFile.read(value[1...])
            // `-d @file` drops line ends and NULs.
            if option == .data || option == .ascii { piece.removeAll { $0 == 0x0D || $0 == 0x0A || $0 == 0 } }
        } else {
            piece = value
        }
        if option == .json {
            isJSON = true
        } else if !bytes.isEmpty {
            bytes.append(0x26)
        }
        isGiven = true
        if bytes.isEmpty { bytes = piece } else { bytes += piece }
    }

    /// `--data-urlencode`'s five forms: `content`, `=content`, `name=content`, `@file`, `name@file`.
    static func urlEncoded(_ value: [UInt8]) throws(DataFileError) -> [UInt8] {
        var out: [UInt8] = []
        let content: [UInt8]
        if let separator = value.firstIndex(of: 0x3D) ?? value.firstIndex(of: 0x40) {
            if separator > 0 {
                out += value[..<separator]
                out.append(0x3D)
            }
            let rest = value[(separator + 1)...]
            content = value[separator] == 0x40 ? try DataFile.read(rest) : Array(rest)
        } else {
            content = value
        }
        PercentEncoding.appendForm(content, to: &out)
        return out
    }
}

/// `--url-query`'s values, joined with `&`.
public struct QueryData: Sendable {
    /// `nil` until the option is given.
    public private(set) var bytes: [UInt8]?

    public init() {}

    /// `+text` as it is; otherwise as `--data-urlencode`.
    ///
    /// - Throws: ``DataFileError`` for a file that can't be read.
    public mutating func append(_ value: [UInt8]) throws(DataFileError) {
        let piece = value.first == 0x2B ? Array(value.dropFirst()) : try PostData.urlEncoded(value)
        if bytes == nil {
            bytes = piece
        } else {
            bytes?.append(0x26)
            bytes? += piece
        }
    }
}

public enum PercentEncoding {
    /// As ``appendForm(_:to:)``, but a space is `%20`: a part of a path.
    static func append(_ content: [UInt8], to out: inout [UInt8]) {
        var form: [UInt8] = []
        appendForm(content, to: &form)
        // A plus of the content's own is `%2B` there.
        for byte in form {
            if byte == 0x2B { out.append("%20") } else { out.append(byte) }
        }
    }

    /// Letters, digits, and `-._~` as they are, a space as `+`, the rest as `%XX` with capital digits.
    public static func appendForm(_ content: [UInt8], to out: inout [UInt8]) {
        out.reserveCapacity(out.count + content.count)
        for byte in content {
            if (byte | 0x20) &- 0x61 < 26 || byte &- 0x30 < 10 || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E {
                out.append(byte)
            } else if byte == 0x20 {
                out.append(0x2B)
            } else {
                out.append(0x25)
                out.append(hexDigit(byte >> 4))
                out.append(hexDigit(byte & 15))
            }
        }
    }

    private static func hexDigit(_ value: UInt8) -> UInt8 { value < 10 ? 0x30 &+ value : 0x37 &+ value }
}

enum DataFile {
    /// All of the file `name`, or of standard input for `-`.
    static func read(_ name: ArraySlice<UInt8>) throws(DataFileError) -> [UInt8] {
        let isStandardInput = name.elementsEqual([0x2D])
        var path = Array(name)
        path.append(0)
        // `path` ends in NUL.
        let descriptor = isStandardInput ? STDIN_FILENO : path.withUnsafeBytes { unsafe open($0.baseAddress!.assumingMemoryBound(to: CChar.self), O_RDONLY | O_CLOEXEC) }
        guard descriptor >= 0 else { throw DataFileError(name: Array(name)) }
        defer { if !isStandardInput { close(descriptor) } }
        var status = stat()
        // A live descriptor and a local to fill.
        let size = unsafe fstat(descriptor, &status) == 0 ? Int(status.st_size) : 0
        // One byte past a file's size finds its end without growing.
        var contents = [UInt8](repeating: 0, count: max(size + 1, 16 << 10))
        var count = 0
        while true {
            if count == contents.count { contents += repeatElement(0, count: count) }
            let got = contents.withUnsafeMutableBytes { buffer in
                // The room after `count` bytes, inside the buffer.
                unsafe Darwin.read(descriptor, buffer.baseAddress! + count, buffer.count - count)
            }
            if got == 0 { break }
            if got < 0 {
                if errno == EINTR { continue }
                throw DataFileError(name: Array(name))
            }
            count += got
        }
        contents.removeLast(contents.count - count)
        return contents
    }
}
