import BytesTestSupport
import Foundation
import Testing

/// One launch of the app for a whole suite, at the level its tests work on: the suite's archives opened at launch,
/// the app quit after the suite's last test. Tests read it as ``current`` and leave the screen as they found it (a
/// search cleared, the outline as it was), so none depends on another's order or has to navigate back.
///
/// The archive opens from ``UITestArchives/workDirectory`` (where expansions write beside it). One per session: the
/// launch is what opens it (``UnwrapApp/launch(opening:as:)``).
struct AppSession: SuiteTrait, TestScoping {
    /// What the suite's tests reach.
    struct Session: Sendable {
        let app: UnwrapApp
    }

    @TaskLocal static var current: Session?

    let archive: String?
    let action: UnwrapApp.OpenAction
    /// More launch arguments (a probe's).
    let arguments: [String]

    /// Once around the suite, not around each test.
    var isRecursive: Bool { false }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        let file = try archive.map { try UITestArchives.file($0) }
        let app = await UnwrapApp.launch(opening: file, as: action, arguments: arguments)
        try await Self.$current.withValue(Session(app: app)) {
            try await function()
        }
        await app.terminate()
    }

    /// The session of the suite running this test.
    static func require(sourceLocation: SourceLocation = #_sourceLocation) throws -> Session {
        try #require(current, "no AppSession: the suite needs `.appSession(…)`", sourceLocation: sourceLocation)
    }
}

extension Trait where Self == AppSession {
    /// Launches the app once for the suite, opening `archive` (a name in the archive-coverage set) with `action`, or
    /// with nothing (the launch window).
    static func appSession(opening archive: String? = nil, as action: UnwrapApp.OpenAction = .expand, arguments: [String] = []) -> Self {
        AppSession(archive: archive, action: action, arguments: arguments)
    }
}

/// TestData's archive-coverage set (`Tools/test-data fetch archive-coverage`).
enum UITestArchives {
    static let set = "archive-coverage"

    /// Whether the tests can run: the set fetched, and the work folder made.
    static var isAvailable: Bool { workDirectory != nil && (try? TestData.file(set: set, name: "aa.json")) != nil }

    /// A folder the app works in, holding clones of the archives the tests open (`mise run test --ui` makes it). The
    /// runner is sandboxed: it reads anywhere but writes only in its container, the app may not open what's in
    /// another app's container, and what the runner opens from the repository never reaches the app (measured: an
    /// archive in TestData opened with `XCUIApplication.open(_:)` wasn't, one in the temporary directory was).
    static var workDirectory: URL? {
        ProcessInfo.processInfo.environment["UNWRAP_UI_WORK"].map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    /// The work folder's clone of the set's `name`.
    static func file(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> URL {
        let directory = try #require(workDirectory, "no work folder: run with mise run test --ui", sourceLocation: sourceLocation)
        let file = directory.appending(path: name)
        try #require(FileManager.default.fileExists(atPath: file.path), "\(name) isn't in the work folder (mise.toml's run_ui clones it)", sourceLocation: sourceLocation)
        return file
    }

    /// The work folder's pair of archives in `name`, and their names (mise.toml's run_ui clones them).
    static let pairNames = ["tree-lzfse-1m.aar", "tree-zip-y.zip"]

    /// The text of the set's file `name` (a password or key), without its line break.
    static func text(_ name: String) throws -> String {
        try String(contentsOf: TestData.file(set: set, name: name), encoding: .utf8).trimmingCharacters(in: .newlines)
    }
}
