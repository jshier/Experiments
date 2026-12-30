import BytesTesting
import BytesTestSupport
import ComposableArchitecture
import ComposableArchitectureTestSupport
import Foundation
import NativeArchives
import Testing
import Unwrap

/// Items dragged out of the inspector: the Finder's promises, the one extraction that keeps them, and how each ends.
@Suite(
    .ownThreads(timeLimit: .seconds(5)),
    .transformEnvironment {
        $0.archiveExpander = ScriptedExpander()
        $0.archiveIdentifier = NamedArchiveIdentifier()
        $0.archiveInspector = ScriptedInspector()
        $0.continuousClock = ControlledClock()
        $0.uuid = .incrementing
        $0.workspace = MockWorkspace(revealsExpandedItems: true)
    }
)
struct ItemDragTests {
    @FeatureEnvironment(\.archiveExpander, as: ScriptedExpander.self) var expander
    @FeatureEnvironment(\.archiveInspector, as: ScriptedInspector.self) var inspector
    @FeatureEnvironment(\.continuousClock, as: ControlledClock.self) var clock
    @FeatureEnvironment(\.workspace, as: MockWorkspace.self) var workspace

    private static let zip = URL(filePath: "/archives/Photos.zip")
    private static let folder = URL(filePath: "/dropped/", directoryHint: .isDirectory)
    private static let drag = UUID(100)
    private static let selection = ExpansionSelection(entries: EntrySelection(["a/one.txt", "a/b/two.txt"], literal: true), strippedComponents: 1, itemCount: 2)
    private static let staging = StagedSelection(selection: selection, paths: [3: "one.txt", 4: "b"])
    private static let stagedFolder = URL(filePath: "/dropped/.Photos.partial")

    /// The Finder's side of a drag: what it was told of each item.
    private final class Finder: Sendable {
        let answers = Watched<[Int32: [PromiseFailure?]]>([:])

        func promise(_ node: Int32, of nodes: [Int32] = [3, 4]) -> ItemPromise {
            ItemPromise(
                drag: ItemDragTests.drag, inspector: UUID(1), nodes: nodes, node: node,
                destination: ItemDragTests.folder.appending(path: "Item \(node)"),
                reply: PromiseReply { [answers] failure in answers.update { $0[node, default: []].append(failure) } }
            )
        }
    }

    /// The app with one archive's inspector, read.
    private static func state() -> Archiver.State {
        var inspector = Inspector.State(id: UUID(1), archive: zip)
        inspector.phase = .read
        var state = Archiver.State()
        state.inspectors = [inspector]
        return state
    }

    private static func expansion(_ selection: ExpansionSelection? = selection) -> Expansion.State.DebugSnapshot {
        Expansion.State.DebugSnapshot(id: drag, archive: zip, selection: selection, destination: .promises(in: folder))
    }

    @Test func `one extraction keeps every promise`() async {
        inspector.setStaging(Self.staging)
        let finder = Finder()
        let store = await TestStoreActor(initialState: Self.state()) { Archiver() }
        let first = finder.promise(3)
        let second = finder.promise(4)
        await store.send(.itemPromised(first)) {
            $0.drags = [ItemDrag(id: Self.drag, archive: Self.zip, unanswered: [3, 4], paths: Self.staging.paths, waiting: [first])]
            $0.expansions = [Self.expansion()]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        #expect(expander.destinations == [Self.drag: .promises(in: Self.folder)])
        #expect(expander.selections[Self.zip] == [Self.selection])
        // The second waits for the same extraction.
        await store.send(.itemPromised(second)) {
            $0.drags[0].waiting = [first, second]
        }
        #expect(finder.answers.value.isEmpty)

        expander.finish(Self.zip, with: .expanded(Self.stagedFolder))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.drags = []
        }?.value
        #expect(await expander.waitForDiscard(of: Self.drag))
        #expect(finder.answers.value == [3: [nil], 4: [nil]])
        #expect(Set(expander.moves.map(\.path)) == ["one.txt", "b"])
        #expect(Set(expander.moves.map(\.destination)) == [first.destination, second.destination])
        #expect(expander.starts == [Self.zip: 1])
        #expect(expander.discarded == [Self.drag])
        // Where it went is where it was dropped: nothing to reveal.
        #expect(workspace.revealedURLs.isEmpty)
        await store.dismount()
    }

