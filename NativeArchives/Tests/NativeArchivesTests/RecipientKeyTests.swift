import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeArchives
import Testing

/// `.aea` profiles 3 and 4 (encrypted for a recipient's P-256 private key; 4 also signed) through the archive layer
/// and `unwrap`: the recipient's key asked for, asked again after malformed text or another key, and taken as a PEM
/// (with or without its line breaks) or a scalar; profile 4's signer asked for after it. The archives are made by
/// `aea` per test from fixed keys.
@Suite(.diskLifetimes) struct RecipientKeyTests {
    /// Fixed P-256 key pairs (`openssl ecparam -name prime256v1 -genkey -noout`, scalars without a leading zero byte,
    /// which `aea` refuses), so no test generates keys.
    enum Keys {
        static let recipientSEC1 = """
        -----BEGIN EC PRIVATE KEY-----
        MHcCAQEEIGYI+Gh+R2ZJt7AUwUV8VI4yiJR9UKhPm+JJzKgsOUP1oAoGCCqGSM49
        AwEHoUQDQgAECRQNwqZPJKmKjFcPC1tyX2V7h5gTcW98uxvXl8PQ8cG3lX7k2oOW
        m/ipj9N3N948/OUOdRVU3CBW/eNvcx3/rQ==
        -----END EC PRIVATE KEY-----

        """
        static let recipientPKCS8 = """
        -----BEGIN PRIVATE KEY-----
        MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgZgj4aH5HZkm3sBTB
        RXxUjjKIlH1QqE+b4knMqCw5Q/WhRANCAAQJFA3Cpk8kqYqMVw8LW3JfZXuHmBNx
        b3y7G9eXw9DxwbeVfuTag5ab+KmP03c33jz85Q51FVTcIFb9429zHf+t
        -----END PRIVATE KEY-----

        """
        static let recipientScalar = "6608f8687e476649b7b014c1457c548e3288947d50a84f9be249cca82c3943f5"
        static let recipientPublic = """
        -----BEGIN PUBLIC KEY-----
        MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAECRQNwqZPJKmKjFcPC1tyX2V7h5gT
        cW98uxvXl8PQ8cG3lX7k2oOWm/ipj9N3N948/OUOdRVU3CBW/eNvcx3/rQ==
        -----END PUBLIC KEY-----

        """
        /// The signer's; as a recipient's key, a valid one that isn't the recipient's.
        static let signerSEC1 = """
        -----BEGIN EC PRIVATE KEY-----
        MHcCAQEEIM1gAicMIVVAHx8EUVbu11YbKg+e79Ey6TGbMaBO9uOQoAoGCCqGSM49
        AwEHoUQDQgAEsVZPqLRzxxc4yyX0QHatcJSA3Bb5u3pAGIlLWbZDs83AWa3KiPvB
        ew7w7lAjTkrQailHx5XgDvFFVXCm11Kb5Q==
        -----END EC PRIVATE KEY-----

        """
        static let signerPublic = """
        -----BEGIN PUBLIC KEY-----
        MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEsVZPqLRzxxc4yyX0QHatcJSA3Bb5
        u3pAGIlLWbZDs83AWa3KiPvBew7w7lAjTkrQailHx5XgDvFFVXCm11Kb5Q==
        -----END PUBLIC KEY-----

        """
    }

    /// A tree of a few files, archived by `aa` and encrypted by `aea` for the fixed recipient (profile 4 signed by the
    /// fixed signer), and the key files beside them.
    struct Fixture {
        let directory: TemporaryDirectory
        let files: [String: [UInt8]]

