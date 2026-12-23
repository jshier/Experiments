import Disk
import Foundation

/// The `unwrap` command the app embeds (`Contents/Helpers/unwrap`), installed as a symbolic link in a directory on the
/// `PATH`, as Settings' Command Line tab does: the link leads into the app, so the command updates with it.
///
/// Its calls wait for the disk: ``LiveCommandLineInstaller`` makes them off the main actor.
///
/// Installing changes only a link: nothing there, or a link to another copy of Unwrap's tool (the app moved, another
/// build), which it replaces. Anything else at the link's path (another program named `unwrap`) is left alone.
public struct CommandLineTool: Sendable {
    /// The embedded executable the link leads to.
    public var tool: URL
    /// The directory the link goes in.
    public var directory: URL

    /// The command's name, and the link's.
    static let name = "unwrap"
    /// Where Settings installs it: on every shell's default `PATH` (`/etc/paths`), on Apple silicon and Intel.
    public static let defaultDirectory = URL(filePath: "/usr/local/bin", directoryHint: .isDirectory)
    /// Where Homebrew's cask links it on Apple silicon (its `binary` stanza).
    static let homebrewDirectory = URL(filePath: "/opt/homebrew/bin", directoryHint: .isDirectory)
    /// The tool's place in an app bundle: not `Contents/MacOS`, where `unwrap` and the app's `Unwrap` would be one name
    /// on a case-insensitive volume.
    static let bundlePath = "Contents/Helpers/\(name)"
    /// The bundle identifiers of the apps whose tool counts as another copy (the Release and Debug builds).
    static let bundleIdentifierPrefix = "com.jonshier.Unwrap"

    public init(tool: URL, directory: URL = Self.defaultDirectory) {
        self.tool = tool
        self.directory = directory
    }

    /// The tool in `bundle`, linked from `directory`; `nil` when the bundle has none.
    public static func embedded(in bundle: Bundle = .main, directory: URL = defaultDirectory) -> CommandLineTool? {
        MainThreadCalls.note("looking for the command")
        let tool = bundle.bundleURL.appending(path: bundlePath, directoryHint: .notDirectory)
        guard FileManager.default.isExecutableFile(atPath: tool.path(percentEncoded: false)) else { return nil }
        return CommandLineTool(tool: tool, directory: directory)
    }

    /// The link's path.
    public var link: URL {
        directory.appending(path: Self.name, directoryHint: .notDirectory)
    }

