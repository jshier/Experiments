import BytesTestSupport
import Darwin
import Foundation
import SwurlCore
import Testing

/// When a file of cookies or servers is written again (``KeptFile``).
struct KeptFileTests {
    private static let now = 1_800_000_000

    private static func receive(_ field: String, into jar: inout CookieJar) {
        jar.receive(setCookie: Array(field.utf8).span.bytes, host: Array("a.test".utf8).span.bytes, path: Array("/".utf8).span.bytes, isSecure: true, isProxied: false, now: now)
    }

    private final class Folder {
        let directory: TemporaryDirectory
        let path: String
        var file: KeptFile

        init() throws {
            directory = try TemporaryDirectory()
            path = directory.url.appending(path: "f").path
            file = KeptFile(path: Array(path.utf8))
        }

        func save(_ kept: some KeptContents, now: Int) -> Bool { file.save(kept, now: now) }

        var text: String? { try? String(contentsOfFile: path, encoding: .utf8) }
    }

    @Test func onlyWhenItWouldChange() throws {
        let folder = try Folder()
        defer { folder.directory.remove() }
        var jar = CookieJar()
        // The first time in any case.
        #expect(folder.save(jar, now: Self.now) && folder.text?.hasPrefix("# Netscape") == true)
        #expect(!folder.save(jar, now: Self.now + 1000))
        Self.receive("a=b", into: &jar)
        #expect(folder.save(jar, now: Self.now) && folder.text?.contains("a\tb\n") == true)
        #expect(!folder.save(jar, now: Self.now))
        // Something that leaves it as it was.
        Self.receive("a=b", into: &jar)
        #expect(!folder.save(jar, now: Self.now))
        Self.receive("a=c", into: &jar)
        #expect(folder.save(jar, now: Self.now) && folder.text?.contains("a\tc\n") == true)
        Self.receive("a=c; Max-Age=0", into: &jar)
        #expect(folder.save(jar, now: Self.now) && folder.text?.contains("a\tc") == false)
    }

    /// What expires goes, though nothing was received.
    @Test func expiry() throws {
        let folder = try Folder()
        defer { folder.directory.remove() }
        var jar = CookieJar()
        Self.receive("a=b; Max-Age=100", into: &jar)
        Self.receive("c=d; Max-Age=200", into: &jar)
        #expect(folder.save(jar, now: Self.now))
        #expect(!folder.save(jar, now: Self.now + 100) && folder.text?.contains("a\tb") == true)
        #expect(folder.save(jar, now: Self.now + 101) && folder.text?.contains("a\tb") == false && folder.text?.contains("c\td") == true)
        #expect(!folder.save(jar, now: Self.now + 200))
        #expect(folder.save(jar, now: Self.now + 201) && folder.text?.contains("c\td") == false)
    }

    /// Someone else's changes don't stay, as they didn't when it was written each time.
    @Test func changedByOthers() throws {
        let folder = try Folder()
        defer { folder.directory.remove() }
        var jar = CookieJar()
        Self.receive("a=b", into: &jar)
        #expect(folder.save(jar, now: Self.now))
        let text = try #require(folder.text)
        try "x".write(toFile: folder.path, atomically: false, encoding: .utf8)
        #expect(folder.save(jar, now: Self.now) && folder.text == text)
        #expect(unlink(folder.path) == 0)
        #expect(folder.save(jar, now: Self.now) && folder.text == text)
    }

    /// A failure is made up for by the next time, whether anything changed or not.
    @Test func failures() throws {
        let directory = try TemporaryDirectory(), folder = directory.url.appending(path: "d").path
        defer { directory.remove() }
        var file = KeptFile(path: Array((folder + "/f").utf8))
        let jar = CookieJar()
        func save() -> Bool { file.save(jar, now: Self.now) }
        #expect(!save())
        #expect(mkdir(folder, 0o700) == 0)
        #expect(save() && !save())
    }

    /// What's no file has it each time: someone may be reading.
    @Test func devices() {
        var file = KeptFile(path: Array("/dev/null".utf8)), none = KeptFile(path: [])
        for _ in 0..<3 {
            let isWritten = file.save(CookieJar(), now: Self.now), isNone = !none.save(CookieJar(), now: Self.now)
            #expect(isWritten && isNone)
        }
    }

    @Test func serversThatWantTLS() throws {
        let folder = try Folder()
        defer { folder.directory.remove() }
        let hosts = StrictHosts()
        #expect(folder.save(hosts, now: Self.now) && !folder.save(hosts, now: Self.now))
        hosts.receive(Array("max-age=1000".utf8).span.bytes, host: Array("a.test".utf8).span.bytes, now: Self.now)
        #expect(folder.save(hosts, now: Self.now) && folder.text?.contains("a.test") == true)
        // (Looking for one changes nothing.)
        _ = hosts.contains(Array("b.test".utf8).span.bytes, now: Self.now)
        #expect(!folder.save(hosts, now: Self.now))
    }
}
