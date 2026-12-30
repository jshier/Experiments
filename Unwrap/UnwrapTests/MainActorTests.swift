#if DEBUG
import BytesTestSupport
import ComposableArchitecture
import Disk
import Foundation
import Observation
import Synchronization
import Testing
import Unwrap

/// The app's features on the main actor, as the app runs them, with what's live behind them and real files: none of it
/// makes a file system call on the main thread (Disk's `MainThreadCalls`, which debug builds alone have).
///
/// The one suite here on the main actor: the thread is what it's about. Every wait in it is a suspension, so it holds up
/// nothing else. The clock never moves: the progress window, which would poll, stays closed.
@Suite(.timeLimit(.minutes(1)))
@MainActor
struct MainActorTests {
    @Test func `opening, expanding, and inspecting archives`() async throws {
        let files = try await Files.make()
        let calls = await Self.fileCallsOnMainThread {
            let inspector = LiveArchiveInspector()
            let expander = LiveArchiveExpander(journal: SweepJournal(file: files.journal), previewFolder: files.previews)
            let store = Store(initialState: Archiver.State()) {
                Archiver()
                    .environment(\.archiveExpander, expander)
                    .environment(\.archiveIdentifier, LiveArchiveIdentifier())
                    .environment(\.archiveInspector, inspector)
                    .environment(\.continuousClock, ControlledClock())
                    .environment(\.uuid, .incrementing)
                    .environment(\.workspace, MockWorkspace(revealsExpandedItems: false))
            }
            store.send(.archivesOpened([files.first, files.second]))
            #expect(!store.isIdle)
            await Self.wait { store.isIdle || !store.alerts.isEmpty }
            #expect(store.alerts.map(\.message) == [])

            // One of them again before the first request is answered: its window, not another.
            store.send(.serviceInvoked([files.first, files.second], .inspect))
            store.send(.serviceInvoked([files.first], .inspect))
            await Self.wait { store.inspectorFocusRequest != nil }
            #expect(store.inspectors.map(\.archive) == [files.first, files.second])
            // Their windows name their files only once each was opened: AppKit looks at a file it's given on this thread.
            #expect(store.inspectors.allSatisfy { !inspector.hasAnswered($0.id) })
            for inspector in store.inspectors { store.send(.inspectors(inspector.id, .windowBecameVisible)) }
            await Self.wait { store.inspectors.allSatisfy { $0.phase != .reading } }
            #expect(store.inspectors.allSatisfy { $0.phase == .read && inspector.hasAnswered($0.id) })

            store.send(.inspectors(store.inspectors[0].id, .extractButtonTapped))
            await Self.wait { !store.expansions.isEmpty }
            await Self.wait { store.expansions.isEmpty }
            #expect(store.alerts.map(\.message) == [])

            // Its file previewed, then dragged out.
            let first = store.inspectors[0].id
            store.send(.inspectors(first, .quickLookTapped([1])))
            await Self.wait { store.inspectors[0].preview?.files.isEmpty == false }
            store.send(.inspectors(first, .previewClosed))
            let answer = Watched<[PromiseFailure?]>([])
            store.send(.itemPromised(ItemPromise(
                drag: UUID(), inspector: first, nodes: [1], node: 1, destination: files.directory.url.appending(path: "Dragged"),
                reply: PromiseReply { failure in answer.update { $0.append(failure) } }
            )))
            await answer.until { !$0.isEmpty }
            #expect(answer.value == [nil])
            store.send(.quitRequested)
            await Self.wait { store.isIdle }
        }
        #expect(calls == [])
        #expect(await files.names().filter { !$0.contains(".") } == ["Dragged", "First", "First 2", "Previews", "Second"])
        await files.remove()
    }

    @Test func `reading the command's status`() async {
        let calls = await Self.fileCallsOnMainThread {
            let store = Store(initialState: CommandLineSettings.State()) {
                CommandLineSettings()
                    .environment(\.commandLineInstaller, LiveCommandLineInstaller(tool: .embedded()))
            }
            store.send(.paneAppeared)
            await Self.wait { store.toolState != nil }
        }
        #expect(calls == [])
    }

    /// What launching and quitting do with the journal.
    @Test func `sweeping and pruning the journal`() async throws {
        let files = try await Files.make()
        let calls = await Self.fileCallsOnMainThread {
            let journal = SweepJournal(file: files.leftJournal)
            await journal.sweepLeftovers()
            await journal.prune()
        }
        #expect(calls == [])
        await files.remove()
    }

    /// The check itself: the same journal read here is caught.
    @Test func `a file system call here is caught`() async throws {
        let files = try await Files.make()
        let calls = await Self.fileCallsOnMainThread {
            _ = SweepJournal(file: files.leftJournal).savedFolders
        }
        #expect(calls == ["the sweep journal"])
        await files.remove()
    }

    /// The file system calls `body` and the tasks it starts make on the main thread.
    private static func fileCallsOnMainThread(_ body: () async -> Void) async -> [String] {
        let calls = Calls()
        await MainThreadCalls.reporting(to: { call in calls.names.withLock { $0.append(call) } }) { await body() }
        return calls.names.withLock { $0 }
    }

    private final class Calls: Sendable {
        let names = Mutex<[String]>([])
    }

    private static func wait(until condition: @escaping @MainActor @Sendable () -> Bool) async {
        for await isMet in Observations({ condition() }) where isMet { return }
    }
}

/// Two archives (uuencoded text), a journal naming nothing, and one naming their folder, as a crashed launch leaves it.
private struct Files: Sendable {
    let directory: TemporaryDirectory
    let first: URL
    let second: URL
    let journal: URL
    let leftJournal: URL
    let previews: URL

    @concurrent
    static func make() async throws -> Files {
        let directory = try TemporaryDirectory(prefix: "UnwrapTests", resolvingSymbolicLinks: true)
        let files = Files(
            directory: directory, first: directory.url.appending(path: "First.uu"), second: directory.url.appending(path: "Second.uu"),
            journal: directory.url.appending(path: "Sweep Folders.json"), leftJournal: directory.url.appending(path: "Left Folders.json"),
            previews: directory.url.appending(path: "Previews")
        )
        for (file, name) in [(files.first, "first.txt"), (files.second, "second.txt")] {
            try Data("begin 644 \(name)\n%:&5L;&\\`\n`\nend\n".utf8).write(to: file)
        }
        try JSONEncoder().encode([directory.url.path(percentEncoded: false)]).write(to: files.leftJournal)
        return files
    }

    @concurrent
    func names() async -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.url.path(percentEncoded: false))) ?? []).sorted()
    }

    @concurrent
    func remove() async {
        directory.remove()
    }
}
#endif
