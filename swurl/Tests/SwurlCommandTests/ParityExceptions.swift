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
                                            "--socks5, GSSAPI"]),
        Exception(reason: "curl ignores a --connect-to it can't use; here it's a mistake (2)",
                  parts: [.requests, .connections, .output, .messages, .exitCode], names: ["a bad --connect-to"]),
        Exception(reason: "curl asks a proxy whose nonces are always stale until it has read 5,000 fields; swurl ten times",
                  parts: [.requests, .output, .messages, .exitCode], names: ["a proxy whose nonces are always stale"]),
        Exception(reason: "blanks around a URL in a file, and a CR at its end, aren't part of it; to curl they are, and the URL is a bad one",
                  parts: [.requests, .connections, .messages, .files, .exitCode], names: ["--url @FILE, blanks around", "--url @FILE, CR LF"]),
        Exception(reason: "a bad URL in a file fails alone, as one on the command line does; curl leaves those after it", parts: [.requests, .connections, .messages, .files, .exitCode],
                  names: ["--url @FILE, a bad URL in it"]),
        Exception(reason: "-o - is standard output, for a URL from a file too; curl makes a file of that name", parts: [.output, .files], names: ["--url @FILE, -o -"]),
        Exception(reason: "a file of options is read whole before the first of them counts; of standard input curl leaves the rest to url = @-",
                  parts: [.requests, .connections, .messages, .files, .exitCode], names: ["url = @- after -K -"]),
        // Requests.
        Exception(reason: "after a 417 curl sometimes takes a new connection; swurl keeps the first", parts: [.requests, .connections], names: ["Expect refused with 417", "-Z, Expect refused"],
                  isOccasional: true),
        Exception(reason: "a field the server refuses isn't sent again: the second 417 is its answer; curl asks fifty times and gives up (47)",
                  parts: [.requests, .messages, .exitCode], names: ["one's own Expect, always refused"]),
        Exception(reason: "the same: curl sends it once more, and now and then (once in some fifty runs) finds the connection reset", parts: [.requests, .output, .messages, .exitCode],
                  names: ["one's own Expect, refused once"], isOccasional: true),
        Exception(reason: "curl shows its meter, -s or not, once -T . has nothing to send for a while", parts: .messages, names: ["-T . from a named pipe"], isOccasional: true),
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
        Exception(reason: "a connection keeps the service its packets ask for: another --ip-tos takes another; libcurl never hears of the option, and uses the one there is",
                  parts: [.requests, .connections], names: ["--ip-tos, then another", "--ip-tos, then none"]),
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
                  parts: [.output, .messages, .exitCode], names: ["gzip and something after", "deflate and something after", "Brotli and something after"]),
        Exception(reason: "zlib's words for damaged data, and %{size_download} counting what came rather than what was decoded",
                  parts: [.output, .messages], names: ["gzip with a wrong sum", "not gzip", "not deflate", "not zstd"]),
        Exception(reason: "a folded field's fold, or the blanks before a colon, become as many spaces, in place", parts: .output,
                  names: ["a folded field"]),
        Exception(reason: "HTTP/1.2 and later are HTTP/1.1 to a client that knows no more (RFC 9110 §6.2)",
                  parts: [.output, .messages, .exitCode], names: ["HTTP/1.2"]),
        Exception(reason: "curl takes a chunk size of any length if it starts with zeros; more than 15 digits are refused here",
                  parts: [.output, .messages, .exitCode], names: ["a chunk size with too many digits"]),
        Exception(reason: "%{size_header} counts the whole head, which was read when a coding in it was refused",
                  parts: .output, names: ["six codings"]),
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
        Exception(reason: "a chunk's size is followed by a blank or a semicolon, or it isn't one; and a NUL or a lone carriage return may end the line for someone else",
                  parts: [.output, .messages, .exitCode], names: ["a chunk size with a letter after it", "a chunk size with a carriage return after it", "a chunk size with a NUL after it"]),
        Exception(reason: "nothing more is asked on a connection whose chunk sizes RFC 9112 doesn't allow", parts: [.requests, .connections, .output], names: ["another request after a loose chunk size"]),
        Exception(reason: "a trailer may be as long as all of them; curl has no room for one over 4,093 bytes, and says that it's out of memory", parts: [.messages, .exitCode],
                  names: ["a trailer of 5 KB"]),
        Exception(reason: "it's the trailers that are too large, not the head", parts: .messages, names: ["400 KB of trailers"]),
        Exception(reason: "one size's line may have 4 KB of extensions: it's read from its start again with each piece that comes", parts: [.output, .messages, .exitCode],
                  names: ["a chunk size with 5 KB of extensions"]),
        // International names.
        Exception(reason: "a URL has its name in DNS' form from the start; curl shows what was typed, and refers to it", parts: [.output], names: ["international: what was typed, shown"]),
        Exception(reason: "the same", parts: .requests, names: ["international: a redirect, and who refers"]),
        Exception(reason: "the same words as for any other character that's in no name", parts: .messages, names: ["international: a character no name has"]),
        Exception(reason: "names are UTF-8 whatever the locale says", parts: [.requests, .connections, .output, .messages, .exitCode], names: ["international: a name, in the C locale"]),
        // Negotiate.
        Exception(reason: "without a ticket --anyauth goes on to what else the server takes; curl then asks again without anything", parts: .requests,
                  names: ["--anyauth, Negotiate and Basic, without a ticket"]),
        Exception(reason: "a token is for the origin that was asked first, whatever else goes along: it may be the user's to act with", parts: .requests, names: ["--negotiate --location-trusted"]),
        // WebSockets.
        Exception(reason: "what a Close says is no message, and a Close is answered (RFC 6455 §5.5.1); curl writes its code and words out, and only hangs up",
                  parts: [.requests, .output], names: ["ws: and a Close", "ws: pings", "ws: -T and an echo"]),
        Exception(reason: "the same of one without a code", parts: .requests, names: ["ws: an empty Close"]),
        Exception(reason: "the server's answer to the key is looked at (RFC 6455 §4.1)", parts: [.output, .messages, .exitCode], names: ["ws: a wrong Accept", "ws: no Accept"]),
        Exception(reason: "what a pong says is no message either, of which curl writes it into the middle", parts: .output, names: ["ws: fragments, and a pong between them"]),
        Exception(reason: "the server is told what it did wrong (RFC 6455 §7.1.7)", parts: .requests, names: ["ws: masked", "ws: a fragment of nothing"]),
        Exception(reason: "text must be UTF-8 (RFC 6455 §8.1)", parts: [.requests, .output, .messages, .exitCode], names: ["ws: text that isn't UTF-8"]),
        Exception(reason: "the same; and curl tells the byte, or the kind", parts: [.requests, .messages], names: ["ws: a reserved bit", "ws: an unknown opcode", "ws: a message within another"]),
        Exception(reason: "{ [1 bytes data] for a message of one byte; curl counts its frame's header too", parts: .messages, names: ["ws: -v"]),
        Exception(reason: "curl leaves -b out without a word, which a server may go by", parts: .requests, names: ["ws: -b"]),
        Exception(reason: "a 401 that says how to ask is answered, as for http:; to curl it's a refusal", parts: [.requests, .connections, .output, .messages, .exitCode], names: ["ws: --digest"]),
        // Files and messages.
        Exception(reason: "curl makes the folders for a response that -f then refuses", parts: .files, names: ["--create-dirs of a 404 with -f"]),
        Exception(reason: "curl shows its meter for -T . in spite of -s", parts: .messages, names: ["-T ."]),
    ]

    private static let exceptionsByName = Dictionary(uniqueKeysWithValues: exceptions.flatMap { exception in exception.names.map { ($0, exception) } })

    /// Why the case may differ, and in what.
    var exception: Exception? { Self.exceptionsByName[name] }
}