        init() throws {
            directory = try TemporaryDirectory(prefix: "RecipientKeyTests", resolvingSymbolicLinks: true)
            let tree = directory.path("tree")
            var files: [String: [UInt8]] = [:]
            for (index, size) in [0, 1_000, 300_001].enumerated() {
                files["tree/dir/f\(index)"] = SampleBytes.random(size, seed: UInt64(index + 1))
            }
            try FileManager.default.createDirectory(at: tree.appending(path: "dir"), withIntermediateDirectories: true)
            for (path, bytes) in files {
                try Data(bytes).write(to: directory.path(path))
            }
            self.files = files
            for (name, text) in [
                ("recipient.pem", Keys.recipientSEC1), ("recipient.pub.pem", Keys.recipientPublic),
                ("signer.pem", Keys.signerSEC1), ("signer.pub.pem", Keys.signerPublic),
            ] {
                try Data(text.utf8).write(to: directory.path(name))
            }
            let aa = try #require(ExternalTool.systemTool("aa"))
            let aea = try #require(ExternalTool.systemTool("aea"))
            try ExternalTool.run(aa, ["archive", "-d", directory.url.path, "-subdir", "tree", "-o", path("tree.aar")])
            for profile in [3, 4] {
                try ExternalTool.run(aea, [
                    "encrypt", "-profile", String(profile), "-i", path("tree.aar"), "-o", path("p\(profile).aea"),
                    "-recipient-pub", path("recipient.pub.pem"),
                ] + (profile == 4 ? ["-sign-priv", path("signer.pem")] : []))
            }
        }

        func path(_ name: String) -> String { directory.path(name).path(percentEncoded: false) }

        func remove() { directory.remove() }

        /// The archive's one top-level folder, `tree`, expanded beside it (as "tree 2", the source tree being there)
        /// with every file's bytes.
        func expectExpanded(_ expanded: ArchiveExpansion.Result) throws {
            let folder = URL(filePath: expanded.path.string)
            #expect(folder.deletingLastPathComponent().standardizedFileURL == directory.url.standardizedFileURL)
            for (path, bytes) in files {
                let file = folder.appending(path: String(path.dropFirst("tree/".count)))
                #expect(try Array(Data(contentsOf: file)) == bytes, "\(path)")
            }
        }
    }

    static let toolsAvailable = ExternalTool.systemTool("aea") != nil && ExternalTool.systemTool("aa") != nil

    /// What opening asks for, or `nil` when it opens (and is closed again).
    private static func request(_ path: String, _ values: [CredentialKind: String]) -> CredentialRequest? {
        do throws(ArchiveError) {
            let archive = try Archive.open(FilePath(path), credentials: ArchiveCredentials(values: values))
            archive.close()
            return nil
        } catch {
            guard case let .credential(request) = error else {
                Issue.record("\(path): \(error)")
                return nil
            }
            return request
        }
    }

