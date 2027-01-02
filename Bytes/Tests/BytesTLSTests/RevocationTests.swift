import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import BytesTLS
import Foundation
import Testing

// Certificate revocation lists: chains and lists made here, each with one thing about it, judged by the verifier and, where there's a
// Homebrew OpenSSL, by `openssl verify -crl_check_all`; and hostile lists, which must be refused, never trap or run on.

/// DER as text: just enough of it to write certificates and lists, good and bad.
private enum DER {
    static func element(_ tag: UInt8, _ contents: [UInt8]...) -> [UInt8] {
        let all = contents.flatMap(\.self), count = all.count
        let length: [UInt8] = if count < 0x80 { [UInt8(count)] } else if count < 0x100 { [0x81, UInt8(count)] } else if count < 0x10000 {
            [0x82, UInt8(count >> 8), UInt8(count & 0xFF)]
        } else { [0x83, UInt8(count >> 16), UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)] }
        return [tag] + length + all
    }

    static func sequence(_ contents: [UInt8]...) -> [UInt8] { element(0x30, contents.flatMap(\.self)) }
    static func integer(_ value: [UInt8]) -> [UInt8] { element(0x02, value) }
    static func time(_ digits: String) -> [UInt8] { element(digits.utf8.count == 13 ? 0x17 : 0x18, Array(digits.utf8)) }
    static func name(_ text: String) -> [UInt8] { sequence(element(0x31, sequence([0x06, 0x03, 0x55, 0x04, 0x03], element(0x0C, Array(text.utf8))))) }

    /// `id-ce NUMBER`'s extension.
    static func `extension`(_ number: UInt8, isCritical: Bool = false, _ value: [UInt8]) -> [UInt8] {
        sequence([0x06, 0x03, 0x55, 0x1D, number], isCritical ? [0x01, 0x01, 0xFF] : [], element(0x04, value))
    }

    static let ecdsaWithSHA256: [UInt8] = sequence([0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])

    /// (The same bytes each time: no random data in the signature.)
    static func signed(_ contents: [UInt8], by key: P256.PrivateKey) -> [UInt8] {
        sequence(contents, ecdsaWithSHA256, element(0x03, [0], key.signature(for: contents.span.bytes, additionalData: RawSpan()).derRepresentation))
    }

    static func keyUsage(_ byte: UInt8) -> [UInt8] { self.extension(15, isCritical: true, [0x03, 0x02, UInt8(byte.trailingZeroBitCount), byte]) }
    static let authority: [UInt8] = DER.extension(19, isCritical: true, [0x30, 0x03, 0x01, 0x01, 0xFF])
}

/// A revocation list to be made.
private struct ListPlan {
    var issuer = "middle", key: P256.PrivateKey
    var isVersion2 = true
    var issued = "260601000000Z", next: String? = "270601000000Z"
    /// Serial numbers and the entries' extensions.
    var entries: [(serial: [UInt8], extensions: [UInt8])] = [([0x05], []), ([0x00, 0xFF, 0x01], [])]
    var extensions: [[UInt8]] = []

    var der: [UInt8] {
        let entries = entries.map { DER.sequence(DER.integer($0.serial), DER.time("260301000000Z"), $0.extensions.isEmpty ? [] : DER.sequence($0.extensions)) }
        return DER.signed(DER.sequence(
            isVersion2 ? DER.integer([1]) : [], DER.ecdsaWithSHA256, DER.name(issuer), DER.time(issued), next.map(DER.time) ?? [],
            entries.isEmpty ? [] : DER.sequence(entries.flatMap(\.self)), extensions.isEmpty ? [] : DER.element(0xA0, DER.sequence(extensions.flatMap(\.self)))
        ), by: key)
    }
}

/// A server's certificate, `middle`'s, `root`'s, and their lists.
private struct World {
    static let rootKey = P256.PrivateKey(), middleKey = P256.PrivateKey(), serverKey = P256.PrivateKey(), otherKey = P256.PrivateKey()
    static let serial: [UInt8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x08, 0x19]

    var serverExtensions: [[UInt8]] = [], serverEnd = "270701000000Z"
    /// `keyCertSign` and `cRLSign`.
    var middleUsage: UInt8 = 0x06
    var middle = ListPlan(key: middleKey), root = ListPlan(issuer: "root", key: rootKey)
    var others: [ListPlan] = []
    var hasMiddle = true, hasRoot = true
    /// What's trusted: the root, or other certificates.
    var trustsRoot = true, trustsMiddle = false, trustsServer = false

    static func certificate(_ subject: String, _ key: P256.PrivateKey, _ serial: [UInt8], by issuer: String, _ issuerKey: P256.PrivateKey, start: String = "260101000000Z", end: String, _ extensions: [[UInt8]]) -> [UInt8] {
        DER.signed(DER.sequence(
            DER.element(0xA0, DER.integer([2])), DER.integer(serial), DER.ecdsaWithSHA256, DER.name(issuer),
            DER.sequence(DER.time(start), DER.time(end)), DER.name(subject), key.publicKey.derRepresentation, DER.element(0xA3, DER.sequence(extensions.flatMap(\.self)))
        ), by: issuerKey)
    }

