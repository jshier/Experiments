import BytesTesting
import BytesTestSupport
import ComposableArchitecture
import ComposableArchitectureTestSupport
import Foundation
import NativeArchives
import Testing
import Unwrap

/// Quick Look in the inspector: a file is extracted when it's shown, one at a time, and goes with the panel.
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
struct PreviewTests {
    @FeatureEnvironment(\.archiveExpander, as: ScriptedExpander.self) var expander
    @FeatureEnvironment(\.archiveInspector, as: ScriptedInspector.self) var inspector
    @FeatureEnvironment(\.workspace, as: MockWorkspace.self) var workspace

    private static let zip = URL(filePath: "/archives/Photos.zip")
    private static let one = PreviewItem(node: 3, name: "one.txt", bytesToDecode: 10)
    private static let two = PreviewItem(node: 5, name: "two.txt", bytesToDecode: 20)
    private static let large = PreviewItem(node: 7, name: "large.mov", bytesToDecode: Inspector.Preview.unaskedByteCount + 1)
    private static let selection = ExpansionSelection(entries: EntrySelection(["a/one.txt"], literal: true), strippedComponents: 1, itemCount: 1)
    private static let file = URL(filePath: "/previews/.one/one.txt")

    /// The app with one archive's inspector, read, and `selection` selected.
    private static func state(selecting selection: Set<Int32>) -> Archiver.State {
        var inspector = Inspector.State(id: UUID(1), archive: zip)
        inspector.phase = .read
        inspector.selection = selection
        var state = Archiver.State()
        state.inspectors = [inspector]
        return state
    }

    private static func expansion(_ id: Int, of node: Int32) -> Expansion.State.DebugSnapshot {
        Expansion.State.DebugSnapshot(id: UUID(id), archive: zip, selection: selection, destination: .preview(node: node, inspector: UUID(1)))
    }

    private static func preview(_ items: [PreviewItem], _ change: (inout Inspector.Preview) -> Void = { _ in }) -> Inspector.Preview {
        var preview = Inspector.Preview(items: items)
        change(&preview)
        return preview
    }

    /// The app with the panel open on `items`, the first being extracted (by the expansion `UUID(1)`).
    private func openPanel(on items: [PreviewItem]) async -> TestStoreActor<Archiver> {
        inspector.setPreviewItems([Self.one, Self.two, Self.large])
        inspector.setExtraction(Self.selection)
        let store = await TestStoreActor(initialState: Self.state(selecting: Set(items.map(\.node)))) { Archiver() }
        await store.send(.inspectors(UUID(1), .spaceKeyPressed))
        await store.receive(\.inspectors, timeout: .seconds(5)) {
            $0.inspectors[0].preview = Self.preview(items) { $0.expansion = UUID(1) }
            $0.expansions = [Self.expansion(1, of: items[0].node)]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        return store
    }

    /// Ends the running expansion with a file for the panel.
    private func finish(_ id: Int, of node: Int32, in store: TestStoreActor<Archiver>) async {
        expander.finish(Self.zip, with: .expanded(Self.file))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.inspectors[0].preview?.expansion = nil
            $0.inspectors[0].preview?.files[node] = Inspector.PreviewFile(expansion: UUID(id), url: Self.file)
        }
    }

    @Test func `Space extracts the selected file alone, and closing removes it`() async {
        let store = await openPanel(on: [Self.one])
        #expect(inspector.extractions == [[3]])
        #expect(expander.selections[Self.zip] == [Self.selection])
        #expect(expander.destinations == [UUID(1): .preview(node: 3, inspector: UUID(1))])
        expander.finish(Self.zip, with: .expanded(Self.file, warning: "No quarantine there."))
        // Shown in the panel: not revealed, and no alert for a temporary folder's shortcomings.
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.inspectors[0].preview?.expansion = nil
            $0.inspectors[0].preview?.files = [3: Inspector.PreviewFile(expansion: UUID(1), url: Self.file)]
        }
        #expect(workspace.revealedURLs.isEmpty)
        #expect(expander.discarded.isEmpty)

