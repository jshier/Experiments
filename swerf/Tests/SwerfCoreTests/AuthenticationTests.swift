import BytesCrypto
import BytesTestSupport
import Foundation
import SwerfCore
import SwerfTestSupport
import Testing

/// Tokens, made and read.
final class AuthenticationTests {
    private let directory: TemporaryDirectory
    private let publicKey: RSA.PublicKey, privateKey: RSA.PrivateKey

    init() throws {
        directory = try TemporaryDirectory(prefix: "swerf")
        for (name, text) in [("public", TestKeys.publicKey), ("private", TestKeys.privateKey), ("users", TestKeys.users)] {
            try text.write(to: directory.path(name), atomically: false, encoding: .utf8)
        }
        publicKey = try #require(ClientCredentials.key(at: directory.path("public").path))
        privateKey = try #require(ServerAuthorization.key(at: directory.path("private").path))
    }

    deinit { directory.remove() }

    private func server(skew: Int = 10, isOld: Bool = false, users: String = "users") -> ServerAuthorization {
        ServerAuthorization(key: privateKey, usersPath: directory.path(users).path, skewThreshold: skew, usesPKCS1Padding: isOld)
    }

    private func token(_ user: String, _ password: String, at time: Int = 1000, isOld: Bool = false) throws -> String {
        try ClientCredentials(userName: user, password: password, key: publicKey, usesPKCS1Padding: isOld).token(at: time)
    }

    @Test(arguments: [false, true]) func `who's in the file, with the right password`(isOld: Bool) throws {
        let server = server(isOld: isOld)
        for (user, password) in [("mario", "rossi"), ("anna", "p@ss,word: 1")] {
            #expect(try server.check(token(user, password, isOld: isOld), at: 1005) == .accepted(user: user, time: 1000))
        }
        for (user, password) in [("mario", "rossi "), ("mario", ""), ("Mario", "rossi"), ("mari", "orossi"), ("luigi", "x"), ("", ""), ("# name", "hash"), ("broken line", "")] {
            #expect(try server.check(token(user, password, isOld: isOld), at: 1000) == .refused(code: 3, user: user, time: 1000))
        }
        // No two are alike.
        #expect(try token("mario", "rossi", isOld: isOld) != token("mario", "rossi", isOld: isOld))
    }

    @Test func `the clock may be off by so much`() throws {
        let token = try token("mario", "rossi"), server = server(skew: 3)
        for time in [997, 1003] { #expect(server.check(token, at: time) == .accepted(user: "mario", time: 1000)) }
        for time in [996, 1004, 0, .min, .max] { #expect(server.check(token, at: time) == .refused(code: 1, user: "mario", time: 1000)) }
        for time in [Int.max, .min] { #expect(try server.check(self.token("mario", "rossi", at: time), at: 5) == .refused(code: 1, user: "mario", time: time)) }
    }

    @Test func `OpenSSL's token`() { #expect(server().check(TestKeys.token, at: 1_700_000_000) == .accepted(user: "mario", time: 1_700_000_000)) }

    @Test func `no file of users`() throws { #expect(try server(users: "none").check(token("mario", "rossi"), at: 1000) == .refused(code: 2, user: "mario", time: 1000)) }

    @Test func `what isn't a token`() throws {
        let good = try token("mario", "rossi")
        for text in [nil, "", "=", "AAAA", "not base64!", String(good.dropLast(8)), good + good, String(repeating: "A", count: 344)] {
            #expect(server().check(text, at: 1000) == .unreadable, "\(text ?? "nil")")
        }
        // The other padding than it was made with.
        #expect(try server().check(token("mario", "rossi", isOld: true), at: 1000) == .unreadable)
        let other = server(isOld: true).check(good, at: 1000)
        if case .accepted = other { Issue.record("accepted") }
    }

    /// Decrypted well, and nonsense inside.
    @Test func `what isn't a message`() throws {
        for text in ["", "user: mario", "user: mario\npwd:  rossi", "user: mario\npwd:  rossi\nts:   ", "user: mario\npwd:  rossi\nts:   1x", "pwd:  rossi\nuser: mario\nts:   1000"] {
            let ciphertext = try publicKey.encrypt(Array(text.utf8).span.bytes, padding: .oaep(hash: .sha1))
            #expect(server().check(Data(ciphertext).base64EncodedString(), at: 1000) == .unreadable, "\(text)")
        }
    }

    @Test func `a name and password too long for the key`() {
        #expect(throws: TestFailure(.clientAuthentication)) { _ = try self.token(String(repeating: "u", count: 200), "p") }
    }

    @Test func `files that aren't keys`() {
        #expect(ClientCredentials.key(at: directory.path("none").path) == nil && ClientCredentials.key(at: directory.path("users").path) == nil)
        #expect(ServerAuthorization.key(at: directory.path("none").path) == nil && ServerAuthorization.key(at: directory.path("public").path) == nil)
    }
}
