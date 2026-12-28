import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing
import Unwrap

/// The archive-coverage set (`Tools/test-data fetch archive-coverage`, made by Disk/Fixtures/archive-coverage): one
/// tree with every case an expansion meets (thousands of small files, large ones, 24 levels, long and Unicode names,
/// every kind of link, extended attributes, ACLs, flags, APFS-compressed files), archived by `aa` with every codec, by
/// `aea` with every profile, and by `ditto` and Info-ZIP, each with the reference tool's manifest made when the set was.
///
/// The formats' own tests compare every attribute with the reference tool's tree (NativeAEA, NativeZipArchive). These
/// check what the app adds, through its live expander and inspector as a person meets them: the credentials it asks
/// for, in order, and takes as a person pastes them; where the expansion lands (a folder named for the archive around
/// many items, a single one moved out); the whole tree, item by item, by structure and contents; the archive's
/// quarantine on everything; nothing staged left behind; and the inspector's catalog holding every item.
enum Coverage {
    static let set = "archive-coverage"

    static var isAvailable: Bool { (try? TestData.file(set: set, name: "aa.json")) != nil }

    static func file(_ name: String) throws -> URL {
        try TestData.file(set: set, name: name)
    }

    /// One credential the app asks for, and the set's file holding what the person enters.
    struct Ask: Sendable {
        let kind: CredentialKind
        let file: String
    }

    /// One archive of the set: what the app asks for, in order, and what it makes.
    struct Case: Sendable, CustomTestStringConvertible {
        let archive: String
        let manifest: String
        var asks: [Ask] = []

        var testDescription: String { archive }
        /// The single top-level folder the archive holds (moved out), or `nil`: several items, in a folder named for it.
        var topFolder: String? { manifest == "aa.json" ? nil : "tree" }
        var expandedName: String { topFolder ?? String(archive.prefix { $0 != "." }) }
    }

    static let cases: [Case] = ["raw", "lzfse-1m", "lzma-256k", "lz4-64k", "zlib-4m", "lzbitmap-16k", "lzraven-1m"].map {
        Case(archive: "tree-\($0).aar", manifest: "aa.json")
    } + [
        Case(archive: "tree-p0-lzma-1m.aea", manifest: "aa.json", asks: [Ask(kind: .signingPublicKey, file: "signing.pub.pem")]),
        Case(archive: "tree-p1-lzfse-64k.aea", manifest: "aa.json", asks: [Ask(kind: .key, file: "symmetric.key")]),
        Case(archive: "tree-p2-lz4-1m.aea", manifest: "aa.json", asks: [Ask(kind: .key, file: "symmetric.key"), Ask(kind: .signingPublicKey, file: "signing.pub.pem")]),
        Case(archive: "tree-p3-zlib-256k.aea", manifest: "aa.json", asks: [Ask(kind: .recipientPrivateKey, file: "recipient.pem")]),
        Case(archive: "tree-p4-lzbitmap-1m.aea", manifest: "aa.json", asks: [Ask(kind: .recipientPrivateKey, file: "recipient.pem"), Ask(kind: .signingPublicKey, file: "signing.pub.pem")]),
        Case(archive: "tree-p5-none-4m.aea", manifest: "aa.json", asks: [Ask(kind: .password, file: "password.txt")]),
        Case(archive: "tree-ditto.zip", manifest: "ditto.json"),
        Case(archive: "tree-zip-y.zip", manifest: "zip-y.json"),
    ]

    /// The reference tree, relative to what the app publishes.
    ///
    /// ZIP names come out decomposed, whatever the archive's bytes, as Archive Utility writes them (measured
    /// 2026-11-21, `Disk/RESULTS.md`; `ditto -x -k`, whose trees the manifests record, keeps them as archived): the
    /// expected names are decomposed here independently (Unicode's canonical decomposition, not the file system
    /// representation the expander uses). Link targets stay as stored.
    static func expected(_ item: Case) throws -> TreeManifest {
        var manifest = try TreeManifest(contentsOf: file(item.manifest))
        if item.archive.hasSuffix(".zip") {
            for index in manifest.items.indices {
                manifest.items[index].path = manifest.items[index].path.decomposedStringWithCanonicalMapping
            }
        }
        return item.topFolder.map { manifest.subtree("\($0)/") } ?? manifest
    }

    /// What the app compares: which items there are, what they are, and what they hold. (Modes, times, flags,
    /// attributes, and ACLs are the formats' to match, item by item, in their own tests.)
    static let comparedFields: Set<ManifestDifference.Field> = [.missing, .unexpected, .type, .size, .sha256, .target, .links]