    @Test(.enabled(if: toolsAvailable, "needs aa and aea"))
    func profile3AsksForTheRecipientsKey() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let p3 = fixture.path("p3.aea")
        #expect(Self.request(p3, [:]) == CredentialRequest(kind: .recipientPrivateKey))
        // Malformed, a public key, and a valid key that isn't the recipient's: asked again.
        for text in ["nonsense", Keys.recipientPublic, String(Keys.recipientScalar.dropLast(2)), Keys.signerSEC1] {
            #expect(Self.request(p3, [.recipientPrivateKey: text]) == CredentialRequest(kind: .recipientPrivateKey, isRetry: true), "\(text)")
        }
        // A one-line field's forms, PKCS #8, and the scalar.
        for text in [
            Keys.recipientSEC1, Keys.recipientSEC1.replacing("\n", with: " "), Keys.recipientPKCS8.replacing("\n", with: " "),
            Keys.recipientScalar, "hex:\(Keys.recipientScalar)",
        ] {
            #expect(Self.request(p3, [.recipientPrivateKey: text]) == nil, "\(text)")
        }
        let credentials = ArchiveCredentials(values: [.recipientPrivateKey: Keys.recipientSEC1.replacing("\n", with: " ")])
        let archive = try Archive.open(FilePath(p3), credentials: credentials)
        #expect(archive.format == .appleEncryptedArchive)
        let listed = try await Set(archive.catalog().map(\.path.description))
        #expect(listed.isSuperset(of: fixture.files.keys), "\(listed)")
        #expect(try await archive.verify().isEmpty)
        archive.close()
        let expanded = try await ArchiveExpansion.expand(FilePath(p3), credentials: credentials)
        await ArchiveExpansion.waitForRemovals()
        try fixture.expectExpanded(expanded)
    }

    /// Profile 4: the recipient's key first, then the signer's (no certificate chain); a wrong signer reads as a wrong
    /// recipient's key (the main key derives from both, as profile 2's from its key and signer).
    @Test(.enabled(if: toolsAvailable, "needs aa and aea"))
    func profile4AsksForTheRecipientsKeyThenTheSigner() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let p4 = fixture.path("p4.aea")
        #expect(Self.request(p4, [:]) == CredentialRequest(kind: .recipientPrivateKey))
        #expect(Self.request(p4, [.recipientPrivateKey: Keys.recipientPKCS8]) == CredentialRequest(kind: .signingPublicKey))
        #expect(Self.request(p4, [.recipientPrivateKey: "nonsense", .signingPublicKey: Keys.signerPublic]) == CredentialRequest(kind: .recipientPrivateKey, isRetry: true))
        #expect(Self.request(p4, [.recipientPrivateKey: Keys.signerSEC1, .signingPublicKey: Keys.signerPublic]) == CredentialRequest(kind: .recipientPrivateKey, isRetry: true))
        #expect(Self.request(p4, [.recipientPrivateKey: Keys.recipientSEC1, .signingPublicKey: Keys.recipientPublic]) == CredentialRequest(kind: .recipientPrivateKey, isRetry: true))
        let credentials = ArchiveCredentials(values: [.recipientPrivateKey: Keys.recipientSEC1, .signingPublicKey: Keys.signerPublic.replacing("\n", with: " ")])
        let expanded = try await ArchiveExpansion.expand(FilePath(p4), credentials: credentials)
        await ArchiveExpansion.waitForRemovals()
        #expect(expanded.summary.files == fixture.files.count)
        try fixture.expectExpanded(expanded)
    }

    /// `unwrap --recipient-key-file`: a PEM, a raw scalar's file, standard input; with `--signer-key-file` (NativeAEA's
    /// reader directly); without it, the error names the option.
    @Test(.enabled(if: toolsAvailable && UnwrapExecutable.path != nil, "needs aa, aea, and the unwrap executable"), .timeLimit(.minutes(1)))
    func theCommandLineTakesTheRecipientsKeyFile() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = fixture.directory.path("recipient.key")
        try Data([UInt8](hexadecimal: Keys.recipientScalar)).write(to: raw)
        let environment = try [
            "UNWRAP": #require(UnwrapExecutable.path), "P3": fixture.path("p3.aea"), "P4": fixture.path("p4.aea"),
            "K": fixture.path("recipient.pem"), "RAW": raw.path(percentEncoded: false), "S": fixture.path("signer.pub.pem"),
        ]
        let missing = try UnwrapExecutable.shell(#""$UNWRAP" list "$P3""#, environment)
        #expect(missing.status == 1)
        #expect(missing.errors.contains("recipient’s private key") && missing.errors.contains("--recipient-key-file"), "\(missing.errors)")
        let wrong = try UnwrapExecutable.shell(#""$UNWRAP" list --recipient-key-file "$S" "$P3""#, environment)
        #expect(wrong.status == 1, "\(wrong.output)")
        for script in [
            #""$UNWRAP" list --recipient-key-file "$K" "$P3""#,
            #""$UNWRAP" list --recipient-key-file "$RAW" "$P3""#,
            #""$UNWRAP" list --recipient-key-file - "$P3" < "$K""#,
            #""$UNWRAP" list --recipient-key-file "$K" --signer-key-file "$S" "$P4""#,
        ] {
            let listed = try UnwrapExecutable.shell(script, environment)
            #expect(listed.status == 0, "\(script): \(listed.errors)")
            #expect(listed.output.contains("tree/dir/f2"), "\(script): \(listed.output)")
        }
        let test = try UnwrapExecutable.shell(#""$UNWRAP" test --recipient-key-file "$K" "$P3" "$P3""#, environment)
        #expect(test.status == 0, "\(test.errors)")
    }
}
