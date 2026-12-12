import BytesTesting
import BytesTestSupport
import Foundation
import Testing
import Unwrap

/// Settings' installer for the `unwrap` command, against temporary directories only: the real one
/// (/usr/local/bin) and the administrator prompt are never touched. The administrator's path runs its script without
/// the privileges (`privileged: false`), which is everything but the password prompt.
@Suite struct CommandLineToolTests {
    /// A temporary directory with a fake app's tool in it (an empty file: the link is what's tested) and a `bin`
    /// directory not made yet, named with the characters quoting must survive.
    private struct Fixture {
        let directory: TemporaryDirectory
        let tool: CommandLineTool

        init(_ name: String = #"Odd 'name' "with" $HOME \ `x`"#) throws {
            directory = try TemporaryDirectory(prefix: "UnwrapTests")
            let root = directory.url.appending(path: name, directoryHint: .isDirectory)
            let file = Self.fakeTool(in: root.appending(path: "Unwrap.app"))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
            tool = CommandLineTool(tool: file, directory: root.appending(path: "local/bin", directoryHint: .isDirectory))
        }

        static func fakeTool(in app: URL) -> URL {
            app.appending(path: "Contents/Helpers/unwrap", directoryHint: .notDirectory)
        }

        var linkPath: String {
            tool.link.path(percentEncoded: false)
        }

        func destination() -> String? {
            try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath)
        }