    /// The server's, `middle`'s, and `root`'s.
    var certificates: [[UInt8]] {
        [
            Self.certificate("server", Self.serverKey, Self.serial, by: "middle", Self.middleKey, end: serverEnd,
                             [DER.keyUsage(0x80), DER.extension(17, DER.sequence(DER.element(0x82, Array("a.test".utf8))))] + serverExtensions),
            Self.certificate("middle", Self.middleKey, [0x42], by: "root", Self.rootKey, end: "290101000000Z", [DER.authority, DER.keyUsage(middleUsage)]),
            Self.certificate("root", Self.rootKey, [0x01], by: "root", Self.rootKey, end: "290101000000Z", [DER.authority, DER.keyUsage(0x06)]),
        ]
    }

    var lists: [[UInt8]] { ((hasMiddle ? [middle] : []) + (hasRoot ? [root] : []) + others).map(\.der) }
    var trusted: [[UInt8]] { zip(certificates, [trustsServer, trustsMiddle, trustsRoot]).compactMap { $1 ? $0 : nil } }
}

/// 2027-01-01.
private let time = 1_798_761_600

private func verdict(_ world: World, _ lists: RevocationLists?, host: String = "a.test") throws -> CertificateError? {
    try verdict(Array(world.certificates.prefix(2)), TrustStore(der: world.trusted), lists, host: host)
}

private func verdict(_ chain: [[UInt8]], _ store: TrustStore, _ lists: RevocationLists?, host: String = "a.test") throws -> CertificateError? {
    var verifier = CertificateVerifier(trustStore: store)
    verifier.revocationLists = lists
    let name = Array(host.utf8)
    do {
        try verifier.verify(chain: chain, host: name.span.bytes, unixTime: time)
        return nil
    } catch { return error }
}

/// How long a chain is good (what ``CertificateVerifier/verify(chain:host:unixTime:)`` returns), where each certificate of its path has other dates, the trusted one
/// the narrowest; and where another path was tried first, to an issuer nobody trusts, whose dates are narrower still.
struct ChainValidityTests {
    @Test(arguments: [false, true]) func everyCertificateCounts(hasDeadEnd: Bool) throws {
        let authority = [DER.authority, DER.keyUsage(0x06)]
        let names = [DER.keyUsage(0x80), DER.extension(17, DER.sequence(DER.element(0x82, Array("a.test".utf8))))]
        func middle(by issuer: String, _ key: P256.PrivateKey, start: String, end: String) -> [UInt8] {
            World.certificate("middle", World.middleKey, [0x42], by: issuer, key, start: start, end: end, authority)
        }
        let server = World.certificate("server", World.serverKey, World.serial, by: "middle", World.middleKey, end: "350101000000Z", names)
        let deadEnds = hasDeadEnd ? [
            middle(by: "other", World.otherKey, start: "261201000000Z", end: "270201000000Z"),
            World.certificate("other", World.otherKey, [0x43], by: "nobody", World.otherKey, start: "261201000000Z", end: "270201000000Z", authority),
        ] : []
        let root = World.certificate("root", World.rootKey, [0x01], by: "root", World.rootKey, start: "260301000000Z", end: "300101000000Z", authority)
        let chain = [server] + deadEnds + [middle(by: "root", World.rootKey, start: "260101000000Z", end: "310101000000Z")]
        let verifier = try CertificateVerifier(trustStore: TrustStore(der: [root])), host = Array("a.test".utf8)
        // 2026-03-01 to 2030-01-01, the root's.
        #expect(try verifier.verify(chain: chain, host: host.span.bytes, unixTime: time).validity == 1_772_323_200...1_893_456_000)
    }
}

struct RevocationCase: CustomTestStringConvertible {
    var testDescription: String
    var expected: CertificateError?
    /// Why OpenSSL says something else, if it does.
    var difference: String?
    fileprivate var change: @Sendable (inout World) -> Void

    fileprivate init(_ name: String, _ expected: CertificateError?, difference: String? = nil, _ change: @escaping @Sendable (inout World) -> Void) {
        testDescription = name
        self.expected = expected
        self.difference = difference
        self.change = change
    }

    private static func reason(_ code: UInt8, isCritical: Bool = false) -> [UInt8] { DER.extension(21, isCritical: isCritical, [0x0A, 0x01, code]) }
    /// An issuing distribution point.
    private static func scope(_ fields: [UInt8]...) -> [UInt8] { DER.extension(28, isCritical: true, DER.sequence(fields.flatMap(\.self))) }
    /// A distribution point's name, a URL.
    private static func place(_ url: String) -> [UInt8] { DER.element(0xA0, DER.element(0xA0, DER.element(0x86, Array(url.utf8)))) }
    private static func points(_ points: [UInt8]...) -> [UInt8] { DER.extension(31, DER.sequence(points.map { DER.sequence($0) }.flatMap(\.self))) }
    private static func directory(_ name: String) -> [UInt8] { DER.element(0xA4, DER.name(name)) }
    /// The key identifier a list names its issuer's key by.
    private static func keyIdentifier(_ byte: UInt8) -> [UInt8] { DER.extension(35, DER.sequence(DER.element(0x80, [byte]))) }