    static let quarantine = Array("0081;673e3000;Safari;11111111-2222-3333-4444-555555555555".utf8)

    /// Answers the app's requests one by one, as the person would: each answer must be the one asked for next, and
    /// the outcome after the last is the operation's.
    static func answering<Outcome>(
        _ item: Case,
        request: (Outcome) -> CredentialRequest?,
        _ operation: (ArchiveCredentials) async -> Outcome
    ) async throws -> Outcome {
        var credentials = ArchiveCredentials()
        var outcome = await operation(credentials)
        for ask in item.asks {
            #expect(request(outcome) == CredentialRequest(kind: ask.kind), "\(item.archive): asked for \(String(describing: request(outcome)))")
            credentials[ask.kind] = try String(contentsOf: file(ask.file), encoding: .utf8)
            outcome = await operation(credentials)
        }
        return outcome
    }
}

@Suite(.enabled(if: Coverage.isAvailable, "needs Tools/test-data fetch archive-coverage"), .ownThreads(timeLimit: .seconds(30)), .diskLifetimes)
struct CoverageTests {
    /// A P-256 public key that signed nothing in the set.
    static let otherSigner = """
    -----BEGIN PUBLIC KEY-----
    MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEedj+V+b2yWZt4XKLfB68UOVfhbTI
    mZiWuDoVlTbrlZQBkxfxaqTuC2inlqwTyvwqrpVWzKV8Jbf8wkH8TLMWcw==
    -----END PUBLIC KEY-----
    """