    /// `directory`'s path as shown: without a directory URL's trailing slash.
    public static func shownPath(_ directory: URL) -> String {
        let path = directory.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Whether the app runs from a translocated copy (opened from where it was downloaded, still quarantined): a link
    /// there would stop working once the app is moved or relaunched.
    public var isTranslocated: Bool {
        tool.path(percentEncoded: false).contains("/AppTranslocation/")
    }

    // MARK: State

    /// What's at the link's path.
    public enum State: Equatable, Sendable {
        /// Nothing.
        case notInstalled
        /// A link to this tool.
        case installed
        /// A link to another copy of Unwrap's tool (its path), or to where one was: installing replaces it.
        case otherCopy(String)
        /// Something that isn't a link to Unwrap's tool: installing leaves it.
        case occupied
    }

    /// What's at the link's path now.
    public var state: State {
        inspect().state
    }

    /// The state, and the link's destination as written (`nil` when the path isn't a link), from one read.
    private func inspect() -> (state: State, destination: String?) {
        MainThreadCalls.note("looking at the command's link")
        let files = FileManager.default
        guard let destination = try? files.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false)) else {
            // `attributesOfItem` doesn't follow a link: anything there that isn't a link.
            let exists = (try? files.attributesOfItem(atPath: link.path(percentEncoded: false))) != nil
            return (exists ? .occupied : .notInstalled, nil)
        }
        let target = resolved(destination)
        if target == tool.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false) {
            return (.installed, destination)
        }
        return (Self.isUnwrapTool(target) ? .otherCopy(destination) : .occupied, destination)
    }

    /// `path`, a link's destination (relative to `directory` when it isn't absolute), with `..` and symbolic links
    /// resolved, as compared.
    private func resolved(_ path: String) -> String {
        let url = path.hasPrefix("/") ? URL(filePath: path) : directory.appending(path: path, directoryHint: .notDirectory)
        return url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
    }

    /// Whether `path` is Unwrap's tool in some copy of the app: `Contents/Helpers/unwrap` of a bundle whose identifier
    /// is Unwrap's, or of one that's gone (the app moved or deleted: the link is Unwrap's shape and leads nowhere).
    private static func isUnwrapTool(_ path: String) -> Bool {
        let suffix = ".app/\(bundlePath)"
        guard path.hasSuffix(suffix) else { return false }
        let app = String(path.dropLast(bundlePath.count + 1))
        let plist = URL(filePath: app).appending(path: "Contents/Info.plist", directoryHint: .notDirectory)
        guard FileManager.default.fileExists(atPath: plist.path(percentEncoded: false)) else { return true }
        let identifier = NSDictionary(contentsOf: plist)?["CFBundleIdentifier"] as? String
        return identifier?.hasPrefix(bundleIdentifierPrefix) == true
    }

    // MARK: Installing

    /// Why installing or uninstalling didn't.
    public enum Failure: Error, Equatable, Sendable {
        /// The directory (or the folder it's made in) isn't writable by the user: the administrator's way is
        /// ``runAsAdministrator(_:privileged:)``.
        case needsAdministrator
        /// Something else is at the link's path.
        case occupied
        /// The app runs from a translocated copy (``isTranslocated``).
        case translocated
        /// The administrator prompt was cancelled.
        case cancelled
        /// Anything else, described.
        case failed(String)

        /// What Settings shows.
        var message: LocalizedStringResource {
            switch self {
            case .needsAdministrator: .commandLineNeedsAdministrator
            case .occupied: .commandLineOccupied
            case .translocated: .commandLineTranslocated
            case .cancelled: .commandLineCancelled
            case let .failed(message): .commandLineFailure(message: message)
            }
        }
    }

    /// What ``runAsAdministrator(_:privileged:)`` does.
    public enum Action: Equatable, Sendable {
        case install
        case uninstall
    }

    /// Links the tool from ``link``: makes the directory where needed and replaces a link to another copy. Throws
    /// ``Failure/needsAdministrator`` where the user can't write.
    public func install() throws(Failure) {
        guard !isTranslocated else { throw .translocated }
        let current = state
        switch current {
        case .installed: return
        case .occupied: throw .occupied
        case .notInstalled, .otherCopy: break
        }
        guard Self.isWritable(directory) else { throw .needsAdministrator }
        let files = FileManager.default
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            if case .otherCopy = current { try files.removeItem(at: link) }
            try files.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: tool.path(percentEncoded: false))
        } catch {
            throw Self.failure(error)
        }
    }

    /// Removes ``link`` when it leads to this tool or another copy of it (nothing else). Throws
    /// ``Failure/needsAdministrator`` where the user can't write.
    public func uninstall() throws(Failure) {
        switch state {
        case .notInstalled: return
        case .occupied: throw .occupied
        case .installed, .otherCopy: break
        }
        guard Self.isWritable(directory) else { throw .needsAdministrator }
        do {
            try FileManager.default.removeItem(at: link)
        } catch {
            throw Self.failure(error)
        }
    }

    /// Whether the user can make items in `directory`, or make it in its nearest existing parent.
    private static func isWritable(_ directory: URL) -> Bool {
        var folder = directory.standardizedFileURL
        while !FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)), folder.pathComponents.count > 1 {
            folder = folder.deletingLastPathComponent()
        }
        return FileManager.default.isWritableFile(atPath: folder.path(percentEncoded: false))
    }

    private static func failure(_ error: any Error) -> Failure {
        if let error = error as? CocoaError, error.code == .fileWriteNoPermission { return .needsAdministrator }
        return .failed(error.localizedDescription)
    }

    // MARK: As an administrator

    /// The shell command that does `action` as ``install()`` and ``uninstall()`` do, for an administrator. It changes
    /// the link only if it's still what ``state`` saw: nothing there (not even a directory or a link to one, where
    /// `ln -s` would make the link inside), or a link that still leads where it did. `nil` when there's nothing to do
    /// or it mustn't (``State/occupied``).
    public func shellCommand(_ action: Action) -> String? {
        let (state, destination) = inspect()
        let tool = Self.quoted(tool.path(percentEncoded: false))
        let directory = Self.quoted(directory.path(percentEncoded: false))
        let link = Self.quoted(link.path(percentEncoded: false))
        let changed = "echo 'The unwrap command changed meanwhile: nothing was done.' >&2; exit 1"
        // The link as it read: the guard against replacing or removing anything it didn't see.
        let unchanged = destination.map { "if [ \"$(/usr/bin/readlink \(link))\" != \(Self.quoted($0)) ]; then \(changed); fi" }
        switch (action, state) {
        case (.install, .notInstalled):
            return "if [ -e \(link) ] || [ -L \(link) ]; then \(changed); fi; /bin/mkdir -p \(directory) && /bin/ln -s \(tool) \(link)"
        case (.install, .otherCopy):
            return unchanged.map { "\($0); /bin/ln -sfh \(tool) \(link)" }
        case (.uninstall, .installed), (.uninstall, .otherCopy):
            return unchanged.map { "\($0); /bin/rm \(link)" }
        default:
            return nil
        }
    }

    /// AppleScript running ``shellCommand(_:)`` with an administrator's rights (macOS asks for a password, naming
    /// what for), or as the user when `privileged` is `false` (tests); `nil` when there's nothing to run.
    public func administratorScript(_ action: Action, privileged: Bool = true) -> String? {
        guard let command = shellCommand(action) else { return nil }
        let what = action == .install ? "install the unwrap command in" : "remove the unwrap command from"
        let prompt = "Unwrap wants to \(what) \(Self.shownPath(directory))."
        let rights = privileged ? " with administrator privileges with prompt \(Self.appleScriptString(prompt))" : ""
        return "do shell script \(Self.appleScriptString(command))\(rights)"
    }

    /// Runs ``administratorScript(_:privileged:)`` through `osascript` (a process of its own: the prompt doesn't block
    /// the app's main thread, which `NSAppleScript` wants). Throws ``Failure/cancelled`` when the prompt is cancelled.
    @concurrent
    public func runAsAdministrator(_ action: Action, privileged: Bool = true) async throws(Failure) {
        guard !isTranslocated || action == .uninstall else { throw .translocated }
        guard let script = administratorScript(action, privileged: privileged) else {
            if state == .occupied { throw .occupied }
            return
        }
        let result = await Self.runOsascript(script)
        guard result.status != 0 else { return }
        // -128: "User canceled."
        if result.error.hasSuffix("(-128)") { throw .cancelled }
        throw .failed(Self.message(fromOsascript: result.error, status: result.status))
    }

    /// `osascript -` with `script` on its standard input (an argument would reach it decomposed, NFD, and stop matching
    /// a link's precomposed bytes): its exit status and standard error, trimmed. Waits on a thread of its own, not the
    /// cooperative pool's (the password prompt can stay up for minutes), reading standard error as it comes.
    private static func runOsascript(_ script: String) async -> (status: Int32, error: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(filePath: "/usr/bin/osascript")
                process.arguments = ["-"]
                let input = Pipe()
                let errors = Pipe()
                process.standardInput = input
                process.standardError = errors
                process.standardOutput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: (-1, error.localizedDescription))
                    return
                }
                // A script is a few hundred bytes: the pipe takes it whole.
                try? input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
                try? input.fileHandleForWriting.close()
                let data = (try? errors.fileHandleForReading.readToEnd()) ?? Data()
                process.waitUntilExit()
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(returning: (process.terminationStatus, text))
            }
        }
    }

    /// What `osascript`'s error says, without its location and number ("0:479: execution error: MESSAGE (1)").
    public static func message(fromOsascript error: String, status: Int32) -> String {
        guard !error.isEmpty else { return "osascript exited with \(status)." }
        var message = Substring(error)
        if let range = message.range(of: "execution error: ") { message = message[range.upperBound...] }
        if message.hasSuffix(")"), let open = message.lastIndex(of: "("), message[message.index(before: open)] == " " {
            message = message[..<message.index(before: open)]
        }
        return String(message)
    }

    /// `text` as one shell word: single-quoted, a quote inside written `'\''`.
    static func quoted(_ text: String) -> String {
        "'" + text.replacing("'", with: #"'\''"#) + "'"
    }

    /// `text` as an AppleScript string literal.
    static func appleScriptString(_ text: String) -> String {
        "\"" + text.replacing("\\", with: #"\\"#).replacing("\"", with: #"\""#) + "\""
    }
}