        /// A link at the tool's link path to `destination`.
        func link(to destination: String) throws {
            try FileManager.default.createDirectory(at: tool.directory, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: destination)
        }
    }

    @Test func `installs a link, makes the directory, and uninstalls it`() throws {
        let fixture = try Fixture()
        defer { fixture.directory.remove() }
        #expect(fixture.tool.state == .notInstalled)
        try fixture.tool.install()
        #expect(fixture.tool.state == .installed)
        #expect(fixture.destination() == fixture.tool.tool.path(percentEncoded: false))
        // Again: nothing to do.
        try fixture.tool.install()
        #expect(fixture.tool.state == .installed)
        try fixture.tool.uninstall()
        #expect(fixture.tool.state == .notInstalled)
        #expect(fixture.destination() == nil)
        try fixture.tool.uninstall()
    }

    @Test func `a link to another copy is replaced or removed`() throws {
        let fixture = try Fixture()
        defer { fixture.directory.remove() }
        let other = Fixture.fakeTool(in: URL(filePath: "/Volumes/Old/Unwrap Debug.app")).path(percentEncoded: false)
        try fixture.link(to: other)
        #expect(fixture.tool.state == .otherCopy(other))
        try fixture.tool.install()
        #expect(fixture.tool.state == .installed)
        try FileManager.default.removeItem(atPath: fixture.linkPath)
        try fixture.link(to: other)
        try fixture.tool.uninstall()
        #expect(fixture.tool.state == .notInstalled)
    }

    @Test func `a relative link to this tool is installed`() throws {
        let fixture = try Fixture("plain")
        defer { fixture.directory.remove() }
        // local/bin/unwrap → ../../Unwrap.app/Contents/Helpers/unwrap
        try fixture.link(to: "../../Unwrap.app/Contents/Helpers/unwrap")
        #expect(fixture.tool.state == .installed)
        // The same directory given without a directory URL's trailing slash.
        let plain = CommandLineTool(tool: fixture.tool.tool, directory: URL(filePath: CommandLineTool.shownPath(fixture.tool.directory)))
        #expect(plain.state == .installed)
    }

    /// An app's `Contents/Helpers/unwrap` is another copy only if the app is Unwrap (or gone).
    @Test(arguments: [("com.jonshier.Unwrap.debug", true), ("com.example.Other", false)])
    func `another app's tool`(identifier: String, isUnwrap: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.directory.remove() }
        let app = fixture.directory.url.appending(path: "Other.app", directoryHint: .isDirectory)
        let other = Fixture.fakeTool(in: app)
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: other)
        let info: NSDictionary = ["CFBundleIdentifier": identifier]
        try info.write(to: app.appending(path: "Contents/Info.plist"))
        try fixture.link(to: other.path(percentEncoded: false))
        #expect(fixture.tool.state == (isUnwrap ? .otherCopy(other.path(percentEncoded: false)) : .occupied))
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [false, true])
    func `another program is left alone`(isLink: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.directory.remove() }
        if isLink {
            try fixture.link(to: "/usr/bin/true")
        } else {
            try FileManager.default.createDirectory(at: fixture.tool.directory, withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: fixture.tool.link)
        }
        #expect(fixture.tool.state == .occupied)
        #expect(throws: CommandLineTool.Failure.occupied) { try fixture.tool.install() }
        #expect(throws: CommandLineTool.Failure.occupied) { try fixture.tool.uninstall() }
        await #expect(throws: CommandLineTool.Failure.occupied) { try await fixture.tool.runAsAdministrator(.install, privileged: false) }
        #expect(fixture.tool.shellCommand(.install) == nil)
        #expect(fixture.tool.shellCommand(.uninstall) == nil)
        #expect(fixture.tool.state == .occupied)
        #expect(fixture.destination() == (isLink ? "/usr/bin/true" : nil))
    }

    @Test func `a directory the user can't write needs an administrator`() throws {
        let fixture = try Fixture()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.tool.directory.path(percentEncoded: false))
            fixture.directory.remove()
        }
        try FileManager.default.createDirectory(at: fixture.tool.directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.tool.directory.path(percentEncoded: false))
        #expect(throws: CommandLineTool.Failure.needsAdministrator) { try fixture.tool.install() }
        #expect(fixture.tool.state == .notInstalled)
    }

    @Test func `a translocated app doesn't install`() {
        let tool = CommandLineTool(
            tool: URL(filePath: "/private/var/folders/xy/AppTranslocation/1234/d/Unwrap.app/Contents/Helpers/unwrap"),
            directory: URL(filePath: "/nonexistent/bin")
        )
        #expect(tool.isTranslocated)
        #expect(throws: CommandLineTool.Failure.translocated) { try tool.install() }
    }

    /// The administrator's script, quoting and all, run as the user through `osascript`.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func `the administrator's script installs, replaces, and uninstalls`() async throws {
        let fixture = try Fixture()
        defer { fixture.directory.remove() }
        try await fixture.tool.runAsAdministrator(.install, privileged: false)
        #expect(fixture.tool.state == .installed)
        #expect(fixture.destination() == fixture.tool.tool.path(percentEncoded: false))
        try await fixture.tool.runAsAdministrator(.uninstall, privileged: false)
        #expect(fixture.tool.state == .notInstalled)
        let other = Fixture.fakeTool(in: URL(filePath: #"/Volumes/O'ld "x"/Unwrap.app"#)).path(percentEncoded: false)
        try fixture.link(to: other)
        try await fixture.tool.runAsAdministrator(.install, privileged: false)
        #expect(fixture.tool.state == .installed)
        // The privileged form asks with a prompt naming the directory.
        let script = try #require(fixture.tool.administratorScript(.uninstall))
        let directory = fixture.tool.directory.path(percentEncoded: false)
        #expect(directory.hasSuffix("/"))
        let prompt = "Unwrap wants to remove the unwrap command from \(directory.dropLast())."
        let literal = "\"" + prompt.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\""
        #expect(script.hasSuffix(" with administrator privileges with prompt \(literal)"))
        // AppleScript takes it: compiled, never run.
        #expect(try Self.run("/usr/bin/osacompile", ["-o", fixture.directory.url.appending(path: "check.scpt").path(percentEncoded: false), "-e", script]) == 0)
    }

    /// A link another tool wrote with a precomposed (NFC) name: `osascript` gets the script on its standard input, so
    /// the guard compares the same bytes `readlink` prints (an argument would arrive decomposed).
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func `a precomposed link is replaced by the administrator's script`() async throws {
        let fixture = try Fixture("plain")
        defer { fixture.directory.remove() }
        let other = "/Volumes/Caf\u{E9}/Unwrap.app/Contents/Helpers/unwrap"
        try FileManager.default.createDirectory(at: fixture.tool.directory, withIntermediateDirectories: true)
        // `symlink` writes the string's bytes as they are (FileManager would decompose them).
        #expect(symlink(other, fixture.linkPath) == 0)
        #expect(try Array(#require(fixture.destination()).utf8) == Array(other.utf8))
        #expect(fixture.tool.state == .otherCopy(other))
        try await fixture.tool.runAsAdministrator(.install, privileged: false)
        #expect(fixture.tool.state == .installed)
    }

    /// A failed guard's message is what the command said, without `osascript`'s location and number.
    @Test func `a link changed meanwhile fails with the command's message`() throws {
        let fixture = try Fixture()
        defer { fixture.directory.remove() }
        // Settings read "not installed"; meanwhile another program appears there.
        let install = try #require(fixture.tool.shellCommand(.install))
        try fixture.link(to: "/usr/bin/true")
        let (status, error) = try Self.runCapturingErrors("/bin/sh", ["-c", install])
        #expect(status == 1)
        #expect(error == "The unwrap command changed meanwhile: nothing was done.\n")
        #expect(fixture.destination() == "/usr/bin/true")
        // As `do shell script` reports it.
        #expect(CommandLineTool.message(fromOsascript: "0:479: execution error: The unwrap command changed meanwhile: nothing was done. (1)", status: 1)
            == "The unwrap command changed meanwhile: nothing was done.")
        #expect(CommandLineTool.message(fromOsascript: "", status: 3) == "osascript exited with 3.")
    }

    /// A directory, or a link to one, at the link's path when the administrator's install runs: `ln -s` would make the
    /// link inside it.
    @Test(arguments: [false, true])
    func `the administrator's install makes nothing inside a directory`(throughLink: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.directory.remove() }
        let install = try #require(fixture.tool.shellCommand(.install))
        let victim = fixture.directory.url.appending(path: "victim", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        if throughLink {
            try fixture.link(to: victim.path(percentEncoded: false))
        } else {
            try FileManager.default.createDirectory(at: fixture.tool.link, withIntermediateDirectories: true)
        }
        #expect(try Self.shell(install) != 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim.path(percentEncoded: false)).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.linkPath).isEmpty)
    }

    /// A link changed after the state was read (between Settings showing it and the script running) is left as it is.
    @Test func `the administrator's command changes only the link it saw`() throws {
        let fixture = try Fixture()
        defer { fixture.directory.remove() }
        let other = Fixture.fakeTool(in: URL(filePath: "/Volumes/Old/Unwrap.app")).path(percentEncoded: false)
        try fixture.link(to: other)
        let replace = try #require(fixture.tool.shellCommand(.install))
        let remove = try #require(fixture.tool.shellCommand(.uninstall))
        try FileManager.default.removeItem(atPath: fixture.linkPath)
        try fixture.link(to: "/usr/bin/true")
        #expect(try Self.shell(replace) != 0)
        #expect(try Self.shell(remove) != 0)
        #expect(fixture.destination() == "/usr/bin/true")
        // Nothing there when it read the state, something there now: `ln -s` makes nothing over it.
        try FileManager.default.removeItem(atPath: fixture.linkPath)
        let install = try #require(fixture.tool.shellCommand(.install))
        try fixture.link(to: "/usr/bin/true")
        #expect(try Self.shell(install) != 0)
        #expect(fixture.destination() == "/usr/bin/true")
    }

    /// The app hosting the tests embeds the tool, signed and runnable.
    @Test func `the app embeds the tool`() throws {
        let tool = try #require(CommandLineTool.embedded())
        #expect(tool.tool.path(percentEncoded: false).hasSuffix(".app/Contents/Helpers/unwrap"))
        let output = Pipe()
        let errors = Pipe()
        let process = Process()
        process.executableURL = tool.tool
        process.arguments = ["--help"]
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let help = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let error = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(error)")
        #expect(help.contains("USAGE: unwrap"), "\(help)")
    }

    /// `/bin/sh -c command`'s exit status.
    private static func shell(_ command: String) throws -> Int32 {
        try run("/bin/sh", ["-c", command])
    }

    /// `program arguments`' exit status and standard error.
    private static func runCapturingErrors(_ program: String, _ arguments: [String]) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// `program arguments`' exit status.
    private static func run(_ program: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

/// Settings carried over from Nunarchiver's defaults, once.
@Suite struct NunarchiverMigrationTests {
    @Test func `earlier names`() {
        #expect(NunarchiverMigration.earlierName(for: "com.jonshier.Unwrap") == "com.jonshier.Nunarchiver")
        #expect(NunarchiverMigration.earlierName(for: "com.jonshier.Unwrap.debug") == "com.jonshier.Nunarchiver.debug")
        #expect(NunarchiverMigration.earlierName(for: "Unwrap Debug") == "Nunarchiver Debug")
        #expect(NunarchiverMigration.earlierName(for: "com.example.Other") == nil)
    }

    @Test func `copies the settings not set, once`() throws {
        let oldName = "UnwrapTests.old.\(UUID())"
        let newName = "UnwrapTests.new.\(UUID())"
        let old = try #require(UserDefaults(suiteName: oldName))
        let new = try #require(UserDefaults(suiteName: newName))
        defer {
            old.removePersistentDomain(forName: oldName)
            new.removePersistentDomain(forName: newName)
        }
        old.set(true, forKey: "RevealsExpandedItems")
        old.set(true, forKey: "IgnoresQuarantine")
        old.set("lzfse", forKey: "DiskCompression")
        old.set("1 2 3 4", forKey: "NSWindow Frame ProgressWindow")
        // Already chosen in the new app: kept.
        new.set("none", forKey: "DiskCompression")
        #expect(NunarchiverMigration.copySettings(from: old, to: new))
        #expect(new.bool(forKey: "RevealsExpandedItems"))
        #expect(new.bool(forKey: "IgnoresQuarantine"))
        #expect(new.string(forKey: "DiskCompression") == "none")
        #expect(new.object(forKey: "NSWindow Frame ProgressWindow") == nil)
        #expect(new.bool(forKey: NunarchiverMigration.doneKey))
        // Once: a setting turned off since isn't turned back on.
        new.set(false, forKey: "IgnoresQuarantine")
        #expect(!NunarchiverMigration.copySettings(from: old, to: new))
        #expect(!new.bool(forKey: "IgnoresQuarantine"))
    }
}