    @Test func `a single item is whatever came out, and one asked for late is still there`() async {
        inspector.setStaging(Self.staging)
        let finder = Finder()
        let store = await TestStoreActor(initialState: Self.state()) { Archiver() }
        let first = finder.promise(3)
        await store.send(.itemPromised(first)) {
            $0.drags = [ItemDrag(id: Self.drag, archive: Self.zip, unanswered: [3, 4], paths: Self.staging.paths, waiting: [first])]
            $0.expansions = [Self.expansion()]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        expander.finish(Self.zip, with: .expanded(Self.stagedFolder))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.drags[0].phase = .staged
            $0.drags[0].unanswered = [4]
            $0.drags[0].waiting = []
        }
        // Kept for the rest, for a while.
        await clock.waitForSleep(endingIn: Archiver.promisePatience)
        #expect(expander.discarded.isEmpty)
        await store.send(.itemPromised(finder.promise(4))) {
            $0.drags = []
        }
        #expect(await expander.waitForDiscard(of: Self.drag))
        #expect(finder.answers.value == [3: [nil], 4: [nil]])
        #expect(expander.starts == [Self.zip: 1])
        await store.dismount()
    }

    @Test func `items never asked for are given up`() async {
        inspector.setStaging(Self.staging)
        let finder = Finder()
        let store = await TestStoreActor(initialState: Self.state()) { Archiver() }
        let first = finder.promise(3)
        await store.send(.itemPromised(first)) {
            $0.drags = [ItemDrag(id: Self.drag, archive: Self.zip, unanswered: [3, 4], paths: Self.staging.paths, waiting: [first])]
            $0.expansions = [Self.expansion()]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        expander.finish(Self.zip, with: .expanded(Self.stagedFolder))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.drags[0].phase = .staged
            $0.drags[0].unanswered = [4]
            $0.drags[0].waiting = []
        }
        await clock.waitForSleep(endingIn: Archiver.promisePatience)
        clock.advance(by: Archiver.promisePatience)
        #expect(await expander.waitForDiscard(of: Self.drag))
        await store.expect { $0.drags = [] }
        await store.dismount()
    }

    @Test func `cancelling the row ends its promises, and later ones at once`() async {
        inspector.setStaging(Self.staging)
        let finder = Finder()
        let store = await TestStoreActor(initialState: Self.state()) { Archiver() }
        let first = finder.promise(3)
        await store.send(.itemPromised(first)) {
            $0.drags = [ItemDrag(id: Self.drag, archive: Self.zip, unanswered: [3, 4], paths: Self.staging.paths, waiting: [first])]
            $0.expansions = [Self.expansion()]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        await store.send(to: \.expansions[0], .cancelButtonTapped) {
            $0.expansions[0].isCancelling = true
        }
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.drags[0].phase = .ended(.cancelled)
            $0.drags[0].unanswered = [4]
            $0.drags[0].waiting = []
        }
        #expect(finder.answers.value == [3: [.cancelled]])
        await store.send(.itemPromised(finder.promise(4))) {
            $0.drags = []
        }
        #expect(finder.answers.value == [3: [.cancelled], 4: [.cancelled]])
        #expect(expander.starts == [Self.zip: 1])
        #expect(expander.moves.isEmpty)
        await store.dismount()
    }