    static let all: [RevocationCase] = [
        Self("good", nil) { _ in },
        Self("no entries", nil) { $0.middle.entries = [] },
        Self("version 1", nil) { $0.middle.isVersion2 = false },
        Self("without a next update", nil) { $0.middle.next = nil },
        Self("server revoked", .revoked) { $0.middle.entries.insert((World.serial, []), at: 1) },
        Self("server revoked, last", .revoked) { $0.middle.entries.append((World.serial, [])) },
        Self("server revoked with a reason", .revoked) { $0.middle.entries.append((World.serial, reason(1))) },
        Self("server revoked with an invalidity date", .revoked) { $0.middle.entries.append((World.serial, reason(1) + DER.extension(24, DER.time("20260101000000Z")))) },
        Self("server taken back", nil) { $0.middle.entries.append((World.serial, reason(8))) },
        Self("authority revoked", .revoked) { $0.root.entries.append(([0x42], [])) },
        Self("server's number on the root's list", nil) { $0.root.entries.append((World.serial, [])) },
        Self("numbers that begin or end alike", nil) { world in
            world.middle.entries = [Array(World.serial.dropLast()), Array(World.serial.dropFirst()), [0x22] + World.serial.dropFirst(), World.serial.dropLast() + [0x18], World.serial + [0]].map { ($0, []) }
        },
        Self("no list for the server", .unableToGetRevocationList) { $0.hasMiddle = false },
        Self("no list for the authority", .unableToGetRevocationList) { $0.hasRoot = false },
        Self("no lists", .unableToGetRevocationList) { ($0.hasRoot, $0.hasMiddle) = (false, false) },
        Self("expired", .revocationListExpired) { ($0.middle.issued, $0.middle.next) = ("260101000000Z", "260201000000Z") },
        Self("expired, and the server on it", .revocationListExpired) {
            ($0.middle.issued, $0.middle.next) = ("260101000000Z", "260201000000Z")
            $0.middle.entries.append((World.serial, []))
        },
        Self("up to this second", nil) { ($0.middle.issued, $0.middle.next) = ("270101000000Z", "270101000000Z") },
        Self("since a second", .revocationListExpired) { $0.middle.next = "261231235959Z" },
        Self("in a second", .revocationListNotYetValid) { $0.middle.issued = "270101000001Z" },
        Self("signed by another key", .revocationListSignatureFailure) { $0.middle.key = World.otherKey },
        Self("another issuer's", .unableToGetRevocationList) { $0.middle.issuer = "other" },
        Self("issuer may not sign lists", .notRevocationListSigner) { $0.middleUsage = 0x04 },
        Self("newer of two, revoked", .revoked) { world in
            var newer = world.middle
            newer.issued = "260701000000Z"
            newer.entries.append((World.serial, []))
            world.others = [newer]
        },
        Self("newer of two, not any more", nil) { world in
            world.others = [world.middle]
            world.others[0].entries.append((World.serial, []))
            world.middle.issued = "260701000000Z"
        },
        Self("a good one and an expired", nil) { world in
            world.others = [world.middle]
            (world.others[0].issued, world.others[0].next) = ("261201000000Z", "261202000000Z")
        },
        Self("a changes list alone", .unableToGetRevocationList) { $0.middle.extensions = [DER.extension(20, DER.integer([2])), DER.extension(27, isCritical: true, DER.integer([1]))] },
        Self("a changes list beside", nil) { world in
            world.middle.extensions = [DER.extension(20, DER.integer([1]))]
            var changes = world.middle
            changes.extensions = [DER.extension(20, DER.integer([2])), DER.extension(27, isCritical: true, DER.integer([1]))]
            changes.issued = "260701000000Z"
            world.others = [changes]
        },
        Self("indirect", .unableToGetRevocationList) { $0.middle.extensions = [scope([0x84, 0x01, 0xFF])] },
        Self("some reasons", .unableToGetRevocationList) { $0.middle.extensions = [scope([0x83, 0x02, 0x01, 0x06])] },
        Self("servers only", nil) { $0.middle.extensions = [scope([0x81, 0x01, 0xFF])] },
        Self("authorities only", .differentRevocationListScope) { $0.middle.extensions = [scope([0x82, 0x01, 0xFF])] },
        Self("servers only, for an authority", .differentRevocationListScope) { $0.root.extensions = [scope([0x81, 0x01, 0xFF])] },
        Self("authorities only, for an authority", nil) { $0.root.extensions = [scope([0x82, 0x01, 0xFF])] },
        Self("attributes only", .differentRevocationListScope) { $0.middle.extensions = [scope([0x85, 0x01, 0xFF])] },
        Self("servers and authorities only", .unableToGetRevocationList) { $0.middle.extensions = [scope([0x81, 0x01, 0xFF], [0x82, 0x01, 0xFF])] },
        Self("a scope of nothing", .unableToGetRevocationList) { $0.middle.extensions = [scope()] },
        Self("from a place the certificate doesn't name", .differentRevocationListScope) { $0.middle.extensions = [scope(place("http://a.test/1"))] },
        Self("from the certificate's place", nil) {
            $0.middle.extensions = [scope(place("http://a.test/1"))]
            $0.serverExtensions = [points(place("http://a.test/0"), place("http://a.test/1"))]
        },
        Self("from another place", .differentRevocationListScope) {
            $0.middle.extensions = [scope(place("http://a.test/1"))]
            $0.serverExtensions = [points(place("http://a.test/2"))]
        },
        Self("from anywhere, the certificate naming a place", nil) { $0.serverExtensions = [points(place("http://a.test/2"))] },
        Self("from the issuer by name", nil) { $0.middle.extensions = [scope(DER.element(0xA0, DER.element(0xA0, directory("middle"))))] },
        Self("from the issuer's other name", nil) {
            $0.middle.extensions = [scope(place("http://a.test/1"))]
            $0.serverExtensions = [DER.extension(18, DER.sequence(DER.element(0x86, Array("http://a.test/1".utf8))))]
        },
        Self("a place's lists cover some reasons", .unableToGetRevocationList) { $0.serverExtensions = [points(place("http://a.test/1") + [0x81, 0x02, 0x01, 0x06])] },
        Self("a place's lists are another's", nil) { $0.serverExtensions = [points(place("http://a.test/1") + DER.element(0xA2, directory("other")))] },
        Self("critical extension", .unsupportedCriticalRevocationListExtension) { $0.middle.extensions = [DER.extension(99, isCritical: true, [0x05, 0x00])] },
        Self("critical extension, and the server on it", .unsupportedCriticalRevocationListExtension) {
            $0.middle.extensions = [DER.extension(99, isCritical: true, [0x05, 0x00])]
            $0.middle.entries.append((World.serial, []))
        },
        Self("unknown extension", nil) { $0.middle.extensions = [DER.extension(99, [0x05, 0x00])] },
        Self("critical extension in another's entry", .unsupportedCriticalRevocationListExtension) { $0.middle.entries.append(([0x07], reason(1, isCritical: true))) },
        Self("unknown extension in an entry", nil) { $0.middle.entries.append(([0x07], DER.extension(99, [0x05, 0x00]))) },
        Self("key identifier the issuer doesn't have", nil) { $0.middle.extensions = [keyIdentifier(7)] },
        Self("key named by the issuer's issuer and number", nil) {
            $0.middle.extensions = [DER.extension(35, DER.sequence(DER.element(0xA1, directory("root")), DER.element(0x82, [0x42])))]
        },
        Self("key named by another number", .unableToGetRevocationList) {
            $0.middle.extensions = [DER.extension(35, DER.sequence(DER.element(0xA1, directory("root")), DER.element(0x82, [0x43])))]
        },
        Self("server expired and revoked", .revoked) {
            $0.serverEnd = "260601000000Z"
            $0.middle.entries.append((World.serial, []))
        },
        Self("server expired", .expired) { $0.serverEnd = "260601000000Z" },
        Self("a client's, and revoked", .wrongPurpose) {
            $0.serverExtensions = [DER.extension(37, DER.sequence([0x06, 0x08, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02]))]
            $0.middle.entries.append((World.serial, []))
        },
        Self("authority trusted, not the root", .unableToGetIssuer) { ($0.trustsRoot, $0.trustsMiddle) = (false, true) },
        Self("server trusted, not the root", .unableToGetLocalIssuer) { ($0.trustsRoot, $0.trustsServer) = (false, true) },
        Self("server trusted, and the root", .revoked) {
            $0.trustsServer = true
            $0.middle.entries.append((World.serial, []))
        },
        Self("authority trusted, and the root", .revoked) {
            $0.trustsMiddle = true
            $0.root.entries.append(([0x42], []))
        },
    ]
}

