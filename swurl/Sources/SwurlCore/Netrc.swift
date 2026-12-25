internal import Bytes
public import BytesCrypto
internal import Darwin
internal import FileBytes
internal import HTTPBytes

/// A user's name and password for a server. The password is one, cleared when the last copy of this goes: the options, the connections it opened, and
/// what's kept of them all have the same.
public struct Credentials: Sendable, Equatable {
    public var user: [UInt8]
    public var password: SecretBytes

    public init(user: [UInt8], password: SecretBytes) {
        self.user = user
        self.password = password
    }
}

/// `-n`, `--netrc-optional`, `--netrc-file`: where names and passwords are looked up, host by host.
public struct NetrcOptions: Sendable, Equatable {
    public var path: [UInt8]
    /// What a URL says comes first, and no file is no failure.
    public var isOptional = false

    public init(path: [UInt8], isOptional: Bool = false) {
        self.path = path
        self.isOptional = isOptional
    }
}

/// A `.netrc` file, read as curl does: words between blanks, `"…"` keeping some together, lines starting with `#` left out.
package enum Netrc {
    package enum Failure: Error, Equatable { case missingFile, syntax }

    /// curl's limits: a line's, and the file's.
    private static let maximumLineByteCount = 16 << 10
    private static let maximumByteCount = 128 << 10

    /// The file's text without its comments; empty for a folder.
    static func read(_ path: [UInt8]) throws(Failure) -> SecretBytes {
        guard let file = try? FileDescriptorOwner(opening: path, O_RDONLY) else { throw .missingFile }
        var text: [UInt8] = []
        defer { secureZero(&text) }
        do {
            try FileIO.readAll(file.descriptor, limit: maximumByteCount, maximumLineByteCount: maximumLineByteCount, into: &text)
        } catch { throw error == .isDirectory ? .missingFile : .syntax }
        var kept = withoutComments(text)
        return SecretBytes(clearing: &kept)
    }

    private static func withoutComments(_ text: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(text.count + 1)
        for line in text.split(separator: 0x0A, omittingEmptySubsequences: false) where line.first(where: { $0 != 0x20 && $0 != 0x09 }) != UInt8(ascii: "#") {
            result.append(contentsOf: line)
            result.append(0x0A)
        }
        return result
    }

    /// What `text` has for `host`: for `user`, if there's one, and else whoever comes first. `nil` if nothing.
    package static func credentials(for host: RawSpan, user: [UInt8]?, in text: SecretBytes) throws(Failure) -> Credentials? {
        try text.withBytes { text throws(Failure) in try credentials(for: host, user: user, in: text) }
    }

    private static func credentials(for host: RawSpan, user: [UInt8]?, in text: RawSpan) throws(Failure) -> Credentials? {
        var words = Words(text: text)
        var matches = false, login: [UInt8]?, password: SecretBytes?
        /// The entry's end: whether it's the one.
        func found() -> Credentials? {
            guard matches else { return nil }
            if let login, let user, !user.isEmpty {
                guard login == user, let password else { return nil }
                return Credentials(user: user, password: password)
            }
            guard login != nil || password != nil else { return nil }
            return Credentials(user: user.flatMap { $0.isEmpty ? nil : $0 } ?? login ?? [], password: password ?? SecretBytes(copying: RawSpan()))
        }
        while let word = try words.next() {
            switch Keyword(word) {
            case .machine:
                if let credentials = found() { return credentials }
                (login, password) = (nil, nil)
                let name = try words.next()?.text ?? []
                matches = host.equalsIgnoringASCIICase(name.span.bytes)
            case .default:
                if let credentials = found() { return credentials }
                (matches, login, password) = (true, nil, nil)
            case .macro:
                if let credentials = found() { return credentials }
                (matches, login, password) = (false, nil, nil)
                words.skipToEmptyLine()
            case .login:
                let value = try words.next()
                if matches, let value { login = value.text }
            case .password:
                guard var value = try words.next() else { break }
                // (Another host's too: cleared, if nobody wants it.)
                let secret = SecretBytes(clearing: &value.text)
                if matches { password = secret }
            case .account: _ = try words.next()
            case nil: break
            }
        }
        return found()
    }

    private enum Keyword {
        case machine, `default`, login, password, account, macro

        /// (In quotes, a word is only itself.)
        init?(_ word: Words.Word) {
            guard !word.isQuoted else { return nil }
            switch String(decoding: word.text, as: UTF8.self).lowercased() {
            case "machine": self = .machine
            case "default": self = .default
            case "login": self = .login
            case "password": self = .password
            case "account": self = .account
            case "macdef": self = .macro
            default: return nil
            }
        }
    }

    private struct Words: ~Escapable {
        typealias Word = (text: [UInt8], isQuoted: Bool)

        let text: RawSpan
        private var position = 0

        @_lifetime(copy text)
        init(text: RawSpan) { self.text = text }

        private func character(_ index: Int) -> UInt8 { text.byte(at: index) }

        private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }

        mutating func next() throws(Failure) -> Word? {
            while position < text.byteCount, Self.isBlank(character(position)) { position += 1 }
            guard position < text.byteCount, character(position) != 0 else { return nil }
            guard character(position) == UInt8(ascii: "\"") else {
                let start = position
                while position < text.byteCount, !Self.isBlank(character(position)), character(position) != 0 { position += 1 }
                return ([UInt8](copying: text.extracting(start..<position)), false)
            }
            position += 1
            var word: [UInt8] = []
            // (Once, for all there can be of it: a password that grows leaves its beginnings behind.)
            word.reserveCapacity(quotedByteCount)
            while position < text.byteCount, character(position) != 0 {
                let byte = character(position)
                position += 1
                if byte == UInt8(ascii: "\"") { return (word, true) }
                guard byte == UInt8(ascii: "\\"), position < text.byteCount else {
                    word.append(byte)
                    continue
                }
                switch character(position) {
                case UInt8(ascii: "n"): word.append(0x0A)
                case UInt8(ascii: "r"): word.append(0x0D)
                case UInt8(ascii: "t"): word.append(0x09)
                case let other: word.append(other)
                }
                position += 1
            }
            // (A quote that doesn't close.)
            secureZero(&word)
            throw .syntax
        }

        /// How much there is up to the quote that closes, or the end.
        private var quotedByteCount: Int {
            var end = position
            while end < text.byteCount, character(end) != UInt8(ascii: "\"") { end += character(end) == UInt8(ascii: "\\") ? 2 : 1 }
            return Swift.min(end, text.byteCount) - position
        }

        /// A macro's end.
        mutating func skipToEmptyLine() {
            while position < text.byteCount {
                let byte = character(position)
                position += 1
                guard byte == 0x0A else { continue }
                while position < text.byteCount, character(position) == 0x0D { position += 1 }
                if position < text.byteCount, character(position) == 0x0A { return }
            }
        }
    }
}