    /// Cancelled with one item asked for, another asked for later, and the third never: the drag isn't kept for that one.
    @Test func `an ended drag is forgotten, whatever was asked for meanwhile`() async {
        let staging = StagedSelection(selection: Self.selection, paths: [3: "a", 4: "b", 5: "c"])
        inspector.setStaging(staging)
        let finder = Finder()
        let store = await TestStoreActor(initialState: Self.state()) { Archiver() }
        let first = finder.promise(3, of: [3, 4, 5])
        await store.send(.itemPromised(first)) {
            $0.drags = [ItemDrag(id: Self.drag, archive: Self.zip, unanswered: [3, 4, 5], paths: staging.paths, waiting: [first])]
            $0.expansions = [Self.expansion()]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        expander.finish(Self.zip, with: .cancelled)
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.drags[0].phase = .ended(.cancelled)
            $0.drags[0].unanswered = [4, 5]
            $0.drags[0].waiting = []
        }
        await clock.waitForSleep(endingIn: Archiver.promisePatience)
        clock.advance(by: .seconds(1))
        await store.send(.itemPromised(finder.promise(4, of: [3, 4, 5]))) {
            $0.drags[0].unanswered = [5]
        }
        // A wait of its own, a second behind the first.
        await clock.waitForSleep(endingIn: Archiver.promisePatience)
        clock.advance(by: Archiver.promisePatience)
        #expect(await expander.waitForDiscard(of: Self.drag))
        await store.expect { $0.drags = [] }
        #expect(finder.answers.value == [3: [.cancelled], 4: [.cancelled]])
        await store.dismount()
    }

    /// A full or ejected volume fails every item of a drag: each is told to the Finder, and one alert says why.
    @Test func `items that can't be moved are one alert`() async {
        inspector.setStaging(Self.staging)
        expander.failMoves(with: .failed("The disk is full."))
        let finder = Finder()
        let store = await TestStoreActor(initialState: Self.state()) { Archiver() }
        let first = finder.promise(3), second = finder.promise(4)
        await store.send(.itemPromised(first)) {
            $0.drags = [ItemDrag(id: Self.drag, archive: Self.zip, unanswered: [3, 4], paths: Self.staging.paths, waiting: [first])]
            $0.expansions = [Self.expansion()]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        await store.send(.itemPromised(second)) {
            $0.drags[0].waiting = [first, second]
        }
        expander.finish(Self.zip, with: .expanded(Self.stagedFolder))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.drags = []
            $0.alerts = [FailureAlert(id: UUID(1), archive: Self.zip, message: "The disk is full.")]
        }?.value
        #expect(finder.answers.value == [3: [.failed("The disk is full.")], 4: [.failed("The disk is full.")]])
        await store.dismount()
    }

    @Test func `a failure is one alert, and an error for each item`() async {
        inspector.setStaging(Self.staging)
        let finder = Finder()
        let store = await TestStoreActor(initialState: Self.state()) { Archiver() }
        let first = finder.promise(3)
        let second = finder.promise(4)
        await store.send(.itemPromised(first)) {
            $0.drags = [ItemDrag(id: Self.drag, archive: Self.zip, unanswered: [3, 4], paths: Self.staging.paths, waiting: [first])]
            $0.expansions = [Self.expansion()]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        await store.send(.itemPromised(second)) {
            $0.drags[0].waiting = [first, second]
        }
        expander.finish(Self.zip, with: .failed("Damaged."))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.drags = []
            $0.alerts = [FailureAlert(id: UUID(1), archive: Self.zip, message: "Damaged.")]
        }
        #expect(finder.answers.value == [3: [.failed("Damaged.")], 4: [.failed("Damaged.")]])
        await store.dismount()
    }

