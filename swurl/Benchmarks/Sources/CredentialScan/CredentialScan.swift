import Bytes
import BytesCrypto
import BytesSecretScan
import Foundation
import HTTP2
import HTTPBytes
import SwurlCore
import SwurlRequester

// What a request with credentials leaves of them in memory once it's answered, its connection kept: `mise run scan`. How it's found out is in Bytes'
// BytesSecretScan. What the caller gives in the clear (a header line) is cleared here by the caller; what's found is what the library copied.

@main
struct CredentialScan {
    static func main() throws {
        if CommandLine.arguments.contains("--serve") { try Server.serve() }
        try SecretScanner<Request>.main()
    }
}

enum Request: String, ScannedOperation {
    case basic, bearer, header, netrc
    case basicUpload = "basic-upload", headerUpload = "header-upload"
    case basicHTTP2 = "basic-http2", headerHTTP2 = "header-http2"
    case proxy, proxyHeader = "proxy-header", ownProxyHeader = "own-proxy-header", blankHeader = "blank-header", tunnel
    case parallel, parallelHeader = "parallel-header", parallelHTTP2 = "parallel-http2"

    private static let user = "somebody"

    /// The user's own line, in front of the secret.
    private var fieldName: String? {
        switch self {
        case .header, .headerUpload, .headerHTTP2, .parallelHeader: "Authorization"
        case .blankHeader: "Authorization "
        case .proxyHeader, .ownProxyHeader: "Proxy-Authorization"
        default: nil
        }
    }

    private var isHTTP2: Bool { [.basicHTTP2, .headerHTTP2, .parallelHTTP2].contains(self) }

    func prepare(_ preparation: inout Preparation) throws {
        // (Letters and digits: it's in a header, and a word in a .netrc.)
        var generator = SystemRandomNumberGenerator()
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".utf8)
        let secret = (0..<48).map { _ in letters.randomElement(using: &generator)! }
        preparation.input(Preparation.masked(secret))
        // (The caller's own options keep it while they're there; those that have it as a line, or in a file, clear that.)
        preparation.add("secret", secret, isHeld: fieldName == nil && self != .netrc)
        let pair = Array("\(Self.user):".utf8) + secret, encoded = Array(Data(pair).base64EncodedString().utf8)
        // (A `ParallelTransfer` that's over has its field until it's dropped, or used again.)
        preparation.add("base64", encoded, isHeld: self == .parallel || self == .parallelHTTP2)
        // As HPACK has them: in Huffman's code.
        var encoder = HPACKEncoder(), fields = HTTPFieldStore()
        for (name, value) in [("coded secret", Array("Bearer ".utf8) + secret), ("coded base64", Array("Basic ".utf8) + encoded)] {
            var block = ByteBuffer(capacity: 1024)
            fields.clear()
            try fields.append(.authorization, value: value.span.bytes, flags: HTTPFieldStore.neverIndexed)
            try block.fill { (output: inout OutputRawSpan) throws(HPACKError) in try encoder.encode(fields, into: &output) }
            preparation.add(name, [UInt8](copying: block.unread))
        }
    }

    func perform(_ inputs: [[UInt8]], _ reach: (String) -> Void) {
        let port = Server.start()
        Self.request(self, inputs[0], port, reach)
    }

    /// Makes the request twice, on one connection, and waits with that still there.
    @inline(never) private static func request(_ kind: Self, _ masked: [UInt8], _ port: UInt16, _ reach: (String) -> Void) {
        let directory = NSTemporaryDirectory() + "credential-scan-\(getpid())"
        defer { unlink(directory) }
        var line: [UInt8] = []
        let configure: (inout TransferOptions) -> Void = { options in
            var secret = Preparation.masked(masked)
            defer { secureZero(&secret) }
            if kind.isHTTP2 { (options.request.version, options.assumesHTTP2) = (.http2, true) }
            if kind == .basicUpload || kind == .headerUpload {
                options.request.kind = .post
                options.request.body = .bytes([UInt8](repeating: 0x61, count: 200_000))
            }
            let credentials = { Credentials(user: Array(user.utf8), password: SecretBytes(copying: secret.span.bytes)) }
            switch kind {
            case .bearer: options.request.bearer = SecretBytes(copying: secret.span.bytes)
            case .netrc:
                write(secret, to: directory)
                options.request.netrc = NetrcOptions(path: Array(directory.utf8))
            case .proxy, .tunnel:
                var proxy = try! ProxyOptions(url: HTTPURL(parsing: Array("http://127.0.0.1:\(port)".utf8).span.bytes), credentials: credentials())
                proxy.tunnels = kind == .tunnel
                options.proxies = ProxySettings(all: proxy)
            case .proxyHeader, .ownProxyHeader: options.proxies = ProxySettings(all: try! ProxyOptions(url: HTTPURL(parsing: Array("http://127.0.0.1:\(port)".utf8).span.bytes)))
            case _ where kind.fieldName != nil: break
            default: options.request.credentials = credentials()
            }
            if let name = kind.fieldName {
                line.reserveCapacity(200)
                line += Array("\(name): Bearer ".utf8)
                line += secret
                // (`--proxy-header`, which goes to the proxy alone, and `-H`.)
                if kind == .ownProxyHeader { options.proxies!.plain!.headers = [CustomHeader(line)!] } else { options.request.headers = [CustomHeader(line)!] }
            }
        }
        let url = "http://127.0.0.1:\(port)/"
        ProcessScan.markCaller()
        switch kind {
        case .parallel, .parallelHeader, .parallelHTTP2:
            let requester = ParallelRequester(url, width: 1, configure)
            precondition(requester.run(2) >= 0 && requester.status == 200)
            clear(&line)
            reach("connected")
        default:
            let requester = Requester(url, configure)
            _ = requester.run()
            _ = requester.run()
            precondition(requester.status == 200)
            clear(&line)
            reach("connected")
        }
    }

    /// Clears the caller's line where it is, though the options have it too.
    private static func clear(_ line: inout [UInt8]) {
        // Unsafe: it writes to an array that others have as well. Safe: nobody reads it any more.
        line.withUnsafeBytes { bytes in _ = memset_s(UnsafeMutableRawPointer(mutating: bytes.baseAddress ?? UnsafeRawPointer(bitPattern: 8)!), bytes.count, 0, bytes.count) }
    }

    /// A `.netrc` for the server, written from memory that's cleared.
    private static func write(_ secret: [UInt8], to path: String) {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        defer { close(descriptor) }
        let start = Array("machine 127.0.0.1 login \(user) password ".utf8)
        _ = Darwin.write(descriptor, start, start.count)
        _ = Darwin.write(descriptor, secret, secret.count)
    }
}

private extension ProxySettings {
    /// The same for every URL.
    init(all proxy: ProxyOptions) {
        self.init()
        (plain, secure) = (proxy, proxy)
    }
}
