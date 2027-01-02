import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import BytesTLS
import Foundation
import SwurlCore
import Testing

/// The chains of `Tools/test-data fetch tls-certificates`, which one roots' file each vouches for.
private enum Fixture {
    static let host = Array("www.example.com".utf8)
    /// 2027-01-01, when most chains are looked at.
    static let time = 1_798_761_600

    static func chain(_ name: String) throws -> [[UInt8]] {
        let text = try [UInt8](Data(contentsOf: TestData.file(set: "tls-certificates", name: "\(name).chain.pem")))
        return try X509Certificate.decodePEM(text.span.bytes)
    }

    static func options(_ name: String) throws -> TLSOptions {
        var options = TLSOptions()
        options.rootFiles = try [Array(TestData.file(set: "tls-certificates", name: "\(name).store.pem").path(percentEncoded: false).utf8)]
        return options
    }

    /// A list by an issuer none of the chains has.
    static let revocationList = """
    -----BEGIN X509 CRL-----
    MIGnMFACAQEwCgYIKoZIzj0EAwIwETEPMA0GA1UEAwwGTm9ib2R5Fw0yNjEyMjcw
    MDQ0NDhaFw0zNjEyMjQwMDQ0NDhaoA4wDDAKBgNVHRQEAwIBATAKBggqhkjOPQQD
    AgNHADBEAiBCOxtlbFs366bMKryqfNt0qygdgAJ7zbEo8gmviaa5uAIgcIYFW++0
    KUqA122ZlQWb2lD7VlapEXUarY8MBpHEQFc=
    -----END X509 CRL-----

    """
}

/// What `body` was refused for; nil if it wasn't.
private func refusal(_ body: () throws(Connection.CertificateRefusal) -> Void) -> TransferErrorCode? {
    do { try body() } catch { return error.reason.code }
    return nil
}

/// Chains found good, which aren't checked again for a while (``AcceptedChains``). What's remembered must never have a chain pass that a check would refuse.
struct AcceptedChainsTests {
    private static let chain: [[UInt8]] = [[1, 2, 3], [4, 5], [6]], host = Array("a.test".utf8)