    /// An archive whose names are open asks for its password at the first extraction: in the drag's row, once for the
    /// window.
    @Test func `a password is asked for in the row, and kept for the inspector`() async {
        inspector.setStaging(Self.staging)
        let finder = Finder()
        let store = await TestStoreActor(initialState: Self.state()) { Archiver() }
        let only = finder.promise(3, of: [3])
        await store.send(.itemPromised(only)) {
            $0.drags = [ItemDrag(id: Self.drag, archive: Self.zip, unanswered: [3], paths: Self.staging.paths, waiting: [only])]
            $0.expansions = [Self.expansion()]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        expander.finish(Self.zip, with: .needsCredential(CredentialRequest(kind: .password)))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions[0].credentialRequest = CredentialRequest(kind: .password)
            $0.isProgressWindowVisible = true
        }
        #expect(finder.answers.value.isEmpty)
        await store.modify { $0.expansions[0].credentialText = "sesame" }
        let credentials = ArchiveCredentials(values: [.password: "sesame"])
        await store.send(to: \.expansions[0], .credentialSubmitButtonTapped) {
            $0.expansions[0].credentials = credentials
            $0.expansions[0].credentialRequest = nil
            $0.expansions[0].credentialText = ""
        }
        #expect(await expander.waitForStart(of: Self.zip, count: 2))
        expander.finish(Self.zip, with: .expanded(Self.stagedFolder))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.drags = []
            $0.inspectors[0].credentials = credentials
            $0.isProgressWindowVisible = false
        }?.value
        #expect(finder.answers.value == [3: [nil]])
        // The one item, by whatever name the volume gave it.
        #expect(expander.moves.map(\.path) == [nil])
        await store.dismount()
    }

    @Test func `an item that can't be moved says why`() async {
        inspector.setStaging(Self.staging)
        expander.failMoves(with: .failed("The disk is full."))
        let finder = Finder()
        let store = await TestStoreActor(initialState: Self.state()) { Archiver() }
        let only = finder.promise(3, of: [3])
        await store.send(.itemPromised(only)) {
            $0.drags = [ItemDrag(id: Self.drag, archive: Self.zip, unanswered: [3], paths: Self.staging.paths, waiting: [only])]
            $0.expansions = [Self.expansion()]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        expander.finish(Self.zip, with: .expanded(Self.stagedFolder))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.drags = []
            $0.alerts = [FailureAlert(id: UUID(1), archive: Self.zip, message: "The disk is full.")]
        }?.value
        #expect(finder.answers.value == [3: [.failed("The disk is full.")]])
        #expect(await expander.waitForDiscard(of: Self.drag))
        await store.dismount()
    }

    @Test func `quitting in the middle cancels, and the Finder hears so`() async {
        inspector.setStaging(Self.staging)
        let finder = Finder()
        let store = await TestStoreActor(initialState: Self.state()) { Archiver() }
        let only = finder.promise(3, of: [3])
        await store.send(.itemPromised(only)) {
            $0.drags = [ItemDrag(id: Self.drag, archive: Self.zip, unanswered: [3], paths: Self.staging.paths, waiting: [only])]
            $0.expansions = [Self.expansion()]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        await store.send(.quitRequested) {
            $0.expansions[0].isCancelling = true
            $0.inspectors = []
        }
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.drags = []
        }
        #expect(finder.answers.value == [3: [.cancelled]])
        #expect(expander.cancelled == [Self.zip])
        #expect(await store.run { $0.state.isIdle })
        await store.dismount()
    }

    @Test func `a window closed before the drop has nothing to give`() async {
        let finder = Finder()
        let store = await TestStoreActor(initialState: Archiver.State()) { Archiver() }
        await store.send(.itemPromised(finder.promise(3)))
        #expect(finder.answers.value == [3: [.cancelled]])
        await store.dismount()
    }

    @Test func `an answer is given once, and a dropped promise is cancelled`() {
        let answers = Watched<[PromiseFailure?]>([])
        do {
            let reply = PromiseReply { failure in answers.update { $0.append(failure) } }
            reply(nil)
            reply(.cancelled)
        }
        #expect(answers.value == [nil])
        do { _ = PromiseReply { failure in answers.update { $0.append(failure) } } }
        #expect(answers.value == [nil, .cancelled])
        #expect(PromiseFailure.cancelled.cocoaError.code == CocoaError.userCancelled.rawValue)
        #expect(PromiseFailure.failed("Damaged.").cocoaError.localizedDescription == "Damaged.")
    }
}