/// (`-attime` and lists by `-CRLfile` are in OpenSSL's and LibreSSL's; what's compared is the current OpenSSL's judgement.)
private let openssl: String? = {
    guard let path = ExternalTool.locate("openssl"), let version = try? ExternalTool.output(path, ["version"]) else { return nil }
    return String(decoding: version, as: UTF8.self).hasPrefix("OpenSSL 4") ? path : nil
}()

struct RevocationTests {
    @Test(arguments: RevocationCase.all) func verdictIsExpected(_ item: RevocationCase) throws {
        var world = World()
        item.change(&world)
        #expect(try verdict(world, RevocationLists(der: world.lists)) == item.expected)
        // From PEM, with the certificates among them.
        let text = zip(world.certificates + world.lists, ["CERTIFICATE", "CERTIFICATE", "CERTIFICATE"] + world.lists.map { _ in "X509 CRL" })
            .map { PEM.encode($0.span.bytes, label: $1) }.joined()
        if world.lists.isEmpty { return }
        let bytes = Array(text.utf8), lists = try RevocationLists(pem: bytes.span.bytes)
        #expect(lists.count == world.lists.count)
        #expect(try verdict(world, lists) == item.expected)
    }

    @Test(.enabled(if: openssl != nil, "OpenSSL 4 isn't installed"), arguments: RevocationCase.all) func openSSLAgrees(_ item: RevocationCase) throws {
        var world = World()
        item.change(&world)
        let directory = try TemporaryDirectory(prefix: "revocation")
        defer { directory.remove() }
        func write(_ name: String, _ documents: some Sequence<[UInt8]>, _ label: String) throws {
            try Data(documents.map { PEM.encode($0.span.bytes, label: label) }.joined().utf8).write(to: directory.url.appending(path: name))
        }
        let certificates = world.certificates
        try write("server", [certificates[0]], "CERTIFICATE")
        try write("sent", certificates.prefix(2), "CERTIFICATE")
        try write("trusted", world.trusted, "CERTIFICATE")
        try write("lists", world.lists, "X509 CRL")
        let output = (try? ExternalTool.run(#require(openssl), [
            "verify", "-attime", "\(time)", "-purpose", "sslserver", "-crl_check_all", "-CAfile", "trusted", "-untrusted", "sent",
        ] + (world.lists.isEmpty ? [] : ["-CRLfile", "lists"]) + ["server"], in: directory.url)) ?? ""
        // It exits with 2 when it refuses, and `run` throws what it said.
        let refusal = output.isEmpty ? try #require(throws: ExternalTool.Failure.self) {
            _ = try ExternalTool.run(#require(openssl), [
                "verify", "-attime", "\(time)", "-purpose", "sslserver", "-crl_check_all", "-CAfile", "trusted", "-untrusted", "sent",
            ] + (world.lists.isEmpty ? [] : ["-CRLfile", "lists"]) + ["server"], in: directory.url)
        }.description : nil
        if let expected = item.expected {
            let said = try #require(refusal, "OpenSSL accepted it")
            #expect(said.contains("error \(expected.openSSLCode) at"), "\(said)")
            #expect(said.contains(expected.description), "\(said)")
        } else {
            #expect(refusal == nil)
        }
    }

    /// Without lists nothing changes: an authority or a server trusted by itself is.
    @Test func withoutLists() throws {
        var world = World()
        world.middle.entries.append((World.serial, []))
        #expect(try verdict(world, nil) == nil)
        (world.trustsRoot, world.trustsMiddle) = (false, true)
        #expect(try verdict(world, nil) == nil)
        (world.trustsMiddle, world.trustsServer) = (false, true)
        #expect(try verdict(world, nil) == nil)
    }

    /// The host is looked at last.
    @Test func hostComesLast() throws {
        var world = World()
        #expect(try verdict(world, RevocationLists(der: world.lists), host: "b.test") == .hostNameMismatch)
        world.middle.entries.append((World.serial, []))
        #expect(try verdict(world, RevocationLists(der: world.lists), host: "b.test") == .revoked)
    }

    @Test func fields() throws {
        let der = World().middle.der, list = try X509RevocationList(derEncoded: der.span.bytes)
        #expect(list.issuer.commonName == "middle")
        #expect(list.thisUpdate.description == "2026-06-01T00:00:00Z")
        #expect(list.nextUpdate?.description == "2027-06-01T00:00:00Z")
        let certificates = World().certificates, serverDER = certificates[0], middleDER = certificates[1]
        let server = try X509Certificate(derEncoded: serverDER.span.bytes), middle = try X509Certificate(derEncoded: middleDER.span.bytes)
        // (Outside `#expect`, which can't take what borrows.)
        let isMiddles = list.isSigned(by: middle), isServers = list.isSigned(by: server)
        #expect(isMiddles && !isServers)
        let finding = try list.lookUp(server)
        #expect(!finding.isRevoked && !finding.hasUnknownCriticalExtension)
    }
}

