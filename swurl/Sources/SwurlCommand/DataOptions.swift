internal import Bytes
internal import Darwin
internal import FileBytes
internal import HTTPBytes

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
        var content = value
        if let separator = value.firstIndex(of: 0x3D) ?? value.firstIndex(of: 0x40) {
            if separator > 0 {
                out += value[..<separator]
                out.append(0x3D)
            }
            let rest = value[(separator + 1)...]
            content = value[separator] == 0x40 ? try DataFile.read(rest) : Array(rest)
        }
        HTTPPercentEncoding.append(content.span.bytes, spacesAsPlus: true, to: &out)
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

enum DataFile {
    /// All of the file `name`, or of standard input for `-`.
    static func read(_ name: ArraySlice<UInt8>) throws(DataFileError) -> [UInt8] {
        // (However much there is: it's what the user wants sent.)
        guard let contents = contents(of: Array(name), maximumByteCount: .max) else { throw DataFileError(name: Array(name)) }
        return contents
    }
}
