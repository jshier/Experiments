import ArchiveCommandLine
import BytesTestSupport
import Disk
import Foundation
import NativeArchives
import Testing
import UnwrapCommand

/// A row of progress, the app's and `unwrap`'s: the shared reading (`ExpansionProgress`), the terminal's row
/// (`ArchiveRow`), text cut to a terminal's columns, and several archives expanded together by the executable.
struct ProgressRowsTests {
    // MARK: The shared reading

    /// Disk's stages as a row names them, and what shows when.
    @Test func stagesAsARowNamesThem() {
        let waiting = ExpansionProgress(ExtractionProgress.Reading(stage: .waiting))
        #expect(waiting.isWaiting && !waiting.showsRate && waiting.barFraction == nil)
        let writing = ExpansionProgress(ExtractionProgress.Reading(entries: 10, bytes: 100, fraction: 0.4, stage: .extracting))
        #expect(writing.showsRate && writing.barFraction == 0.4 && !writing.isFinishing)
        for stage in [ExtractionProgress.Stage.finishing, .publishing] {
            let finishing = ExpansionProgress(ExtractionProgress.Reading(entries: 10, fraction: 0.9, stage: stage))
            #expect(finishing.isFinishing && !finishing.showsRate && finishing.barFraction == nil)
        }
        // A full bar before the stage moves reads as finishing.
        #expect(ExpansionProgress(ExtractionProgress.Reading(entries: 10, fraction: 1, stage: .extracting)).isFinishing)
        let stopping = ExpansionProgress(ExtractionProgress.Reading(entries: 10, stage: .discarding))
        #expect(stopping.isDiscarding && !stopping.showsRate)
    }

    /// A saving only where files are stored compressed and something was saved; codecs by name, sorted.
    @Test func savingOnlyWhereCompressionSaved() {
        #expect(ExpansionProgress(finishedBytes: 1_000, storedBytes: 400).savedBytes == nil)
        #expect(ExpansionProgress(finishedBytes: 1_000, storedBytes: 1_000, codecs: [.lzfse]).savedBytes == nil)
        #expect(ExpansionProgress(finishedBytes: 0, storedBytes: 0, codecs: [.lzfse]).savedBytes == nil)
        let saved = ExpansionProgress(finishedBytes: 1_000, storedBytes: 400, codecs: [.lzvn, .lzfse])
        #expect(saved.savedBytes == 600)
        #expect(saved.savedFraction == 0.6)
        #expect(saved.codecNames == ["LZFSE", "LZVN"])
    }

    // MARK: The terminal's row

    /// The title says what's happening; the bar is full while finishing, with no percent; the caption shows items, the
    /// rate only while writing, and the saving.
    @Test func rowLinesFollowTheStage() throws {
        let waiting = ArchiveRow.lines(ExpansionProgress(isWaiting: true), rate: nil, name: "Xcode.xip", verb: .expand, columns: 80)
        #expect(waiting == ["Waiting to expand “Xcode.xip”…", ArchiveRow.bar(0, width: 20) + "     "])
        let writing = ExpansionProgress(entries: 1_234, bytes: 1, fraction: 0.5, finishedBytes: 1_000, storedBytes: 400, codecs: [.lzfse])
        let lines = ArchiveRow.lines(writing, rate: 2_000_000, name: "Xcode.xip", verb: .expand, columns: 120)
        #expect(lines[0] == "Expanding “Xcode.xip”")
        #expect(lines[1].hasPrefix(ArchiveRow.bar(0.5, width: 30) + "  50%  "))
        let caption = try #require(ArchiveRow.caption(writing, rate: 2_000_000))
        #expect(lines[1].hasSuffix(caption))
        let parts = caption.components(separatedBy: " — ")
        #expect(parts.count == 3, "\(caption)")
        #expect(parts[0].hasSuffix(" items") && parts[1].hasSuffix("/s") && parts[2].contains("saved (") && parts[2].hasSuffix(", LZFSE)"))
        var finishing = writing
        finishing.isPastEntries = true
        let finished = ArchiveRow.lines(finishing, rate: 2_000_000, name: "Xcode.xip", verb: .extract, columns: 120)
        #expect(finished[0] == "Finishing “Xcode.xip”…")
        #expect(finished[1].hasPrefix(ArchiveRow.bar(1, width: 30) + "     "))
        #expect(!finished[1].contains("/s"))
        #expect(ArchiveRow.caption(ExpansionProgress(entries: 1), rate: nil) == "1 item")
        #expect(ArchiveRow.caption(ExpansionProgress(), rate: 5) == nil)
        // One large file finishes no entry until its end: the rate shows from its first bytes.
        let rateOnly = try #require(ArchiveRow.caption(ExpansionProgress(bytes: 10_000_000, fraction: 0.3), rate: 2_000_000))
        #expect(rateOnly.hasSuffix("/s") && !rateOnly.contains("item"), "\(rateOnly)")
        #expect(ArchiveRow.caption(ExpansionProgress(bytes: 10, isWaiting: true), rate: 2_000_000) == nil)
    }