    @Test(arguments: Coverage.cases)
    func `expands as a person meets it`(_ item: Coverage.Case) async throws {
        try await withTemporaryDirectory { directory in
            // A clone (APFS): the expansion goes beside the archive, never into TestData.
            let archive = directory.appending(path: item.archive)
            try FileManager.default.copyItem(at: Coverage.file(item.archive), to: archive)
            #expect(setxattr(archive.path, "com.apple.quarantine", Coverage.quarantine, Coverage.quarantine.count, 0, 0) == 0)

            let expander = LiveArchiveExpander(journal: nil)
            let outcome = try await Coverage.answering(item, request: { outcome in
                if case let .needsCredential(request) = outcome { request } else { nil }
            }) { credentials in
                await expander.expand(archive, id: UUID(), credentials: credentials)
            }
            let expanded = directory.appending(path: item.expandedName)
            #expect(outcome == .expanded(expanded))

            // Nothing but the archive and what it held: no staging left.
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == [item.archive, item.expandedName].sorted())
            let actual = try TreeManifest(of: expanded, ignoringAttributes: [SystemAttributes.provenance])
            let expected = try Coverage.expected(item)
            let differences = actual.differences(from: expected).filter { Coverage.comparedFields.contains($0.field) }
            #expect(differences.isEmpty, "\(item.archive):\n\(differences.prefix(20).map(\.description).joined(separator: "\n"))")
            #expect(actual.items.count == expected.items.count, "\(item.archive)")
            // The archive's quarantine on every item it made, links included, and on the folder around them.
            let unquarantined = actual.items.filter { $0.xattrs?["com.apple.quarantine"] == nil }.map(\.path)
            #expect(unquarantined.isEmpty, "\(item.archive): \(unquarantined.prefix(10))")
            #expect(getxattr(expanded.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0)
        }
    }

    /// A wrong answer is asked for again (marked a retry), with nothing left beside the archive; a public key pasted
    /// into the one-line field (its line breaks become spaces) is taken.
    @Test func `wrong credentials are asked for again`() async throws {
        try await withTemporaryDirectory { directory in
            let expander = LiveArchiveExpander(journal: nil)
            func expand(_ name: String, _ values: [CredentialKind: String]) async throws -> ExpansionOutcome {
                let archive = directory.appending(path: name)
                if !FileManager.default.fileExists(atPath: archive.path) {
                    try FileManager.default.copyItem(at: Coverage.file(name), to: archive)
                }
                return await expander.expand(archive, id: UUID(), credentials: ArchiveCredentials(values: values))
            }
            func retry(_ kind: CredentialKind) -> ExpansionOutcome { .needsCredential(CredentialRequest(kind: kind, isRetry: true)) }
            let key = try String(contentsOf: Coverage.file("symmetric.key"), encoding: .utf8)
            let pem = try String(contentsOf: Coverage.file("signing.pub.pem"), encoding: .utf8)

            #expect(try await expand("tree-p5-none-4m.aea", [.password: "wrong"]) == retry(.password))
            #expect(try await expand("tree-p1-lzfse-64k.aea", [.key: "not a key"]) == retry(.key))
            #expect(try await expand("tree-p1-lzfse-64k.aea", [.key: String(repeating: "0", count: 64)]) == retry(.key))
            #expect(try await expand("tree-p2-lz4-1m.aea", [.key: key, .signingPublicKey: "nonsense"]) == retry(.signingPublicKey))
            // A valid public key, but not the signer's. Signed and encrypted (profile 2), it reads as a wrong key: AEA
            // derives the main key from the key and the signer's public key together (NativeAEA/FORMAT.md), so either
            // being wrong fails the same header check, and the key is what's asked for again.
            let wrongSigner = try await expand("tree-p2-lz4-1m.aea", [.key: key, .signingPublicKey: Self.otherSigner])
            #expect(wrongSigner == retry(.key), "\(wrongSigner)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["tree-p1-lzfse-64k.aea", "tree-p2-lz4-1m.aea", "tree-p5-none-4m.aea"])
            // Signed only (profile 0): the signature is what fails, and the signer's key is asked for again.
            let wrongSignerUnencrypted = try await expand("tree-p0-lzma-1m.aea", [.signingPublicKey: Self.otherSigner])
            #expect(wrongSignerUnencrypted == retry(.signingPublicKey), "\(wrongSignerUnencrypted)")

            let oneLine = pem.replacing("\n", with: " ")
            #expect(try await expand("tree-p0-lzma-1m.aea", [.signingPublicKey: oneLine]) == .expanded(directory.appending(path: "tree-p0-lzma-1m")))

            // Encrypted for a recipient (profile 3): text that isn't a private key, a public key, and a valid scalar
            // that isn't the recipient's are each asked for again; the recipient's PEM pasted on one line is taken.
            let recipient = try String(contentsOf: Coverage.file("recipient.pem"), encoding: .utf8)
            #expect(try await expand("tree-p3-zlib-256k.aea", [.recipientPrivateKey: "nonsense"]) == retry(.recipientPrivateKey))
            #expect(try await expand("tree-p3-zlib-256k.aea", [.recipientPrivateKey: pem]) == retry(.recipientPrivateKey))
            #expect(try await expand("tree-p3-zlib-256k.aea", [.recipientPrivateKey: String(repeating: "11", count: 32)]) == retry(.recipientPrivateKey))
            let oneLineRecipient = recipient.replacing("\n", with: " ")
            #expect(try await expand("tree-p3-zlib-256k.aea", [.recipientPrivateKey: oneLineRecipient]) == .expanded(directory.appending(path: "tree-p3-zlib-256k")))
            // Signed too (profile 4), with the wrong signer: the main key depends on both, as profile 2's does.
            let wrongSignerRecipient = try await expand("tree-p4-lzbitmap-1m.aea", [.recipientPrivateKey: recipient, .signingPublicKey: Self.otherSigner])
            #expect(wrongSignerRecipient == retry(.recipientPrivateKey), "\(wrongSignerRecipient)")
        }
    }

    @Test(arguments: Coverage.cases)
    func `the inspector's catalog holds every item`(_ item: Coverage.Case) async throws {
        let inspector = LiveArchiveInspector()
        let id = UUID()
        defer { inspector.close(id) }
        let archive = try Coverage.file(item.archive)
        let outcome = try await Coverage.answering(item, request: { outcome in
            if case let .needsCredential(request) = outcome { request } else { nil }
        }) { credentials in
            await inspector.read(archive, id: id, credentials: credentials)
        }
        #expect(outcome == .read)
        // Every item of the reference tree is a node of the catalog, at its path. (`ditto -x -k` leaves the attributes of the names too long for it
        // to merge under `__MACOSX`: here they're the files' own.)
        var manifest = try TreeManifest(contentsOf: Coverage.file(item.manifest))
        manifest.items.removeAll { $0.path == "__MACOSX" || $0.path.hasPrefix("__MACOSX/") }
        let missing = manifest.items.map(\.path).filter { inspector.node(in: id, at: $0) == nil }
        #expect(missing.isEmpty, "\(item.archive): \(missing.prefix(10))")
        // The outline's top level is the archive's.
        let top = Set(manifest.items.map { String($0.path.prefix { $0 != "/" }) })
        #expect(await Set(inspector.outline(of: id).filter { $0.depth == 0 }.map(\.name)) == top)
        // A search finds the long names (folder "long-names") and shows them in their folder.
        let summary = await inspector.search(of: id, for: "long-names")
        #expect(summary?.matches == 1, "\(item.archive): \(String(describing: summary))")
    }
}
