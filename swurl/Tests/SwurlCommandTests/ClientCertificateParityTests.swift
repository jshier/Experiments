import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// `-E`, `--key`, `--pass` beside curl, against a Caddy that asks for certificates (`mise run test` starts it).
enum ClientCertificateParity {
    static let port = ProcessInfo.processInfo.environment["SWURL_CLIENT_AUTH_PORT"].flatMap(UInt16.init)
    static let requiredPort = ProcessInfo.processInfo.environment["SWURL_CLIENT_AUTH_REQUIRED_PORT"].flatMap(UInt16.init)
    /// (macOS's own openssl has neither Ed25519 nor PBES2 with SHA-256's defaults.)
    static let openSSL = ["/opt/homebrew/bin/openssl", "/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/bin/openssl"].first { FileManager.default.isExecutableFile(atPath: $0) }
    static let isRunning = port != nil && ParityPrograms.curl != nil && openSSL != nil

    /// Keys and certificates, made once: `KIND.pem` has both, `KIND.crt` and `KIND.key` one each.
    static let folder = Result { try makeFiles() }

    private static func makeFiles() throws -> TemporaryDirectory {
        let directory = try TemporaryDirectory(prefix: "swurl"), path = directory.url.path(percentEncoded: false)
        func openssl(_ line: String) throws {
            let result = try ParityProcess.run(#require(openSSL), line.split(separator: " ").map(String.init), in: path, input: nil, environment: [:], timeout: 20_000)
            try #require(result.exitCode == 0, "\(line): \(String(decoding: result.errors, as: UTF8.self))")
        }
        try Data("[req]\ndistinguished_name = dn\n[dn]\n".utf8).write(to: directory.url.appending(path: "cnf"))
        for (name, algorithm) in kinds {
            try openssl("genpkey -algorithm \(algorithm) -out \(name).key")
            try openssl("req -config cnf -x509 -new -key \(name).key -subj /CN=\(name) -days 30 -out \(name).crt")
            try openssl("x509 -in \(name).crt -outform DER -out \(name).crt.der")
            try openssl("pkey -in \(name).key -outform DER -out \(name).key.der")
            var both = try Data(contentsOf: directory.url.appending(path: "\(name).crt"))
            try both.append(Data(contentsOf: directory.url.appending(path: "\(name).key")))
            try both.write(to: directory.url.appending(path: "\(name).pem"))
        }
        try openssl("pkcs8 -topk8 -in p256.key -v2 aes-256-cbc -v2prf hmacWithSHA256 -passout pass:secret -out pbkdf2.key")
        try openssl("pkcs8 -topk8 -in p256.key -v2 aes-128-cbc -v2prf hmacWithSHA1 -iter 5 -passout pass:secret -out sha1.key")
        try openssl("pkcs8 -topk8 -in p256.key -v2 aes-192-cbc -v2prf hmacWithSHA512 -passout pass:secret -out sha512.key")
        try openssl("pkcs8 -topk8 -in p256.key -scrypt -passout pass:secret -out scrypt.key")
        try openssl("ec -in p256.key -out sec1.key")
        try openssl("rsa -in rsa.key -traditional -out pkcs1.key")
        try openssl("rsa -in rsa.key -traditional -aes256 -passout pass:secret -out oldrsa.key")
        try openssl("ec -in p256.key -aes256 -passout pass:secret -out old256.key")
        try openssl("ec -in p256.key -aes128 -passout pass:secret -out old128.key")
        try openssl("ec -in p256.key -des3 -passout pass:secret -out olddes3.key")
        try openssl("pkcs8 -topk8 -in p256.key -v2 des3 -passout pass:secret -out des3.key")
        for (name, options) in bundles { try openssl("pkcs12 -export -in p256.crt -inkey p256.key -out \(name).p12 \(options)") }
        try Data(String(repeating: "x", count: 100).utf8).write(to: directory.url.appending(path: "text"))
        try FileManager.default.copyItem(at: directory.url.appending(path: "p256.pem"), to: directory.url.appending(path: "a:b\\c"))
        return directory
    }

    static let kinds = [("p256", "EC -pkeyopt ec_paramgen_curve:P-256"), ("p384", "EC -pkeyopt ec_paramgen_curve:P-384"), ("ed25519", "ED25519"),
                        ("p521", "EC -pkeyopt ec_paramgen_curve:P-521"), ("rsa", "RSA -pkeyopt rsa_keygen_bits:2048"), ("rsa3072", "RSA -pkeyopt rsa_keygen_bits:3072")]

    /// PKCS #12 files, `NAME.p12`: every way of protecting them that OpenSSL writes, RC2 and triple DES being what it did before 3.0 (and macOS still does).
    static let bundles = [
        ("now", "-passout pass:secret"), ("legacy", "-legacy -passout pass:secret"), ("rc2", "-legacy -keypbe PBE-SHA1-RC2-128 -certpbe PBE-SHA1-RC2-128 -passout pass:secret"),
        ("des2", "-legacy -keypbe PBE-SHA1-2DES -certpbe PBE-SHA1-3DES -passout pass:secret"), ("sha512", "-keypbe AES-128-CBC -certpbe AES-192-CBC -macalg SHA512 -iter 3 -passout pass:secret"),
        ("clear", "-keypbe NONE -certpbe NONE -macalg SHA384 -passout pass:secret"), ("nomac", "-nomac -passout pass:secret"), ("empty", "-passout pass:"),
        ("wide", "-passout pass:pässwörd€"), ("chain", "-certfile rsa.crt -passout pass:secret"), ("nokey", "-nokeys -passout pass:secret"), ("pbmac1", "-pbmac1_pbkdf2 -passout pass:secret"),
    ]

    /// Those with RC2, which OpenSSL 3 reads only with its legacy provider, and so curl doesn't.
    static let unreadable: Set<String> = ["legacy", "rc2"]

    /// `{}` is the server that asks, `{r}` the one that insists.
    static let cases: [String] = {
        let versions = ["", "--tls-max 1.2 ", "--http1.1 ", "--http3-only "]
        return versions.flatMap { version in kinds.map { "\(version)-E \($0.0).pem {}/" } + ["\(version){}/", "\(version){r}/", "\(version)-E p256.pem {r}/ {r}/ -w %{num_connects}"] } + [
            "-E p256.crt --key p256.key {}/", "--cert p256.crt --key p384.key {}/", "-E p256.crt {}/", "-E p256.key {}/", "-E nowhere {}/", "-E text {}/",
            "-E p256.crt --key nowhere {}/", "-E p256.crt --key text {}/", "-E p256.crt.der --cert-type DER --key p256.key {}/", "-E p256.crt.der --cert-type der --key p256.key.der --key-type DER {}/",
            "-E p256.crt.der --key p256.key {}/", "-E p256.crt --key p256.key.der {}/", "-E p256.crt --cert-type DER --key p256.key {}/", "-E p256.crt --cert-type XYZ {}/",
            "-E p256.crt --key p256.key --key-type XYZ {}/", "-E p256.crt --key pbkdf2.key --pass secret {}/", "-E p256.crt:secret --key pbkdf2.key {}/", "-E p256.crt --key pbkdf2.key --pass wrong {}/",
            "-E p256.crt --key sha1.key --pass secret {}/", "-E p256.crt --key sha512.key --pass secret {}/", "-E p256.crt --key scrypt.key --pass secret {}/", "-E p256.crt --key sec1.key {}/", "-E rsa.crt --key pkcs1.key {}/", "-E rsa.crt --key oldrsa.key --pass secret {}/", "-E rsa.crt --key rsa3072.key {}/",
            "-E p256.crt --key old256.key --pass secret {}/", "-E p256.crt --key old128.key --pass secret {}/", "-E p256.crt --key old128.key --pass wrong {}/", "-E p256.pem --pass unused {}/",
            "-E p256.crt --key olddes3.key --pass secret {}/", "-E p256.crt --key des3.key --pass secret {}/", "-E p256.crt --key des3.key --pass wrong {}/",
            "-E now.p12 --cert-type P12 --pass wrong {}/", "-E now.p12 --cert-type P12 {}/", "-E legacy.p12 --cert-type P12 --pass wrong {}/", "-E empty.p12 --cert-type P12 {}/", "-E now.p12:secret --cert-type p12 {r}/",
            "-E nowhere --cert-type P12 {}/", "-E text --cert-type P12 {}/", "-E now.p12 --pass secret {}/", "-E p256.pem --cert-type P12 {}/", "-E p256.crt --key now.p12 --key-type P12 --pass secret {}/",
            "-E now.p12:secret --cert-type P12 --key p256.key {}/", "-E now.p12:secret --cert-type P12 --key p384.key {}/", "-E now.p12:secret --cert-type P12 --key nowhere --key-type P12 {}/",
            "-E wide.p12 --cert-type P12 --pass pässwörd€ {}/", "-E wide.p12 --cert-type P12 --pass passwort {}/",
            "-E a\\:b\\\\c {}/", "-E a\\:b\\c {}/", "-E  {}/", "--key p256.key {}/", "-E", "--key", "--pass", "-E p256.pem {}/ --next -k {}/ -E p384.pem -w %{num_connects}",
            "-E p256.pem {}/ --next -sk {}/ -w %{num_connects}", "-E nowhere http://127.0.0.1:1/",
        ] + bundles.filter { !unreadable.contains($0.0) }.map { "-E \($0.0).p12 --cert-type P12 --pass secret {}/" }
    }()
}

@Suite(.enabled(if: ClientCertificateParity.isRunning, "no server that asks for certificates is running (mise run test starts Caddy), or brew's curl or OpenSSL isn't there"))
struct ClientCertificateParityTests {
    @Test(arguments: ClientCertificateParity.cases) func same(_ line: String) throws {
        let curl = try outcome(#require(ParityPrograms.curl), line)
        #expect(try outcome(#require(ParityPrograms.swurl), line) == curl)
        // The server has to have asked, or none of this says anything.
        if line.hasPrefix("-E p256.pem {}") { #expect(curl[0].hasPrefix("CN=p256 ")) }
    }

    @Test(arguments: ClientCertificateParity.unreadable) func beyondCurl(_ name: String) throws {
        let result = try outcome(#require(ParityPrograms.swurl), "-E \(name).p12 --cert-type P12 --pass secret {}/")
        #expect(result[0].hasPrefix("CN=p256 "))
        #expect(result[1...] == ["", "0"])
    }

    private func outcome(_ program: String, _ line: String) throws -> [String] {
        let path = try ClientCertificateParity.folder.get().url.path(percentEncoded: false)
        let port = try #require(ClientCertificateParity.port), required = try #require(ClientCertificateParity.requiredPort)
        let arguments = line.split(separator: " ", omittingEmptySubsequences: false).map {
            String($0).replacing("{}", with: "https://localhost:\(port)").replacing("{r}", with: "https://localhost:\(required)")
        }
        let result = try ParityProcess.run(program, ["-q", "-sSk"] + arguments, in: path, input: nil, environment: ["HOME": path], timeout: 20_000)
        // (OpenSSL's reasons are its own.)
        let errors = String(decoding: result.errors, as: UTF8.self).replacing("swurl", with: "curl").replacing(" or 'curl --manual'", with: "")
            .replacing(#/certificate from (\S+), .*, \(no key/#) { "certificate from \($0.1), (no key" }
            .replacing(#/OpenSSL error .*/#, with: "OpenSSL error")
            .replacing(#/after [0-9]+ /#, with: "after N ")
            .replacing(#/\((35|56)\) [^\n]*/#) { "(\($0.1))" }
        return [String(decoding: result.output, as: UTF8.self), errors, "\(result.exitCode)"]
    }
}
