import BytesTestSupport
import Foundation
import Testing

/// `unwrap cat`, `list`, and `test` with selectors, run as a process.
@Suite struct UnwrapContentCommandTests {
    static let names: [String: [UInt8]] = [
        "nonUTF8": Array("d/".utf8) + [0xFF] + Array(".bin".utf8),
        "quoted": Array("d/q\"\\\t.txt".utf8),
    ]

    /// A tar of a folder, two text files, a JSON file, a link, a name that isn't UTF-8, and one that JSON must escape.
    static func tree(in directory: URL) throws -> String {
        let members: [ArchiveMember] = [
            .folder("d"),
            .file("d/a.txt", "hello\n"),
            .file("d/b.json", #"{"k":"v"}"#),
            .file("d/c.txt", "0123456789"),
            .link("d/link", "a.txt"),
            .bytes(name: names["nonUTF8"]!, contents: [0, 1, 2]),
            .bytes(name: names["quoted"]!, contents: Array("q".utf8)),
        ]
        let path = directory.appending(path: "tree.tar")
        try UnwrapExecutable.ustar(members).write(to: path)
        return path.path(percentEncoded: false)
    }

    static func run(_ script: String, _ archive: String, _ more: [String: String] = [:]) throws -> UnwrapExecutable.Result {
        let environment = try ["UNWRAP": #require(UnwrapExecutable.path), "T": archive].merging(more) { $1 }
        return try UnwrapExecutable.shell(script, environment)
    }

    @Test(.enabled(if: UnwrapExecutable.path != nil, "needs the unwrap executable built beside the tests"), .timeLimit(.minutes(1)))
    func catPrintsWhatsSelected() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let tar = try Self.tree(in: directory.url)
        let one = try Self.run(#""$UNWRAP" cat "$T" -- d/a.txt"#, tar)
        #expect(one.status == 0 && one.output == "hello\n", "\(one)")
        // Through the link, then globs and exact names in archive order, each once.
        let link = try Self.run(#""$UNWRAP" cat "$T" -- d/link"#, tar)
        #expect(link.status == 0 && link.output == "hello\n", "\(link)")
        let several = try Self.run(#""$UNWRAP" cat "$T" -- d/c.txt 'd/*.txt' d/b.json"#, tar)
        #expect(several.status == 0 && several.output == "hello\n{\"k\":\"v\"}0123456789q", "\(several)")
        // A range of each.
        let range = try Self.run(#""$UNWRAP" cat -r 2:3 "$T" -- d/c.txt"#, tar)
        #expect(range.output == "234", "\(range)")
        // Missing names and folders fail, naming them; what was found is still printed.
        let missing = try Self.run(#""$UNWRAP" cat "$T" -- d/a.txt nope"#, tar)
        #expect(missing.status == 1 && missing.output == "hello\n" && missing.errors.contains("no entry “nope”"), "\(missing)")
        let folder = try Self.run(#""$UNWRAP" cat "$T" -- d"#, tar)
        #expect(folder.status == 1 && folder.errors.contains("is a directory"), "\(folder)")
        // Names from standard input, one as base64 (not UTF-8), and NUL-separated.
        let base64 = Data(Self.names["nonUTF8"]!).base64EncodedString()
        let fromInput = try Self.run(#"printf 'd/a.txt\nbase64:%s\n' "$B" | "$UNWRAP" cat "$T" --paths-from - | od -An -tx1 | tr -d ' \n'"#, tar, ["B": base64])
        #expect(fromInput.status == 0 && fromInput.output == "68656c6c6f0a000102", "\(fromInput)")
        let nul = try Self.run(#"printf 'd/c.txt\0d/a.txt\0' | "$UNWRAP" cat "$T" -0 --paths-from -"#, tar)
        #expect(nul.output == "hello\n0123456789", "\(nul)")
    }

    /// Started without standard input, output, and errors (by a daemon, say), it works as with `/dev/null` for them: no archive or file gets one's number, and what there is to say.
    @Test(.enabled(if: UnwrapExecutable.path != nil, "needs the unwrap executable built beside the tests"), .systemTools("zip"), .timeLimit(.minutes(1)))
    func withoutStandardDescriptors() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let tar = try Self.tree(in: directory.url), output = directory.url.path(percentEncoded: false)
        #expect(try Self.run(#""$UNWRAP" extract -v -d "$O" "$T" -- d/a.txt d/c.txt <&- >&- 2>&-"#, tar, ["O": output]).status == 0)
        #expect(try Data(contentsOf: directory.url.appending(path: "d/c.txt")) == Data("0123456789".utf8))
        let nunzip = try URL(filePath: #require(UnwrapExecutable.path)).deletingLastPathComponent().appending(path: "nunzip")
        #expect(try Self.run(#"cd "$O" && zip -q a.zip d/a.txt && "$N" -p a.zip <&- >&- 2>&-"#, tar, ["N": nunzip.path(percentEncoded: false), "O": output]).status == 0)
    }

    @Test(.enabled(if: UnwrapExecutable.path != nil, "needs the unwrap executable built beside the tests"), .timeLimit(.minutes(1)))
    func listsAsJSONLines() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let tar = try Self.tree(in: directory.url)
        let result = try Self.run(#""$UNWRAP" list -j "$T""#, tar)
        #expect(result.status == 0, "\(result)")
        let lines = result.output.split(separator: "\n")
        let objects = try lines.map { try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        #expect(objects.count == 7, "\(result.output)")
        let byPath = Dictionary(objects.map { (($0["path"] as? String) ?? "", $0) }) { first, _ in first }
        #expect(byPath["d/a.txt"]?["size"] as? Int == 6)
        // The members' order.
        #expect(lines.contains { $0.hasPrefix(#"{"path":"d/a.txt","kind":"file","size":6,"storedSize":"#) }, "\(result.output)")
        #expect(byPath["d/a.txt"]?["kind"] as? String == "file")
        #expect(byPath["d/link"]?["target"] as? String == "a.txt")
        #expect(byPath["d"]?["kind"] as? String == "directory" || byPath["d/"]?["kind"] as? String == "directory", "\(byPath.keys)")
        // Escaped as JSON, and exact.
        #expect(byPath[String(decoding: Self.names["quoted"]!, as: UTF8.self)] != nil, "\(byPath.keys)")
        // A name that isn't UTF-8 has its bytes as base64 too.
        let raw = objects.first { ($0["pathBase64"] as? String) != nil }
        #expect((raw?["pathBase64"] as? String).flatMap { Data(base64Encoded: $0) }.map(Array.init) == Self.names["nonUTF8"], "\(result.output)")
        // Selectors select subtrees; a missing one fails.
        let selected = try Self.run(#""$UNWRAP" list "$T" -- d/b.json nope"#, tar)
        #expect(selected.status == 1 && selected.output == "d/b.json\n" && selected.errors.contains("nope"), "\(selected)")
    }

    /// A damaged entry is held and never printed; with `--hold 0` its bytes stream and the failure says so.
    @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("zip") != nil, "needs unwrap and zip"), .timeLimit(.minutes(1)))
    func damagedEntriesAreHeld() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (good, bad) = try UnwrapExecutable.goodAndDamagedZips(in: directory.url)
        let held = try Self.run(#""$UNWRAP" cat "$T" -- b.txt"#, bad)
        #expect(held.status == 1 && held.output.isEmpty && held.errors.contains("nothing of it given"), "\(held.errors)")
        let streamed = try Self.run(#""$UNWRAP" cat --hold 0 "$T" -- b.txt"#, bad)
        #expect(streamed.status == 1 && streamed.output.count == 1_000 && streamed.errors.contains("given before the check"), "\(streamed.errors)")
        // A lone entry needs no selector.
        let lone = try Self.run(#""$UNWRAP" cat "$T""#, good)
        #expect(lone.status == 0 && lone.output == String(repeating: "A", count: 1_000), "\(lone.errors)")
        // `test` checks only what's selected.
        #expect(try Self.run(#""$UNWRAP" test "$T" -- a.txt"#, good).status == 0)
        let damaged = try Self.run(#""$UNWRAP" test "$T" -- b.txt"#, bad)
        #expect(damaged.status == 1 && damaged.errors.contains("b.txt"), "\(damaged)")
        let missing = try Self.run(#""$UNWRAP" test "$T" -- nope"#, good)
        #expect(missing.status == 1 && missing.errors.contains("no entry “nope”"), "\(missing)")
    }

    @Test(.enabled(if: UnwrapExecutable.path != nil, "needs the unwrap executable built beside the tests"), .timeLimit(.minutes(1)))
    func execRunsOncePerEntry() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let tar = try Self.tree(in: directory.url)
        let each = try Self.run(#""$UNWRAP" cat "$T" --exec 'printf "%s %s %s %s\n" "$UNWRAP_PATH" "$UNWRAP_KIND" "$UNWRAP_SIZE" "$(wc -c | tr -d " ")"' -- 'd/?.txt'"#, tar)
        #expect(each.status == 0 && each.output == "d/a.txt file 6 6\nd/c.txt file 10 10\n", "\(each)")
        // A failing command stops the run, unless --keep-going.
        let stops = try Self.run(#""$UNWRAP" cat "$T" --exec 'cat >/dev/null; echo "$UNWRAP_PATH"; exit 3' -- 'd/?.txt'"#, tar)
        #expect(stops.status == 1 && stops.output == "d/a.txt\n" && stops.errors.contains("exited 3"), "\(stops)")
        let keepsGoing = try Self.run(#""$UNWRAP" cat --keep-going "$T" --exec 'cat >/dev/null; echo "$UNWRAP_PATH"; exit 3' -- 'd/?.txt'"#, tar)
        #expect(keepsGoing.status == 1 && keepsGoing.output == "d/a.txt\nd/c.txt\n", "\(keepsGoing)")
        // A command that reads nothing isn't an error; one whose output's reader left ends the run quietly.
        let unread = try Self.run(#""$UNWRAP" cat "$T" --exec 'true' -- 'd/?.txt'"#, tar)
        #expect(unread.status == 0 && unread.errors.isEmpty, "\(unread)")
        let rc = directory.url.appending(path: "rc").path(percentEncoded: false)
        let headed = try Self.run(#"{ "$UNWRAP" cat "$T" --exec 'yes | head -c 100000' -- 'd/?.txt'; echo $? > "$RC"; } | head -c 10"#, tar, ["RC": rc])
        #expect(headed.errors.isEmpty, "\(headed)")
        #expect(try String(contentsOfFile: rc, encoding: .utf8) == "0\n")
    }

    /// A read that fails while a command is being given an entry ends that command: none outlives unwrap or takes the
    /// cut-off entry as whole. A child ended by `SIGPIPE` while unwrap's output is fine is a failure, not a quiet stop.
    @Test(.enabled(if: UnwrapExecutable.path != nil, "needs the unwrap executable built beside the tests"), .timeLimit(.minutes(1)))
    func commandsEndWithTheirEntry() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let big = SampleBytes.random(4 << 20, seed: 11)
        var whole = [UInt8](UnwrapExecutable.ustar([.bytes(name: Array("big".utf8), contents: big), .bytes(name: Array("z".utf8), contents: [1])]))
        // Cut inside `big`'s data: the read throws after part of it was given.
        whole.removeLast(whole.count - (1 << 20))
        let tar = directory.url.appending(path: "cut.tar")
        try Data(whole).write(to: tar)
        let marker = directory.url.appending(path: "marker").path(percentEncoded: false)
        // The command writes the marker only if it reaches its input's end (it would take the cut-off entry as whole). An
        // orphaned command would hold standard output open, so the run returns only after it ends.
        let cut = try Self.run(#""$UNWRAP" cat --hold 0 "$T" --exec 'cat >/dev/null && echo done > "$M"' -- big"#, tar.path(percentEncoded: false), ["M": marker])
        #expect(cut.status == 1, "\(cut)")
        #expect(!FileManager.default.fileExists(atPath: marker), "the command finished on a cut-off entry")

        let tree = try Self.tree(in: directory.url)
        let out = directory.url.appending(path: "out").path(percentEncoded: false)
        let piped = try Self.run(#""$UNWRAP" cat "$T" --exec 'cat >/dev/null; kill -PIPE $$' -- 'd/?.txt' > "$O""#, tree, ["O": out])
        #expect(piped.status == 1 && piped.errors.contains("ended by signal 13"), "\(piped)")
    }

    /// Stopped early because its reader left, a stream read reports nothing unreached as missing.
    @Test(.enabled(if: UnwrapExecutable.path != nil, "needs the unwrap executable built beside the tests"), .timeLimit(.minutes(1)))
    func aStoppedReadMissesNothing() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let tar = directory.url.appending(path: "two.tar")
        try UnwrapExecutable.ustar([
            .bytes(name: Array("big".utf8), contents: SampleBytes.random(4 << 20, seed: 5)), .bytes(name: Array("small".utf8), contents: [1]),
        ]).write(to: tar)
        let rc = directory.url.appending(path: "rc").path(percentEncoded: false)
        let headed = try Self.run(#"{ "$UNWRAP" cat --hold 0 "$T" -- big small; echo $? > "$RC"; } | head -c 10 > /dev/null"#, tar.path(percentEncoded: false), ["RC": rc])
        #expect(headed.errors.isEmpty, "\(headed)")
        #expect(try String(contentsOfFile: rc, encoding: .utf8) == "0\n")
    }

    /// `list -j -v`: the header goes to standard error, every line of standard output is JSON.
    @Test(.enabled(if: UnwrapExecutable.path != nil, "needs the unwrap executable built beside the tests"), .timeLimit(.minutes(1)))
    func verboseJSONStaysJSON() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let result = try Self.run(#""$UNWRAP" list -j -v "$T""#, Self.tree(in: directory.url))
        #expect(result.status == 0, "\(result)")
        for line in result.output.split(separator: "\n") {
            #expect((try? JSONSerialization.jsonObject(with: Data(line.utf8))) != nil, "not JSON: \(line)")
        }
    }

    /// `test` on a hard link checks its data entry.
    @Test(.enabled(if: UnwrapExecutable.path != nil, "needs the unwrap executable built beside the tests"), .timeLimit(.minutes(1)))
    func checksALinksData() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let tar = directory.url.appending(path: "linked.tar")
        try UnwrapExecutable.ustar([
            .file("data", "x"),
            .hardLink("again", "data"),
        ]).write(to: tar)
        let result = try Self.run(#""$UNWRAP" test -v "$T" -- again"#, tar.path(percentEncoded: false))
        #expect(result.status == 0 && result.errors.contains("1 without a check"), "\(result)")
    }

    /// `tar cf x.tar d/.` names its entries `d/./a`: they're listed, selected, and extracted as `d/a`, a hard link's target too.
    @Test(.enabled(if: UnwrapExecutable.path != nil, "needs the unwrap executable built beside the tests"), .timeLimit(.minutes(1)))
    func dotComponentsAreNoPartOfAPath() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = directory.url.appending(path: "dots.tar")
        try UnwrapExecutable.ustar([.folder("d/."), .file("d/./a", "hello\n"), .file("./d/.//b", "0123")]).write(to: path)
        let tar = path.path(percentEncoded: false)
        let result = try Self.run(#""$UNWRAP" list -j "$T" | grep -o '"path":"[^"]*"'; "$UNWRAP" cat "$T" -- d/a d/b; cd "$OUT" && "$UNWRAP" -q "$T" && cat d/a d/b; "$UNWRAP" test -q "$T"; echo $?"#,
                                  tar, ["OUT": directory.url.path(percentEncoded: false)])
        #expect(result.output == "\"path\":\"d\"\n\"path\":\"d/a\"\n\"path\":\"d/b\"\nhello\n0123hello\n01230\n", "\(result)")
    }

    /// `extract -- SELECTORS`: exactly the selected entries (a folder with what's beneath it), as a full extraction
    /// writes them; a selector naming nothing fails the run after the rest is extracted.
    @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("zip") != nil, "needs unwrap and zip"), .timeLimit(.minutes(1)))
    func extractTakesOnlyTheSelection() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = directory.url.appending(path: "src")
        for (name, contents) in [("d/a.txt", "a"), ("d/sub/b.txt", "b"), ("e/c.txt", "c"), ("top.txt", "t")] {
            let file = source.appending(path: name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
        }
        let zip = directory.url.appending(path: "t.zip").path(percentEncoded: false)
        _ = try ExternalTool.run(#require(ExternalTool.systemTool("zip")), ["-q", "-r", "-X", zip, "d", "e", "top.txt"], in: source)
        let some = directory.url.appending(path: "some").path(percentEncoded: false)
        let result = try Self.run(#""$UNWRAP" extract -d "$O" "$T" -- d/sub top.txt nope"#, zip, ["O": some])
        #expect(result.status == 1 && result.errors.contains("no entry “nope”"), "\(result)")
        let made = try FileManager.default.subpathsOfDirectory(atPath: some).sorted()
        #expect(made == ["d", "d/sub", "d/sub/b.txt", "top.txt"], "\(made)")
        #expect(try String(contentsOfFile: some + "/d/sub/b.txt", encoding: .utf8) == "b")
        let all = try Self.run(#""$UNWRAP" extract -d "$O" "$T" -- d"#, zip, ["O": directory.url.appending(path: "d-only").path(percentEncoded: false)])
        #expect(all.status == 0, "\(all)")
        #expect(try FileManager.default.subpathsOfDirectory(atPath: directory.url.appending(path: "d-only").path(percentEncoded: false)).sorted()
            == ["d", "d/a.txt", "d/sub", "d/sub/b.txt"])
    }
}
