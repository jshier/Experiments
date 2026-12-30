import BytesTestSupport
import ComposableArchitecture
import Foundation
import Observation
import Testing
import Unwrap

/// Quitting, as the app delegate runs it: on the main actor, where AppKit asks. Every wait is a suspension.
@Suite(.timeLimit(.minutes(1)))
@MainActor
struct QuitSequenceTests {
    static let zip = URL(filePath: "/archives/Photos.zip")
    static let late = URL(filePath: "/archives/Late.zip")

    private let expander = ScriptedExpander()

    private func store(identifier: any ArchiveIdentifier = NamedArchiveIdentifier()) -> StoreOf<Archiver> {
        Store(initialState: Archiver.State()) { [expander] in
            Archiver()
                .environment(\.archiveExpander, expander)
                .environment(\.archiveIdentifier, identifier)
                .environment(\.archiveInspector, ScriptedInspector())
                .environment(\.continuousClock, ControlledClock())
                .environment(\.uuid, .incrementing)
                .environment(\.workspace, MockWorkspace(revealsExpandedItems: false))
        }
    }

    @Test func `quitting stops what's running, cleans up, then replies`() async {
        let store = store()
        store.send(.archivesOpened([Self.zip]))
        #expect(await expander.waitForStart(of: Self.zip))
        let events = Watched<[String]>([])
        let quitting = QuitSequence(store: store) { [expander] in
            events.update { $0.append("cleaned up, \(expander.cancelled.count) cancelled") }
        }
        quitting.begin { events.update { $0.append("replied") } }
        await events.until { $0.last == "replied" }
        #expect(events.value == ["cleaned up, 1 cancelled", "replied"])
    }

    /// A drag dropped in the Finder and still being extracted: the Finder has its answer before the app goes.
    @Test func `quitting answers what the Finder was promised`() async {
        let inspector = ScriptedInspector()
        inspector.setStaging(StagedSelection(selection: nil, paths: [1: "one.txt", 2: "two.txt"]))
        var opened = Inspector.State(id: UUID(1), archive: Self.zip)
        opened.phase = .read
        var state = Archiver.State()
        state.inspectors = [opened]
        let store = Store(initialState: state) { [expander] in
            Archiver()
                .environment(\.archiveExpander, expander)
                .environment(\.archiveInspector, inspector)
                .environment(\.continuousClock, ControlledClock())
                .environment(\.uuid, .incrementing)
                .environment(\.workspace, MockWorkspace(revealsExpandedItems: false))
        }
        let events = Watched<[String]>([])
        // One of two asked for: the other, never asked for, holds up nothing.
        store.send(.itemPromised(ItemPromise(
            drag: UUID(2), inspector: UUID(1), nodes: [1, 2], node: 1, destination: URL(filePath: "/dropped/one.txt"),
            reply: PromiseReply { failure in events.update { $0.append(failure == .cancelled ? "answered" : "kept") } }
        )))
        #expect(await expander.waitForStart(of: Self.zip))
        let quitting = QuitSequence(store: store) { events.update { $0.append("cleaned up") } }
        quitting.begin { events.update { $0.append("replied") } }
        await events.until { $0.last == "replied" }
        #expect(events.value == ["answered", "cleaned up", "replied"])
    }

    /// AppKit delivers archives while it waits for the reply: one opened as the journal is pruned is expanded first.
    @Test func `an archive opened while quitting is expanded before the app goes`() async {
        let store = store()
        let events = Watched<[String]>([])
        let quitting = QuitSequence(store: store) {
            events.update { $0.append("cleaned up") }
            if events.value.count == 1 { store.send(.archivesOpened([Self.late])) }
        }
        quitting.begin { events.update { $0.append("replied") } }
        #expect(await expander.waitForStart(of: Self.late))
        #expect(events.value == ["cleaned up"])
        expander.finish(Self.late, with: .expanded(URL(filePath: "/archives/Late")))
        await events.until { $0.last == "replied" }
        #expect(events.value == ["cleaned up", "cleaned up", "replied"])
        #expect(expander.cancelled.isEmpty)
    }

    /// An archive opened while quitting, on a server that never answers: given up, and the app goes.
    @Test func `an archive that never answers doesn't keep the app from quitting`() async {
        let store = store(identifier: HeldArchiveIdentifier())
        let clock = ControlledClock()
        let events = Watched<[String]>([])
        let quitting = QuitSequence(store: store, clock: clock) {
            events.update { $0.append("cleaned up") }
            if events.value.count == 1 { store.send(.archivesOpened([Self.late])) }
        }
        quitting.begin { events.update { $0.append("replied") } }
        await clock.waitForSleep(endingIn: QuitSequence.patience)
        #expect(events.value == ["cleaned up"])
        clock.advance(by: QuitSequence.patience)
        await events.until { $0.last == "replied" }
        #expect(events.value == ["cleaned up", "cleaned up", "replied"])
        #expect(store.openRequests.isEmpty)
    }

    /// AppKit would quit at once on a second `terminate` before the first's reply.
    @Test func `asked again while quitting, terminate isn't called`() async {
        let gate = Watched(false)
        let quitting = QuitSequence(store: store()) { await gate.until { $0 } }
        let replied = Watched(false)
        var terminations = 0
        quitting.request {
            terminations += 1
            quitting.begin { replied.update { $0 = true } }
        }
        quitting.request { terminations += 1 }
        #expect(terminations == 1)
        gate.update { $0 = true }
        await replied.until { $0 }
    }
}