struct HostileRevocationListTests {
    private static var revoked: World {
        var world = World()
        world.middle.entries += [(World.serial, DER.extension(21, [0x0A, 0x01, 0x01])), ([0x09], DER.extension(99, [0x05, 0x00]))]
        world.middle.extensions = [DER.extension(20, DER.integer([1])), DER.extension(28, isCritical: true, DER.sequence([0x81, 0x01, 0xFF]))]
        return world
    }

    /// Whatever byte is changed, and wherever it's cut, a list that has the certificate never says it's good.
    @Test func changedAndCut() throws {
        let world = Self.revoked, lists = world.lists, chain = Array(world.certificates.prefix(2)), store = try TrustStore(der: world.trusted)
        #expect(try verdict(world, RevocationLists(der: lists)) == .revoked)
        for offset in lists[0].indices {
            for mask: UInt8 in [0x01, 0x04, 0x80, 0xFF] {
                var changed = lists
                changed[0][offset] ^= mask
                guard let parsed = try? RevocationLists(der: changed) else { continue }
                #expect(try verdict(chain, store, parsed) != nil, "byte \(offset) ^ \(mask)")
            }
            #expect(throws: CertificateError.malformedRevocationList) { _ = try RevocationLists(der: [Array(lists[0][..<offset])]) }
        }
        #expect(throws: CertificateError.malformedRevocationList) { _ = try RevocationLists(der: [lists[0] + [0]]) }
    }

    /// Entries that aren't what they should be, in lists that are signed: refused, the server's own entry among them or not.
    @Test func malformedEntries() throws {
        let date = DER.time("260301000000Z"), number = DER.integer([5]), reason = DER.sequence(DER.extension(21, [0x0A, 0x01, 0x01]))
        // (The second would take back what the first says.)
        let reasons = DER.extension(21, [0x0A, 0x01, 0x01]) + DER.extension(21, [0x0A, 0x01, 0x08])
        let bad: [[UInt8]] = [
            number + date + DER.sequence(reasons), [], number, DER.integer([]) + date, DER.integer([0, 5]) + date, date + number, number + DER.time("2603010000Z"), number + date + number, number + date + reason + reason,
            number + date + DER.sequence(DER.extension(29, DER.sequence(DER.element(0xA4, DER.name("other"))))),
            number + date + DER.sequence(DER.extension(21, [0x02, 0x01, 0x01])), number + date + DER.sequence([0x30, 0x01]), number + [0x17, 0x40],
        ]
        for contents in bad {
            for entries in [DER.sequence(contents), DER.sequence(number, date) + DER.sequence(contents), DER.sequence(DER.integer(World.serial), date) + DER.sequence(contents)] {
                var world = World()
                world.hasMiddle = false
                let list = DER.signed(DER.sequence(
                    DER.integer([1]), DER.ecdsaWithSHA256, DER.name("middle"), DER.time("260601000000Z"), DER.time("270601000000Z"), DER.sequence(entries)
                ), by: World.middleKey)
                #expect(try verdict(world, RevocationLists(der: world.lists + [list])) == .malformedRevocationList, "\(contents)")
            }
        }
    }