        await store.send(.inspectors(UUID(1), .previewClosed)) {
            $0.inspectors[0].preview = nil
        }
        #expect(await expander.waitForDiscard(of: UUID(1)))
        await store.dismount()
    }

    @Test func `the panel's arrows extract each file once, the one before given up`() async {
        let store = await openPanel(on: [Self.one, Self.two])
        await store.send(.inspectors(UUID(1), .previewIndexChanged(1))) {
            $0.inspectors[0].preview?.current = 1
            $0.inspectors[0].preview?.expansion = UUID(2)
            $0.expansions[0].isCancelling = true
            $0.expansions.append(Self.expansion(2, of: 5))
        }
        // The first ends: the panel, which waits for the second, isn't its business any more.
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions.remove(at: 0)
        }
        #expect(await expander.waitForStart(of: Self.zip, count: 2))
        #expect(expander.cancelled == [Self.zip])
        let file = URL(filePath: "/previews/.two/two.txt")
        expander.finish(Self.zip, with: .expanded(file))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.inspectors[0].preview?.expansion = nil
            $0.inspectors[0].preview?.files = [5: Inspector.PreviewFile(expansion: UUID(2), url: file)]
        }
        // There already.
        await store.send(.inspectors(UUID(1), .previewIndexChanged(1)))
        await store.send(.inspectors(UUID(1), .previewIndexChanged(9)))
        #expect(expander.starts == [Self.zip: 2])
        await store.dismount()
    }

    @Test func `cancelling the row closes the panel`() async {
        let store = await openPanel(on: [Self.one])
        await store.send(to: \.expansions[0], .cancelButtonTapped) {
            $0.expansions[0].isCancelling = true
        }
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.inspectors[0].preview = nil
        }
        await store.dismount()
    }

    @Test func `a failure is an alert, and closes the panel`() async {
        let store = await openPanel(on: [Self.one])
        expander.finish(Self.zip, with: .failed("Damaged."))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.inspectors[0].preview = nil
            $0.alerts = [FailureAlert(id: UUID(2), archive: Self.zip, message: "Damaged.")]
        }
        await store.dismount()
    }

    @Test func `closing the panel stops its extraction`() async {
        let store = await openPanel(on: [Self.one])
        await store.send(.inspectors(UUID(1), .spaceKeyPressed)) {
            $0.inspectors[0].preview = nil
            $0.expansions[0].isCancelling = true
        }
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
        }
        #expect(expander.cancelled == [Self.zip])
        await store.dismount()
    }

    /// A file that arrives as the panel closes: nobody keeps it.
    @Test func `an extraction that finishes too late is discarded`() async {
        let store = await openPanel(on: [Self.one])
        expander.holdCancelled()
        await store.send(.inspectors(UUID(1), .previewClosed)) {
            $0.inspectors[0].preview = nil
            $0.expansions[0].isCancelling = true
        }
        expander.releaseCancelled(UUID(1), with: .expanded(Self.file))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
        }
        #expect(await expander.waitForDiscard(of: UUID(1)))
        await store.dismount()
    }

    @Test func `closing the window ends the preview with it`() async {
        let store = await openPanel(on: [Self.one])
        await store.send(.inspectors(UUID(1), .closeButtonTapped)) {
            $0.inspectors = []
            $0.expansions[0].isCancelling = true
        }
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
        }
        #expect(await store.run { $0.state.isIdle })
        await store.dismount()
    }

    @Test func `quitting removes what the panel shows`() async {
        let store = await openPanel(on: [Self.one])
        expander.finish(Self.zip, with: .expanded(Self.file))
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.inspectors[0].preview?.expansion = nil
            $0.inspectors[0].preview?.files = [3: Inspector.PreviewFile(expansion: UUID(1), url: Self.file)]
        }
        await store.send(.quitRequested) {
            $0.inspectors = []
        }
        #expect(await expander.waitForDiscard(of: UUID(1)))
        await store.dismount()
    }

    @Test func `a file that takes a lot of decoding is asked about first`() async {
        inspector.setPreviewItems([Self.one, Self.large])
        inspector.setExtraction(Self.selection)
        let store = await TestStoreActor(initialState: Self.state(selecting: [7])) { Archiver() }
        await store.send(.inspectors(UUID(1), .spaceKeyPressed))
        await store.receive(\.inspectors, timeout: .seconds(5)) {
            $0.inspectors[0].preview = Self.preview([Self.large])
        }
        #expect(await store.run { $0.state.inspectors[0].preview?.isAsking } == true)
        #expect(expander.starts.isEmpty)

        // No: nothing was extracted.
        await store.send(.inspectors(UUID(1), .previewClosed)) {
            $0.inspectors[0].preview = nil
        }
        #expect(expander.starts.isEmpty)

        // Yes, this time.
        await store.send(.inspectors(UUID(1), .quickLookTapped([7])))
        await store.receive(\.inspectors, timeout: .seconds(5)) {
            $0.inspectors[0].preview = Self.preview([Self.large])
        }
        await store.send(.inspectors(UUID(1), .previewAllowed)) {
            $0.inspectors[0].preview?.allowed = [7]
            $0.inspectors[0].preview?.expansion = UUID(1)
            $0.expansions = [Self.expansion(1, of: 7)]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        await finish(1, of: 7, in: store)
        await store.dismount()
    }

    @Test func `only folders: nothing opens`() async {
        inspector.setPreviewItems([Self.one])
        let store = await TestStoreActor(initialState: Self.state(selecting: [2])) { Archiver() }
        await store.send(.inspectors(UUID(1), .spaceKeyPressed))
        await store.receive(\.inspectors, timeout: .seconds(5))
        #expect(expander.starts.isEmpty)
        await store.dismount()
    }

    /// As over a Finder window: another file selected behind the open panel is the one shown.
    @Test func `the open panel follows the selection, and keeps what it has shown`() async {
        let store = await openPanel(on: [Self.one])
        expander.finish(Self.zip, with: .expanded(Self.file))
        let shown = [Int32(3): Inspector.PreviewFile(expansion: UUID(1), url: Self.file)]
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
            $0.inspectors[0].preview?.expansion = nil
            $0.inspectors[0].preview?.files = shown
        }
        await store.modify { $0.inspectors[0].selection = [5] }
        await store.receive(\.inspectors, timeout: .seconds(5)) {
            $0.inspectors[0].preview = Self.preview([Self.two]) {
                $0.files = shown
                $0.expansion = UUID(2)
            }
            $0.expansions = [Self.expansion(2, of: 5)]
        }
        #expect(await expander.waitForStart(of: Self.zip, count: 2))
        await finish(2, of: 5, in: store)
        await store.dismount()
    }
}
