import Bytes
import Disk
import DiskTesting
import Testing

@Suite(.diskLifetimes) struct PathTests {
    static let valid = [
        "", "a", "a/b", "a/b/c.txt", "Xcode.app/Contents/Info.plist", ".hidden", "a/.hidden", "a/..b", "a/b..", "...", "a/...",
        "a/.b/c", String(repeating: "x", count: 15), String(repeating: "x", count: 16), String(repeating: "y", count: 17),
        String(repeating: "abcdefghijklmno/", count: 20) + "end", String(repeating: "z", count: EntryPath.maximumByteCount),
    ]
    static let invalid = [
        "/", "/a", "a/", "a//b", ".", "..", "a/.", "a/..", "../a", "a/../b", "./a", "a/./b", "a\0b", "\0",
        String(repeating: "abcdefghijklmno/", count: 3) + "..", String(repeating: "abcdefghijklmn/", count: 3) + "/x",
        String(repeating: "z", count: EntryPath.maximumByteCount + 1), String(repeating: "q", count: 40) + "\0",
    ]

    @Test(arguments: valid)
    func acceptsCanonicalRelativePaths(_ path: String) {
        let bytes = Array(path.utf8)
        let valid = EntryPath.isValid(bytes.span.bytes)
        #expect(valid, "\(path)")
    }

    @Test(arguments: invalid)
    func rejectsUnsafePaths(_ path: String) {
        let bytes = Array(path.utf8)
        let valid = EntryPath.isValid(bytes.span.bytes)
        #expect(!valid, "\(path.debugDescription)")
        #expect(throws: DiskError.self) { _ = try EntryPath(validating: bytes.span.bytes) }
    }

    /// The vector screen and the exact check agree, for every placement of each unsafe pattern around block
    /// boundaries (paths of 1–48 bytes).
    @Test func screenAgreesWithTheExactCheck() {
        let patterns: [[UInt8]] = [[0x2F, 0x2F], [0x2F, 0x2E], [0], [0x2F, 0x2E, 0x2E, 0x2F], [0x2E, 0x2F]]
        for count in 1...48 {
            for pattern in patterns where pattern.count <= count {
                for position in 0...(count - pattern.count) {
                    var bytes = [UInt8](repeating: 0x61, count: count)
                    for (index, byte) in pattern.enumerated() {
                        bytes[position + index] = byte
                    }
                    let screened = EntryPath.screen(bytes.span.bytes)
                    let exact = EntryPath.exactCheck(bytes.span.bytes)
                    // The screen may send valid paths to the exact check, never pass an invalid one.
                    #expect(!screened || exact, "\(bytes)")
                    let valid = EntryPath.isValid(bytes.span.bytes)
                    #expect(valid == exact, "\(bytes)")
                }
            }
        }
    }

    /// Every name of up to seven of these bytes, and some longer ones: what's left are its components that aren't empty or `.`.
    @Test func dropsEmptyComponentsInPlace() {
        func check(_ name: String) {
            let expected = name.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
            let before = Array("before/./".utf8), after = Array("/./after".utf8)
            var bytes = before + name.utf8 + after
            let end = EntryPath.dropEmptyComponents(of: &bytes, in: before.count..<(before.count + name.utf8.count))
            #expect(String(decoding: bytes[before.count..<end], as: UTF8.self) == expected, "\(name)")
            #expect(bytes.starts(with: before) && bytes.suffix(after.count).elementsEqual(after), "\(name)")
        }
        var names = [""]
        for _ in 0..<7 {
            names.forEach(check)
            names = names.flatMap { name in ["/", ".", "a"].map { name + $0 } }
        }
        names.forEach(check)
        for name in ["a-longer-folder/./with-a-dot/.hidden//file.txt", "/a/.../..b/../c./.", String(repeating: "./", count: 700) + "x"] { check(name) }
    }

    @Test(arguments: [
        ("/etc/passwd", "etc/passwd", true), ("../../x", "x", true), ("a/./b//c/", "a/b/c", false), ("a/../b", "a/b", true),
        ("..", "", true), ("plain/name", "plain/name", false), ("a\0hidden", "a", false),
    ])
    func sanitizesAsInfoZIPDoes(_ input: String, _ expected: String, _ adjusted: Bool) throws {
        var output = [UInt8](repeating: 0, count: 64)
        let bytes = Array(input.utf8)
        let result = try output.withOutputRawSpan { span throws(DiskError) in try EntryPath.sanitize(bytes.span.bytes, into: &span) }
        #expect(String(decoding: output.prefix(result.count), as: UTF8.self) == expected)
        #expect(result.adjusted == adjusted)
    }
}