    @Test func malformedText() {
        let good = PEM.encode(World().middle.der.span.bytes, label: "X509 CRL")
        for text in ["", "no lists", good.replacing("X509 CRL", with: "CERTIFICATE"), String(good.dropLast(26)), good + good.dropLast(26), good.replacing("\nMI", with: "\n!!"),
                     "-----BEGIN X509 CRL-----\n-----END X509 CRL-----\n", good + "-----BEGIN X509 CRL-----\nMIIB\n-----END X509 CRL-----\n"] {
            let bytes = Array(text.utf8)
            #expect(throws: CertificateError.malformedRevocationList) { _ = try RevocationLists(pem: bytes.span.bytes) }
            // What's before the damage stays.
            var lists = RevocationLists()
            _ = try? lists.add(pem: bytes.span.bytes)
            #expect(lists.count == (text.hasPrefix(good) ? 1 : 0))
        }
    }

    /// As many entries as a large authority's list has, and lists of one issuer, take as long as reading them.
    @Test(.timeLimit(.minutes(1))) func large() throws {
        var world = World()
        let reason = DER.extension(21, [0x0A, 0x01, 0x04])
        world.middle.entries = (0..<20_000).map { (index: Int) -> (serial: [UInt8], extensions: [UInt8]) in
            let serial = [0x10, UInt8(index >> 16), UInt8(index >> 8 & 0xFF), UInt8(index & 0xFF)]
            return (serial, index % 2 == 0 ? [] : reason)
        }
        #expect(try verdict(world, RevocationLists(der: world.lists)) == nil)
        world.middle.entries.append((World.serial, []))
        let lists = world.lists
        #expect(try verdict(world, RevocationLists(der: lists)) == .revoked)
        #expect(try verdict(world, RevocationLists(der: lists + Array(repeating: lists[0], count: 100))) == .revoked)
    }
}

// MARK: - OCSP

/// An OCSP response to be made: what `middle` says of the server's certificate.
private struct ResponsePlan {
    var status: [UInt8] = [0x80, 0x00]
    var issued = "20261231000000Z", next: String? = "20270102000000Z"
    var serial = World.serial, issuerName = DER.name("middle"), issuerKey = World.middleKey
    /// Whose statements come before and after the server's.
    var others: (before: [[UInt8]], after: [[UInt8]]) = ([], [])
    var signer = "middle", key = World.middleKey, namesKey = false
    var certificates: [[UInt8]] = []
    var extensions: [UInt8] = []
    var usesSHA256 = false

    static let sha1: [UInt8] = DER.sequence([0x06, 0x05, 0x2B, 0x0E, 0x03, 0x02, 0x1A], [0x05, 0x00])
    static let sha256: [UInt8] = DER.sequence([0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01])

    static func hash(_ bytes: [UInt8], _ usesSHA256: Bool = false) -> [UInt8] {
        usesSHA256 ? [UInt8](copying: SHA256.hash(bytes.span.bytes).span.bytes) : [UInt8](copying: SHA1.hash(bytes.span.bytes).span.bytes)
    }

    var statement: [UInt8] {
        let key = issuerKey.publicKey.x963Representation
        let identifier = DER.sequence(
            usesSHA256 ? Self.sha256 : Self.sha1, DER.element(0x04, Self.hash(issuerName, usesSHA256)), DER.element(0x04, Self.hash(key, usesSHA256)), DER.integer(serial)
        )
        return DER.sequence(identifier, status, DER.time(issued), next.map { DER.element(0xA0, DER.time($0)) } ?? [])
    }

    var der: [UInt8] {
        let signerID = namesKey ? DER.element(0xA2, DER.element(0x04, Self.hash(key.publicKey.x963Representation))) : DER.element(0xA1, DER.name(signer))
        return response(signerID, DER.sequence((others.before + [statement] + others.after).flatMap(\.self)))
    }

    func response(_ signerID: [UInt8], _ statements: [UInt8]) -> [UInt8] {
        let data = DER.sequence(signerID, DER.time("20261231000000Z"), statements, extensions)
        let basic = DER.sequence(
            data, DER.ecdsaWithSHA256, DER.element(0x03, [0], key.signature(for: data.span.bytes, additionalData: RawSpan()).derRepresentation),
            certificates.isEmpty ? [] : DER.element(0xA0, DER.sequence(certificates.flatMap(\.self)))
        )
        return Self.wrapped(basic)
    }

    static func wrapped(_ basic: [UInt8]) -> [UInt8] {
        DER.sequence([0x0A, 0x01, 0x00], DER.element(0xA0, DER.sequence([0x06, 0x09, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01, 0x01], DER.element(0x04, basic))))
    }

    static func revoked(_ reason: UInt8?) -> [UInt8] { DER.element(0xA1, DER.time("20260301000000Z"), reason.map { DER.element(0xA0, [0x0A, 0x01, $0]) } ?? []) }

    /// A certificate for signing responses, or for something else, by an authority.
    static func responder(usage: UInt8? = 9, by issuer: String = "middle", _ issuerKey: P256.PrivateKey = World.middleKey, end: String = "270701000000Z", with extensions: [[UInt8]] = []) -> [UInt8] {
        let purpose = usage.map { [DER.extension(37, DER.sequence([0x06, 0x08, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, $0]))] } ?? []
        return World.certificate("responder", World.otherKey, [0x77], by: issuer, issuerKey, end: end, purpose + extensions)
    }

    /// Signed by `responder`, whose certificate comes along.
    mutating func delegate(_ certificate: [UInt8]) { (signer, key, certificates) = ("responder", World.otherKey, [certificate]) }
}

struct ResponseCase: CustomTestStringConvertible {
    var testDescription: String
    var expected: CertificateStatusError?
    fileprivate var change: @Sendable (inout ResponsePlan) -> Void

    fileprivate init(_ name: String, _ expected: CertificateStatusError?, _ change: @escaping @Sendable (inout ResponsePlan) -> Void) {
        (testDescription, self.expected, self.change) = (name, expected, change)
    }

