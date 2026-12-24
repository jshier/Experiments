/// Where swurl differs from curl on purpose, or where the difference does nobody harm: the only differences ``Parity/check()`` lets
/// pass. A case listed here must differ in exactly these parts, so an entry can't outlive its reason.
extension Parity {
    struct Exception: Sendable {
        var reason: String
        var parts: Parts
        var names: [String]
        /// curl doesn't do the same each time: sometimes there's no difference.
        var isOccasional = false
    }

    static let exceptions: [Exception] = [
        Exception(reason: "a head cut off midway is an error here (56); curl exits 0, showing nothing",
                  parts: [.messages, .exitCode], names: ["a head cut off"]),
        // The command line.
        Exception(reason: "other words for a command line that can't be read, with the same exit code",
                  parts: .messages, names: ["-C with -r", "--proto-default, unknown", "--next with a combination that can't be",
                                            "standard input through a 307", "--anyauth, -T -", "--socks5, GSSAPI", "standard input to a kept connection that dies"]),
        Exception(reason: "curl ignores a --connect-to it can't use; here it's a mistake (2)",
                  parts: [.requests, .connections, .output, .messages, .exitCode], names: ["a bad --connect-to"]),
        Exception(reason: "curl asks a proxy whose nonces are always stale until it has read 5,000 fields; swurl ten times",
                  parts: [.requests, .output, .messages, .exitCode], names: ["a proxy whose nonces are always stale"]),
        // Requests.
        Exception(reason: "after a 417 curl sometimes takes a new connection; swurl keeps the first", parts: [.requests, .connections], names: ["Expect refused with 417", "-Z, Expect refused"],
                  isOccasional: true),
        Exception(reason: "HTTP's dates have four digits for a year", parts: .requests, names: ["-z 'Sep 1 12345'"]),
        Exception(reason: "curl drops --url-query when -G is there too", parts: .requests, names: ["--url-query with -G and -d"]),
        Exception(reason: "curl sends a carriage return from the file inside the head", parts: .requests, names: ["-H from a file"]),
        Exception(reason: "curl speaks HTTP/1.0 to a server that did", parts: .requests, names: ["HTTP/1.0 kept alive"]),
        Exception(reason: "curl uploads a folder as an empty file", parts: [.output, .messages, .exitCode], names: ["-T a folder"]),
        Exception(reason: "curl shows the 417 and stops, with exit code 0, when its connection is closed; here the request is made again",
                  parts: [.requests, .connections], names: ["Expect refused with 417 and a close"]),
        // Connections.
        Exception(reason: "a connection with bytes left over isn't used again; curl drops them and goes on",
                  parts: [.requests, .connections, .output], names: ["bytes after a chunked body"]),
        Exception(reason: "one connection serves two names that --connect-to leads to one address (without TLS there's nothing to tell them apart)",
                  parts: [.requests, .connections], names: ["--connect-to, any host"]),
        // Responses.
        Exception(reason: "a head that's refused is no response: %{http_code} stays 000, and nothing of it is shown",
                  parts: .output, names: [
                      "two lengths", "a list of lengths", "a length that isn't a number", "a negative length", "a length with a plus", "an empty length",
                      "a field without a colon", "a carriage return in a field",
                  ]),
        Exception(reason: "the same, in other words", parts: [.output, .messages], names: ["a NUL in a field"]),
        Exception(reason: "curl reads three digits of a status and lets the rest be", parts: [.output, .messages, .exitCode], names: ["a status of four digits"]),
        Exception(reason: "curl takes HTTP/3.1 on a TCP connection", parts: [.output, .messages, .exitCode], names: ["HTTP/3.1"]),
        Exception(reason: "every member of a gzip body is decoded (RFC 1952); curl fails after the first (23)",
                  parts: [.output, .messages, .exitCode], names: ["two gzip members"]),
        Exception(reason: "damaged data is refused before any of it is shown, and with 61 rather than 23",
                  parts: [.output, .messages, .exitCode], names: ["gzip and something after"]),
        Exception(reason: "zlib's words for damaged data, and %{size_download} counting what came rather than what was decoded",
                  parts: [.output, .messages], names: ["gzip with a wrong sum", "not gzip", "not deflate", "not zstd"]),
        Exception(reason: "a folded field's fold, or the blanks before a colon, become as many spaces, in place", parts: .output,
                  names: ["a folded field"]),
        Exception(reason: "HTTP/1.2 and later are HTTP/1.1 to a client that knows no more (RFC 9110 §6.2)",
                  parts: [.output, .messages, .exitCode], names: ["HTTP/1.2"]),
        Exception(reason: "curl takes a chunk size of any length if it starts with zeros; more than 15 digits are refused here",
                  parts: [.output, .messages, .exitCode], names: ["a chunk size with too many digits"]),
        Exception(reason: "%{size_header} counts the whole head, which was read when a coding in it was refused; and at most two content codings",
                  parts: [.output, .messages], names: ["six codings"]),
        Exception(reason: "%{size_header} counts the whole head, which was read when a coding in it was refused", parts: .output, names: ["Transfer-Encoding: gzip, chunked"]),
        Exception(reason: "%{size_download} counts what came, as it does for the content's codings; curl counts what a transfer coding decodes to", parts: .output,
                  names: ["--tr-encoding: gzip, chunked", "--tr-encoding: two fields", "--tr-encoding: x-gzip", "--tr-encoding: to the end", "--tr-encoding: twice",
                          "--tr-encoding: content's too", "--tr-encoding: content's left alone"]),
        Exception(reason: "zlib's words for damaged data", parts: .messages, names: ["--tr-encoding: gzip, chunked, nowhere"]),
        Exception(reason: "--raw gives what came; curl, asked for both, tries to decompress the chunks' framing", parts: [.output, .messages, .files, .exitCode], names: ["--tr-encoding --raw"]),
        Exception(reason: "%{size_header} counts the whole head", parts: .output, names: ["an unknown transfer coding"]),
        Exception(reason: "how much had come when it was refused", parts: .messages, names: ["a head of 400 KB", "-J over a file"]),
        Exception(reason: "a file of Set-Cookie lines without domains matches no host, as curl's manual says; its code sends them to addresses",
                  parts: .requests, names: ["-b from a file of headers"]),
        // Files and messages.
        Exception(reason: "curl makes the folders for a response that -f then refuses", parts: .files, names: ["--create-dirs of a 404 with -f"]),
        Exception(reason: "curl shows its meter for -T . in spite of -s", parts: .messages, names: ["-T ."]),
    ]

    private static let exceptionsByName = Dictionary(uniqueKeysWithValues: exceptions.flatMap { exception in exception.names.map { ($0, exception) } })

    /// Why the case may differ, and in what.
    var exception: Exception? { Self.exceptionsByName[name] }
}