    /// Every fraction fills a bar of exactly its width.
    @Test func barsKeepTheirWidth() {
        for width in [10, 17, 40] {
            for step in 0...200 {
                let bar = ArchiveRow.bar(Double(step) / 200, width: width)
                #expect(bar.count == width, "\(step) of 200 at \(width): \(bar)")
            }
        }
        #expect(ArchiveRow.bar(1, width: 10) == String(repeating: "█", count: 10))
        #expect(ArchiveRow.bar(-1, width: 10) == String(repeating: "░", count: 10))
    }

    /// A long name is cut in the middle to the terminal, keeping its extension; no row line is wider than the terminal.
    @Test func longNamesAreCutToTheTerminal() {
        let name = String(repeating: "Long name ", count: 20) + "end.aea"
        let lines = ArchiveRow.lines(ExpansionProgress(), rate: nil, name: name, verb: .expand, columns: 60)
        #expect(TerminalText.columns(of: lines[0]) <= 59, "\(lines[0])")
        #expect(lines[0].hasSuffix("end.aea”"), "\(lines[0])")
        #expect(lines[0].contains("…"))
        // Wide characters count two columns.
        let wide = TerminalText.cutInMiddle(String(repeating: "書", count: 30) + ".zip", to: 20)
        #expect(TerminalText.columns(of: wide) <= 20, "\(wide)")
        #expect(wide.hasSuffix(".zip"))
        #expect(TerminalText.cut(String(repeating: "書", count: 30), to: 9) == String(repeating: "書", count: 4) + "…")
        #expect(TerminalText.cut("short", to: 9) == "short")
    }

    /// What a terminal shows two columns wide (emoji, including one made of several scalars) counts two; a control
    /// character in a name (a newline, an escape) is drawn as `?`, so it neither moves the cursor nor reaches the terminal.
    @Test func widthsAndControlCharacters() {
        #expect(TerminalText.columns(of: "✅") == 2)
        #expect(TerminalText.columns(of: "❤\u{FE0F}") == 2)
        #expect(TerminalText.columns(of: "👨‍👩‍👧") == 2)
        #expect(TerminalText.columns(of: "e\u{301}") == 1)
        #expect(TerminalText.columns(of: "🀄") == 2)
        let emoji = TerminalText.cut(String(repeating: "✅", count: 10) + ".zip", to: 12)
        #expect(TerminalText.columns(of: emoji) <= 12, "\(emoji)")
        #expect(TerminalText.safe("new\nline\u{1B}[2J.zip\u{7F}\u{85}") == "new?line?[2J.zip??")
        #expect(TerminalText.safe("plain.zip") == "plain.zip")
        // A wide character at one end doesn't stop narrower ones at the other from filling the width.
        let middle = TerminalText.cutInMiddle("a書書書bcdefg", to: 8)
        #expect(TerminalText.columns(of: middle) == 8, "\(middle)")
    }

    // MARK: The executable

    /// Archives given together expand together, each beside itself: two whose single items have one name get it and its
    /// `2`, as one after the other would; a damaged one fails the run without stopping the other. With rows asked for
    /// (`--progress`, standard error not a terminal), each note adds what the row did.
    @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("zip") != nil, "needs unwrap and zip"), .timeLimit(.minutes(1)))
    func archivesGivenTogetherExpandTogether() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let zip = try #require(ExternalTool.systemTool("zip"))
        let sources = directory.url.appending(path: "sources")
        for name in ["one", "two"] {
            let folder = sources.appending(path: name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appending(path: "same.txt"))
            _ = try ExternalTool.run(zip, ["-q", "-X", directory.url.appending(path: "\(name).zip").path(percentEncoded: false), "same.txt"], in: folder)
        }
        let paths = ["one", "two"].map { directory.url.appending(path: "\($0).zip").path(percentEncoded: false) }
        let result = try UnwrapExecutable.run(["--progress"] + paths, closedOutput: false)
        #expect(result.status == 0, "\(result.errors)")
        let contents = try Set(["same.txt", "same 2.txt"].map { try String(contentsOf: directory.url.appending(path: $0), encoding: .utf8) })
        #expect(contents == ["one", "two"])
        #expect(result.errors.components(separatedBy: "expanded to").count == 3, "\(result.errors)")
        #expect(result.errors.components(separatedBy: " — 1 item — ").count == 3, "\(result.errors)")

        let pairFolder = directory.url.appending(path: "pair")
        try FileManager.default.createDirectory(at: pairFolder, withIntermediateDirectories: true)
        let (good, bad) = try UnwrapExecutable.goodAndDamagedZips(in: pairFolder)
        let pair = try UnwrapExecutable.run([bad, good], closedOutput: false)
        #expect(pair.status == 1)
        #expect(pair.errors.contains("bad.zip"), "\(pair.errors)")
        #expect(pair.errors.contains("good.zip: expanded to"), "\(pair.errors)")
        // No rows unless asked: standard error isn't a terminal.
        #expect(!pair.errors.contains(" — "), "\(pair.errors)")
    }
}