    /// `id-pkix-ocsp-nocheck`.
    private static let noCheck: [UInt8] = DER.sequence([0x06, 0x09, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01, 0x05], DER.element(0x04, [0x05, 0x00]))
    private static func other(_ change: (inout ResponsePlan) -> Void) -> [UInt8] {
        var plan = ResponsePlan(serial: [0x05])
        change(&plan)
        return plan.statement
    }

    static let all: [ResponseCase] = [
        Self("good", nil) { _ in },
        Self("signer by key", nil) { $0.namesKey = true },
        Self("without an end", nil) { $0.next = nil },
        Self("revoked", .revoked(reason: 1)) { $0.status = ResponsePlan.revoked(1) },
        Self("revoked without a reason", .revoked(reason: nil)) { $0.status = ResponsePlan.revoked(nil) },
        Self("unknown", .unknown) { $0.status = [0x82, 0x00] },
        Self("another certificate", .otherCertificate) { $0.serial = [0x05] },
        Self("among others", nil) { $0.others = ([other { $0.status = ResponsePlan.revoked(1) }], [other { $0.serial = [0x06] }]) },
        Self("two statements: the first counts", nil) { $0.others.after = [other { ($0.serial, $0.status) = (World.serial, ResponsePlan.revoked(1)) }] },
        Self("by SHA-256", .otherCertificate) { $0.usesSHA256 = true },
        Self("by SHA-256 and SHA-1", nil) { $0.others.before = [other { $0.usesSHA256 = true }] },
        Self("and another issuer's", .untrusted) { $0.others.after = [other { $0.issuerName = DER.name("root") }] },
        Self("another issuer of the name", .untrusted) { $0.issuerKey = World.otherKey },
        // The time is 2027-01-01.
        Self("four days old", nil) { ($0.issued, $0.next) = ("20261228000000Z", nil) },
        Self("a second older", .outdated) { ($0.issued, $0.next) = ("20261227235959Z", nil) },
        Self("five minutes ahead", nil) { $0.issued = "20270101000500Z" },
        Self("a second more", .outdated) { $0.issued = "20270101000501Z" },
        Self("over for five minutes", nil) { $0.next = "20261231235500Z" },
        Self("for a second more", .outdated) { $0.next = "20261231235459Z" },
        Self("over before it began", .outdated) { ($0.issued, $0.next) = ("20270101000100Z", "20270101000000Z") },
        Self("a wrong signature", .untrusted) { $0.key = World.otherKey },
        Self("delegated", nil) { $0.delegate(ResponsePlan.responder()) },
        Self("delegated, by key", nil) {
            $0.delegate(ResponsePlan.responder())
            $0.namesKey = true
        },
        Self("delegated for something else", .untrusted) { $0.delegate(ResponsePlan.responder(usage: 1)) },
        Self("delegated for nothing", .untrusted) { $0.delegate(ResponsePlan.responder(usage: nil, with: [DER.keyUsage(0x80)])) },
        Self("delegated by the root", .untrusted) { $0.delegate(ResponsePlan.responder(by: "root", World.rootKey)) },
        Self("delegated by nobody", .untrusted) { $0.delegate(ResponsePlan.responder(World.otherKey)) },
        Self("delegated until lately", .untrusted) { $0.delegate(ResponsePlan.responder(end: "261231000000Z")) },
        Self("delegated critically", .untrusted) { $0.delegate(ResponsePlan.responder(with: [DER.extension(99, isCritical: true, [0x05, 0x00])])) },
        Self("delegated without check", nil) { $0.delegate(ResponsePlan.responder(with: [noCheck])) },
        Self("delegated to someone absent", .untrusted) {
            $0.delegate([])
            $0.certificates = []
        },
        Self("by the root", .untrusted) { ($0.signer, $0.key) = ("root", World.rootKey) },
        Self("by the server", .untrusted) { ($0.signer, $0.key) = ("server", World.serverKey) },
        Self("no statement", .untrusted) { $0.serial = [] },
    ]
}

struct StapledResponseTests {
    private static let chain = Array(World().certificates.prefix(2)), root = World().certificates[2]

    private func verdict(_ response: [UInt8]?, chain: [[UInt8]] = chain, trusted: [[UInt8]] = [root], _ lists: RevocationLists? = nil) throws -> CertificateStatusError? {
        var verifier = try CertificateVerifier(trustStore: TrustStore(der: trusted))
        verifier.revocationLists = lists
        do {
            try verifier.verifyStatus(response, chain: chain, unixTime: time)
            return nil
        } catch { return error }
    }

    private func response(_ item: ResponseCase) -> [UInt8] {
        var plan = ResponsePlan()
        item.change(&plan)
        return plan.serial.isEmpty ? plan.response(DER.element(0xA1, DER.name("middle")), DER.sequence()) : plan.der
    }

    @Test(arguments: ResponseCase.all) func verdictIsExpected(_ item: ResponseCase) throws {
        #expect(try verdict(response(item)) == item.expected)
    }