    /// Every part counts, and the times to the second.
    @Test func whatCounts() {
        let accepted = AcceptedChains(), start: UInt64 = 1_000_000_000_000
        func contains(_ chain: [[UInt8]] = Self.chain, _ host: [UInt8] = Self.host, unixTime: Int = 150, now: UInt64 = start) -> Bool {
            accepted.contains(chain, host: host, unixTime: unixTime, now: now)
        }
        #expect(!contains())
        accepted.insert(Self.chain, host: Self.host, validity: 100...200, now: start)
        #expect(contains())
        // The chain: another byte, order, end, or division into certificates.
        for chain: [[UInt8]] in [[], [[1, 2, 3]], [[1, 2, 3], [4, 5]], [[1, 2, 3], [4, 5], [7]], [[4, 5], [1, 2, 3], [6]], [[1, 2, 3], [4, 5], [6], [6]], [[1, 2, 3], [4], [5, 6]], [[1, 2, 3, 4, 5, 6]]] {
            #expect(!contains(chain), "\(chain)")
        }
        for host in ["", "b.test", "a.tes", "a.test.", "A.test", "x.a.test"] { #expect(!contains(host: host), "\(host)") }
        // Its certificates' times.
        #expect(contains(unixTime: 100) && contains(unixTime: 200))
        #expect(!contains(unixTime: 99) && !contains(unixTime: 201))
        // So long, and not from before.
        #expect(contains(now: start + AcceptedChains.lifetime - 1))
        #expect(!contains(now: start + AcceptedChains.lifetime))
        #expect(!contains(now: start - 1))

        func contains(host: String) -> Bool { contains(Self.chain, Array(host.utf8)) }
    }

    /// The oldest goes first; the same one again is one, from the later time on.
    @Test func capacity() {
        let accepted = AcceptedChains()
        func holds(_ index: Int, now: UInt64 = 100) -> Bool { accepted.contains([[UInt8(index)]], host: Self.host, unixTime: 1, now: now) }
        for index in 0..<AcceptedChains.capacity { accepted.insert([[UInt8(index)]], host: Self.host, validity: 0...2, now: 1) }
        accepted.insert([[0]], host: Self.host, validity: 0...2, now: 50)
        #expect((0..<AcceptedChains.capacity).allSatisfy { holds($0) })
        #expect(holds(0, now: AcceptedChains.lifetime + 40) && !holds(1, now: AcceptedChains.lifetime + 40))
        accepted.insert([[99]], host: Self.host, validity: 0...2, now: 60)
        #expect(!holds(1) && holds(0) && holds(2) && holds(99))
        // One that's too large is checked each time.
        accepted.insert([[UInt8](repeating: 1, count: AcceptedChains.maximumByteCount), [1]], host: Self.host, validity: 0...2, now: 60)
        #expect(!accepted.contains([[UInt8](repeating: 1, count: AcceptedChains.maximumByteCount), [1]], host: Self.host, unixTime: 1, now: 60) && holds(2))
    }

    /// What a judge says the second time is what it said the first.
    @Test(arguments: ["valid", "valid-any-order", "valid-extra", "leaf-trusted", "self-signed-trusted", "expired", "expired-root", "expired-intermediate", "self-signed", "untrusted-root"])
    func sameVerdict(_ name: String) throws {
        let chain = try Fixture.chain(name), options = try Fixture.options(name)
        let judge = try SharedTrust().judge(for: options)
        func verdict(_ chain: [[UInt8]], host: String = "www.example.com", at time: Int = Fixture.time) -> TransferErrorCode? {
            refusal { () throws(Connection.CertificateRefusal) in try TrustedRoots.verify(chain, status: nil, host: Array(host.utf8), options, by: judge, unixTime: time) }
        }
        let isGood = name.hasPrefix("valid") || name.hasSuffix("trusted")
        for _ in 0..<3 {
            #expect(verdict(chain) == (isGood ? nil : .peerVerificationFailed))
            #expect(judge.accepted.contains(chain, host: Fixture.host, unixTime: Fixture.time, now: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) == isGood)
        }
        // For another host, long before and after, and with a byte changed.
        #expect(verdict(chain, host: "www.example.net") == .peerVerificationFailed)
        for years in [-30, 30] { #expect(verdict(chain, at: Fixture.time + years * 366 * 86400) == .peerVerificationFailed) }
        var changed = chain
        changed[0][changed[0].count - 1] ^= 1
        #expect(verdict(changed) == .peerVerificationFailed || name == "leaf-trusted" && verdict(changed) == nil)
        #expect(verdict(chain) == (isGood ? nil : .peerVerificationFailed))
    }

    /// The path is remembered with it: the server's certificate, those between, whatever came beside them, and the root, which the server mostly doesn't send.
    @Test func keepsThePath() throws {
        for name in ["valid", "valid-any-order", "valid-extra"] {
            let chain = try Fixture.chain(name), options = try Fixture.options(name), judge = try SharedTrust().judge(for: options)
            let paths = try (0..<2).map { _ in try TrustedRoots.verify(chain, status: nil, host: Fixture.host, options, by: judge, unixTime: Fixture.time)?.certificates }
            let path = try #require(paths[0]), root = try X509Certificate.decodePEM(Data(contentsOf: TestData.file(set: "tls-certificates", name: "\(name).store.pem")).span.bytes)
            #expect(paths[1] == path && path.count > 2, "\(name)")
            #expect(path.first == chain.first && root.contains(path.last!) && path.dropFirst().dropLast().allSatisfy(chain.contains), "\(name)")
        }
    }

    /// A chain that's remembered isn't checked: one no check would let pass does, once it's put there.
    @Test func skipsTheCheck() throws {
        let chain = try Fixture.chain("self-signed"), options = try Fixture.options("self-signed")
        let judge = try SharedTrust().judge(for: options)
        func verdict() -> TransferErrorCode? {
            refusal { () throws(Connection.CertificateRefusal) in try TrustedRoots.verify(chain, status: nil, host: Fixture.host, options, by: judge, unixTime: Fixture.time) }
        }
        #expect(verdict() == .peerVerificationFailed)
        judge.accepted.insert(chain, host: Fixture.host, validity: (Fixture.time - 1)...(Fixture.time + 1), now: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))
        #expect(verdict() == nil)
    }

    /// What isn't about the chain is looked at each time.
    @Test func otherChecks() throws {
        let chain = try Fixture.chain("valid"), client = Client()
        var options = try Fixture.options("valid")
        func verdict(status: [UInt8]? = nil) -> TransferErrorCode? {
            refusal { () throws(Connection.CertificateRefusal) in try client.verify(chain, status: status, host: Fixture.host, options, for: TransferOptions()) }
        }
        #expect(verdict() == nil)
        options.pinnedKey = Array("sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".utf8)
        #expect(verdict() == .pinnedKeyMismatch)
        options.pinnedKey = []
        options.asksStatus = true
        #expect(verdict() == .badCertificateStatus)
        #expect(verdict(status: [0x30, 0]) == .badCertificateStatus)
        options.asksStatus = false
        #expect(verdict() == nil)
        // Other roots: another judge, who remembers nothing of the first's.
        options.rootFiles = try Fixture.options("self-signed-trusted").rootFiles
        #expect(verdict() == .peerVerificationFailed)
    }

    /// With revocation lists every chain is checked each time: a list has times of its own.
    @Test func revocationLists() throws {
        let directory = try TemporaryDirectory(prefix: "swurl"), file = directory.url.appending(path: "lists.pem")
        defer { directory.remove() }
        try Data(Fixture.revocationList.utf8).write(to: file)
        let chain = try Fixture.chain("self-signed-trusted"), roots = SharedTrust()
        var options = try Fixture.options("self-signed-trusted")
        for isListed in [false, true] {
            options.revocationFile = isListed ? Array(file.path(percentEncoded: false).utf8) : nil
            let judge = try roots.judge(for: options)
            try TrustedRoots.verify(chain, status: nil, host: Fixture.host, options, by: judge, unixTime: Fixture.time)
            #expect(judge.accepted.contains(chain, host: Fixture.host, unixTime: Fixture.time, now: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) == !isListed)
        }
    }

    /// Threads that trust different roots, by turns: neither ever has the other's chain pass.
    @Test(.ownThreads(timeLimit: .minutes(1))) func differentRoots() async throws {
        let trust = SharedTrust(), names = ["valid", "self-signed-trusted"]
        let sets = try names.map { try (chain: Fixture.chain($0), options: Fixture.options($0)) }
        await withTaskGroup { group in
            for index in 0..<8 {
                group.addTask {
                    let own = sets[index % 2], other = sets[1 - index % 2]
                    for _ in 0..<50 {
                        #expect(refusal { () throws(Connection.CertificateRefusal) in try trust.verify(own.chain, status: nil, host: Fixture.host, own.options) } == nil)
                        #expect(refusal { () throws(Connection.CertificateRefusal) in try trust.verify(other.chain, status: nil, host: Fixture.host, own.options) } == .peerVerificationFailed)
                    }
                }
            }
        }
    }
}
