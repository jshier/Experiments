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