    /// The same as `openssl ocsp`, which verifies as curl does; what it says of times and statements is its own.
    @Test(.enabled(if: openssl != nil, "OpenSSL 4 isn't installed"), arguments: ResponseCase.all) func openSSLAgrees(_ item: ResponseCase) throws {
        let directory = try TemporaryDirectory(prefix: "status")
        defer { directory.remove() }
        for (name, certificate) in zip(["server", "middle", "root"], Self.chain + [Self.root]) {
            try Data(PEM.encode(certificate.span.bytes, label: "CERTIFICATE").utf8).write(to: directory.url.appending(path: name))
        }
        let all = (Self.chain + [Self.root]).map { PEM.encode($0.span.bytes, label: "CERTIFICATE") }.joined()
        try Data(all.utf8).write(to: directory.url.appending(path: "path"))
        try Data(response(item)).write(to: directory.url.appending(path: "response"))
        // (`-verify_other` is the server's path, as curl gives it. What it says goes to standard error, whatever its exit code.)
        let command = try "\(#require(openssl)) ocsp -respin response -CAfile root -verify_other path -issuer middle -cert server -attime \(time) -no_nonce 2>&1; true"
        let said = try ExternalTool.run("/bin/sh", ["-c", command], in: directory.url)
        #expect(said.contains("Response verify OK") == (item.expected != .untrusted), "\(said)")
    }

    @Test func trust() throws {
        let good = ResponsePlan().der
        #expect(try verdict(nil) == .missing)
        #expect(try verdict(good, trusted: [World().certificates[1]]) == nil)
        #expect(try verdict(good, trusted: []) == .untrusted)
        #expect(try verdict(good, chain: [Self.chain[0]]) == .untrusted)
        #expect(try verdict(good, chain: []) == .untrusted)
        // A server's certificate that's trusted itself, without its issuer.
        #expect(try verdict(good, chain: [Self.chain[0]], trusted: [Self.chain[0]]) == .untrusted)
    }

    /// With lists, whoever the issuer lets sign must be on none, unless its certificate says not to look.
    @Test func delegatesAreChecked() throws {
        let noCheck: [UInt8] = DER.sequence([0x06, 0x09, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01, 0x05], DER.element(0x04, [0x05, 0x00]))
        var world = World(), plan = ResponsePlan(), unchecked = ResponsePlan()
        plan.delegate(ResponsePlan.responder())
        unchecked.delegate(ResponsePlan.responder(with: [noCheck]))
        #expect(try verdict(plan.der, RevocationLists(der: world.lists)) == nil)
        world.middle.entries.append(([0x77], []))
        #expect(try verdict(plan.der, RevocationLists(der: world.lists)) == .untrusted)
        #expect(try verdict(unchecked.der, RevocationLists(der: world.lists)) == nil)
    }

    @Test func unsuccessful() throws {
        for (status, name) in [(1, "malformedrequest"), (2, "internalerror"), (3, "trylater"), (5, "sigrequired"), (6, "unauthorized"), (4, "(UNKNOWN)"), (99, "(UNKNOWN)")] {
            let error = try #require(try verdict(DER.sequence([0x0A, 0x01, UInt8(status)])))
            #expect(error == .unsuccessful(status))
            #expect(error.description == "Invalid OCSP response status: \(name) (\(status))")
        }
        #expect(CertificateStatusError.revoked(reason: 1).description == "SSL certificate revocation reason: keyCompromise (1)")
        #expect(CertificateStatusError.revoked(reason: nil).description == "SSL certificate revocation reason: (UNKNOWN) (-1)")
    }

    /// Whatever byte is changed, and wherever it's cut, a response that says revoked never says good.
    @Test func changedAndCut() throws {
        var plan = ResponsePlan()
        plan.status = ResponsePlan.revoked(4)
        plan.delegate(ResponsePlan.responder())
        let response = plan.der
        #expect(try verdict(response) == .revoked(reason: 4))
        for offset in response.indices {
            for mask: UInt8 in [0x01, 0x04, 0x21, 0x80, 0xFF] {
                var changed = response
                changed[offset] ^= mask
                #expect(try verdict(changed) != nil, "byte \(offset) ^ \(mask)")
            }
            #expect(try verdict(Array(response[..<offset])) == .malformed)
        }
        #expect(try verdict(response + [0]) == .malformed)
    }

    @Test func malformed() throws {
        let good = ResponsePlan(), name = DER.element(0xA1, DER.name("middle"))
        let own = good.statement, statements: [[UInt8]] = [[], DER.sequence(), [0x30, 0x05], DER.sequence(DER.sequence(ResponsePlan.sha1)), Array(own.dropLast()) + [0x58], own + [0x05]]
        for statement in statements {
            #expect(try verdict(good.response(name, DER.sequence(good.statement + statement))) == (statement.isEmpty ? nil : .malformed))
        }
        let signers: [[UInt8]] = [[], DER.element(0xA3, DER.name("middle")), DER.element(0xA1, []), DER.element(0xA2, [0x05, 0x00])]
        for signer in signers {
            #expect(try verdict(good.response(signer, DER.sequence(good.statement))) == .malformed)
        }
        let responses: [[UInt8]] = [[], DER.sequence(), DER.sequence([0x0A, 0x01, 0x00]), DER.sequence([0x02, 0x01, 0x00]), DER.sequence([0x0A, 0x00]), ResponsePlan.wrapped([]), ResponsePlan.wrapped(DER.sequence())]
        for response in responses {
            #expect(try verdict(response) == .malformed)
        }
    }

    /// As many statements as fit in what a handshake takes: the issuer is hashed once for all.
    @Test(.timeLimit(.minutes(1))) func many() throws {
        var plan = ResponsePlan()
        plan.others.before = (0..<400).map { index in ResponsePlan(serial: [0x10, UInt8(index >> 8), UInt8(index & 0xFF)]).statement }
        #expect(try verdict(plan.der) == nil)
    }
}
