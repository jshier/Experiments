import BytesTesting
import BytesTestSupport
import Clocks
import ComposableArchitecture
import ComposableArchitectureTestSupport
import Foundation
import NativeArchives
import Testing
import Unwrap

/// The inspector feature, and the app's routing of archives to it, against a scripted reader: no archives, no files.
/// Each test runs in milliseconds on threads of its own; the limit only catches a hang.
@Suite(
    .ownThreads(timeLimit: .seconds(5)),
    .transformEnvironment {
        $0.archiveExpander = ScriptedExpander()
        $0.archiveIdentifier = NamedArchiveIdentifier()
        $0.archiveInspector = ScriptedInspector()
        $0.continuousClock = ControlledClock()
        $0.uuid = .incrementing
        $0.workspace = MockWorkspace(revealsExpandedItems: false, openAction: .inspect)
    }
)
struct InspectorTests {
    @FeatureEnvironment(\.archiveExpander, as: ScriptedExpander.self) var expander
    @FeatureEnvironment(\.archiveInspector, as: ScriptedInspector.self) var inspector
    @FeatureEnvironment(\.continuousClock, as: ControlledClock.self) var clock

    static let zip = URL(filePath: "/archives/Photos.zip")
    static let rar1 = URL(filePath: "/archives/Set.part1.rar")
    static let rar2 = URL(filePath: "/archives/Set.part2.rar")

    // MARK: Routing

    @Test func `opening from the Finder inspects when the setting says so`() async {
        let store = await TestStoreActor(initialState: Archiver.State()) {
            Archiver()
        }
        await store.send(.archivesOpened([Self.zip])) {
            $0.inspectors = [Inspector.State.DebugSnapshot(id: UUID(1), archive: Self.zip)]
        }
        await store.send(.inspectors(UUID(1), .windowBecameVisible)) {
            $0.inspectors[0].isShown = true
        }
        #expect(await inspector.waitForRead(of: Self.zip))
        #expect(await store.run { $0.state.isIdle } == false)
        await store.dismount()
    }

    @Test func `of archives inspected together, each reads once its window is first seen`() async {
        let store = await TestStoreActor(initialState: Archiver.State()) {
            Archiver()
        }
        await store.send(.archivesOpened([Self.zip, Self.rar1])) {
            $0.inspectors = [
                Inspector.State.DebugSnapshot(id: UUID(1), archive: Self.zip),
                Inspector.State.DebugSnapshot(id: UUID(2), archive: Self.rar1),
            ]
        }
        // The tab in front reads; the one behind it doesn't, until it's shown.
        await store.send(.inspectors(UUID(1), .windowBecameVisible)) {
            $0.inspectors[0].isShown = true
        }
        #expect(await inspector.waitForRead(of: Self.zip))
        #expect(inspector.reads[Self.rar1] == nil)
        await store.send(.inspectors(UUID(2), .windowBecameVisible)) {
            $0.inspectors[1].isShown = true
        }
        #expect(await inspector.waitForRead(of: Self.rar1))
        // Shown again (its tab selected once more), neither starts over.
        await store.send(.inspectors(UUID(1), .windowBecameVisible))
        #expect(inspector.reads[Self.zip] == 1)
        await store.dismount()
    }

    @Test func `the launch window's choice wins over the setting, and closes it`() async {
        let store = await TestStoreActor(initialState: Archiver.State(isLaunchWindowVisible: true)) {
            Archiver()
        }
        #expect(await store.run { $0.state.isIdle } == false)
        await store.send(.archivesDropped([Self.zip], .expand)) {
            $0.isLaunchWindowVisible = false
            $0.expansions = [Expansion.State.DebugSnapshot(id: UUID(1), archive: Self.zip)]
        }
        #expect(await expander.waitForStart(of: Self.zip))
        #expect(expander.selections[Self.zip] == [nil])
        await store.send(.quitRequested) {
            $0.expansions[0].isCancelling = true
        }
        await store.receive(\.expansions, timeout: .seconds(1)) {
            $0.expansions = []
        }
        await store.dismount()
    }

    @Test func `an archive already inspected comes forward instead of opening twice`() async {
        let store = await TestStoreActor(initialState: Archiver.State()) {
            Archiver()
        }
        await store.send(.archivesOpened([Self.rar1])) {
            $0.inspectors = [Inspector.State.DebugSnapshot(id: UUID(1), archive: Self.rar1)]
        }
        await store.send(.inspectors(UUID(1), .windowBecameVisible)) {
            $0.inspectors[0].isShown = true
        }
        // Another volume of the same set is the same archive.
        await store.send(.archivesOpened([Self.rar2])) {
            $0.inspectorFocusRequest = FocusRequest(id: UUID(1), serial: 1)
        }
        await store.send(.archivesOpened([Self.rar1])) {
            $0.inspectorFocusRequest = FocusRequest(id: UUID(1), serial: 2)
        }
        #expect(await inspector.waitForRead(of: Self.rar1))
        #expect(inspector.reads[Self.rar1] == 1)
        await store.dismount()
    }

    @Test func `closing an inspector removes it and drops its document`() async {
        let store = await TestStoreActor(initialState: Archiver.State()) {
            Archiver()
        }
        await store.send(.archivesOpened([Self.zip])) {
            $0.inspectors = [Inspector.State.DebugSnapshot(id: UUID(1), archive: Self.zip)]
        }
        await store.send(.inspectors(UUID(1), .windowBecameVisible)) {
            $0.inspectors[0].isShown = true
        }
        #expect(await inspector.waitForRead(of: Self.zip))
        // The window's close posts an event the app handles in the same send.
        await store.send(.inspectors(UUID(1), .closeButtonTapped)) {
            $0.inspectors = []
        }
        #expect(inspector.closed == [UUID(1)])
        // Its read was cancelled as it dismounted.
        #expect(await inspector.waitForCancel(of: Self.zip))
        #expect(await store.run { $0.state.isIdle })
        await store.dismount()
    }

    // MARK: The inspector

    @Test func `reading, then extracting the selection through the app's expansions`() async {
        let selection = ExpansionSelection(entries: EntrySelection(["a/b/file.txt"], literal: true), strippedComponents: 2, itemCount: 1)
        inspector.setExtraction(selection)
        let store = await TestStoreActor(initialState: Archiver.State()) {
            Archiver()
        }
        await store.send(.archivesOpened([Self.zip])) {
            $0.inspectors = [Inspector.State.DebugSnapshot(id: UUID(1), archive: Self.zip)]
        }
        await store.send(.inspectors(UUID(1), .windowBecameVisible)) {
            $0.inspectors[0].isShown = true
        }
        #expect(await inspector.waitForRead(of: Self.zip))

        // Nothing extracts before the whole catalog is read.
        await store.send(.inspectors(UUID(1), .extractButtonTapped))
        inspector.finish(Self.zip, with: .read)
        await store.receive(\.inspectors, timeout: .seconds(1)) {
            $0.inspectors[0].phase = .read
        }
        await store.modify {
            $0.inspectors[0].selection = [7]
        }
        await store.send(.inspectors(UUID(1), .extractButtonTapped)) {
            $0.expansions = [Expansion.State.DebugSnapshot(id: UUID(2), archive: Self.zip, selection: selection)]
        }
        #expect(inspector.extractions == [[7]])
        #expect(await expander.waitForStart(of: Self.zip))
        #expect(expander.selections[Self.zip] == [selection])

        // A context menu's items, whatever's selected: another expansion beside the first (each has its selection).
        await store.send(.inspectors(UUID(1), .extractItemsTapped([9, 4]))) {
            $0.expansions.append(Expansion.State.DebugSnapshot(id: UUID(3), archive: Self.zip, selection: selection))
        }
        #expect(inspector.extractions == [[7], [9, 4]])
        #expect(await expander.waitForStart(of: Self.zip, count: 2))
        // Quitting cancels both; they end one at a time, in the order released.
        expander.holdCancelled()
        await store.send(.quitRequested) {
            $0.inspectors = []
            $0.expansions[0].isCancelling = true
            $0.expansions[1].isCancelling = true
        }
        expander.releaseCancelled(UUID(2))
        await store.receive(\.expansions, timeout: .seconds(1)) {
            $0.expansions.removeFirst()
        }
        expander.releaseCancelled(UUID(3))
        await store.receive(\.expansions, timeout: .seconds(1)) {
            $0.expansions = []
        }
        await store.dismount()
    }

    @Test func `a password is asked for in the window, and reading starts again with it`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        #expect(await inspector.waitForRead(of: Self.zip))
        inspector.finish(Self.zip, with: .needsCredential(CredentialRequest(kind: .password)))
        await store.receive(\.readingFinished, timeout: .seconds(1)) {
            $0.credentialRequest = CredentialRequest(kind: .password)
        }
        await store.modify {
            $0.credentialText = "secret"
            $0.zoom = 3
            $0.selection = [4]
        }
        // The tree starts over, so what was shown and chosen in the last one goes.
        await store.send(.credentialSubmitButtonTapped) {
            $0.credentialRequest = nil
            $0.credentialText = ""
            $0.credentials = ArchiveCredentials(values: [.password: "secret"])
            $0.attempt = 1
            $0.zoom = nil
            $0.fitGeneration = 1
            $0.selection = []
        }
        #expect(await inspector.waitForRead(of: Self.zip, count: 2))
        #expect(inspector.credentials[Self.zip] == [ArchiveCredentials(), ArchiveCredentials(values: [.password: "secret"])])
        await store.dismount()
    }

    @Test func `double-clicking a folder zooms; zooming and coloring reach the document`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.modify {
            $0.selection = [3]
        }
        await store.send(.itemDoubleClicked(5, isFolder: true)) {
            $0.zoom = 5
            $0.fitGeneration = 1
            $0.selection = []
        }
        await store.modify {
            $0.colorBy = .compression
        }
        // Asked again for the focus it has: it fits again (the map may have been moved away from it).
        await store.send(.breadcrumbTapped(5)) {
            $0.fitGeneration = 2
        }
        await store.send(.enclosingFolderButtonTapped) {
            $0.zoom = nil
            $0.fitGeneration = 3
        }
        #expect(inspector.views == [
            ScriptedInspector.View(zoom: 5, colorBy: .type),
            ScriptedInspector.View(zoom: 5, colorBy: .compression),
            ScriptedInspector.View(zoom: nil, colorBy: .compression),
        ])
        await store.dismount()
    }

    /// Zooming on the map itself (a scroll, pinch, or pan) settles on a focus folder: the breadcrumb and legend follow it,
    /// but nothing is fitted and the selection stays.
    @Test func `the folder the map settles on is the focus, without a fit`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.modify {
            $0.selection = [3]
            $0.isMapMagnified = true
        }
        await store.send(.focusChanged(5)) {
            $0.zoom = 5
        }
        await store.send(.focusChanged(nil)) {
            $0.zoom = nil
        }
        #expect(inspector.views == [ScriptedInspector.View(zoom: 5, colorBy: .type), ScriptedInspector.View(zoom: nil, colorBy: .type)])
        await store.dismount()
    }

    /// Select All, a ⇧-click's run, and a “smaller items” rectangle select what the document says the run holds
    /// (items too small to draw included).
    @Test func `runs of items are selected as the document resolves them`() async {
        let everything = SiblingRun(folder: 2)
        let range = SiblingRun(folder: 2, first: 5, last: 8)
        let small = SiblingRun(folder: 6, first: 10, last: 12)
        inspector.setNodes([3, 5, 7, 8, 9], for: everything)
        inspector.setNodes([5, 7, 8], for: range)
        inspector.setNodes([10, 11, 12], for: small)
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }

        // (The scripted document answers at once, so each run is selected within the send.)
        await store.send(.selectAllChosen(folder: 2)) {
            $0.selection = [3, 5, 7, 8, 9]
        }
        // A ⇧-click adds its run to what's selected.
        await store.modify {
            $0.selection = [3]
        }
        await store.send(.shiftClicked(range)) {
            $0.selection = [3, 5, 7, 8]
        }
        // Small items: the run is the selection, wherever the map is (a double-click zooms to them, on the map).
        await store.send(.smallItemsClicked(small)) {
            $0.selection = [10, 11, 12]
        }
        #expect(inspector.runsAsked == [everything, range, small])
        await store.dismount()
    }

    @Test func `Show in Outline shows the item's folder with it selected`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.send(.showInOutlineTapped(14, folder: 6)) {
            $0.zoom = 6
            $0.fitGeneration = 1
            $0.selection = [14]
            $0.isOutlineVisible = true
        }
        await store.dismount()
    }

    /// The outline's Show on Map and the map's Zoom In both show a folder on its own, fitted, the selection cleared.
    @Test func `Show on Map and Zoom In show the folder`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.modify {
            $0.selection = [3]
        }
        await store.send(.showOnMapTapped(6)) {
            $0.zoom = 6
            $0.fitGeneration = 1
            $0.selection = []
        }
        await store.send(.zoomInTapped(9)) {
            $0.zoom = 9
            $0.fitGeneration = 2
        }
        #expect(inspector.views == [ScriptedInspector.View(zoom: 6, colorBy: .type), ScriptedInspector.View(zoom: 9, colorBy: .type)])
        await store.dismount()
    }

    // MARK: Selecting on the map

    /// A click selects the item alone; ⌘ toggles it in or out of the selection; ⇧ adds it.
    @Test func `clicks select by their modifiers`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.send(.itemClicked(3, [])) {
            $0.selection = [3]
        }
        await store.send(.itemClicked(5, .command)) {
            $0.selection = [3, 5]
        }
        await store.send(.itemClicked(3, .command)) {
            $0.selection = [5]
        }
        await store.send(.itemClicked(7, .shift)) {
            $0.selection = [5, 7]
        }
        // ⇧ on what's selected keeps it.
        await store.send(.itemClicked(7, .shift))
        await store.send(.itemClicked(9, [])) {
            $0.selection = [9]
        }
        await store.dismount()
    }

    /// The background clears the selection unless ⌘ or ⇧ is held; Escape clears it; an arrow key selects the item it
    /// moved to.
    @Test func `the background, Escape, and arrow keys`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.modify {
            $0.selection = [3, 5]
        }
        await store.send(.mapBackgroundClicked(.command))
        await store.send(.mapBackgroundClicked(.shift))
        await store.send(.mapBackgroundClicked([])) {
            $0.selection = []
        }
        await store.send(.arrowKeyPressed(selecting: 8)) {
            $0.selection = [8]
        }
        await store.send(.escapeKeyPressed) {
            $0.selection = []
        }
        await store.dismount()
    }

    /// A drag's rectangle selects what it touches, or (⌘ or ⇧) adds it.
    @Test func `a marquee selects or adds what it touches`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.modify {
            $0.selection = [1]
        }
        await store.send(.marqueeDragged([3, 4], [])) {
            $0.selection = [3, 4]
        }
        await store.send(.marqueeDragged([4, 6], .command)) {
            $0.selection = [3, 4, 6]
        }
        await store.send(.marqueeDragged([8], .shift)) {
            $0.selection = [3, 4, 6, 8]
        }
        await store.dismount()
    }

    // MARK: Legend, outline, find

    /// A legend entry shows only its kind; the same entry again shows them all; another switches to it.
    @Test func `legend entries isolate their kind`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.send(.legendEntryTapped(2)) {
            $0.isolatedFill = 2
        }
        await store.send(.legendEntryTapped(4)) {
            $0.isolatedFill = 4
        }
        await store.send(.legendEntryTapped(4)) {
            $0.isolatedFill = nil
        }
        await store.dismount()
    }

    /// The document lists the outline only while it's shown, and opens and closes its folders as asked.
    @Test func `the outline's visibility and folders reach the document`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.modify {
            $0.isOutlineVisible = true
        }
        await store.send(.folderDisclosureToggled(4, isExpanded: true, root: 0))
        await store.send(.folderDisclosureToggled(4, isExpanded: false, root: 2))
        await store.modify {
            $0.isOutlineVisible = false
        }
        #expect(inspector.outlineWanted == [true, false])
        #expect(inspector.disclosures == [
            ScriptedInspector.Disclosure(folder: 4, isExpanded: true, root: 0),
            ScriptedInspector.Disclosure(folder: 4, isExpanded: false, root: 2),
        ])
        await store.dismount()
    }

    /// ⌘F asks for the search field each time (the view gives it the keyboard).
    @Test func `find asks for the search field every time`() async {
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.send(.findShortcutPressed) {
            $0.searchFocusRequest = 1
        }
        await store.send(.findShortcutPressed) {
            $0.searchFocusRequest = 2
        }
        await store.dismount()
    }

    // MARK: Search

    @Test func `a search waits for typing to pause, then zooms to its matches; clearing goes back`() async {
        inspector.setSearch(SearchSummary(query: "lib", matches: 3, folder: 5), for: "lib")
        inspector.setSearch(SearchSummary(query: "libz", matches: 1, folder: 8), for: "libz")
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.modify {
            $0.zoom = 2
            $0.selection = [3]
        }
        await store.modify {
            $0.searchText = "li"
        }
        // Typing on before the pause: the first query is never searched.
        await clock.waitForSleep(endingIn: Inspector.searchDelay)
        clock.advance(by: .milliseconds(100))
        await store.modify {
            $0.searchText = " lib "
        }
        await clock.waitForSleep(endingIn: Inspector.searchDelay)
        clock.advance(by: Inspector.searchDelay)
        await store.receive(\.searchFinished, timeout: .seconds(1)) {
            $0.searchZoom = Inspector.SearchZoom(before: 2, shown: 5)
            $0.zoom = 5
            $0.fitGeneration = 1
            $0.selection = []
        }
        // Refined: the zoom it started from is still the first search's.
        await store.modify {
            $0.searchText = "libz"
        }
        await clock.waitForSleep(endingIn: Inspector.searchDelay)
        clock.advance(by: Inspector.searchDelay)
        await store.receive(\.searchFinished, timeout: .seconds(1)) {
            $0.searchZoom = Inspector.SearchZoom(before: 2, shown: 8)
            $0.zoom = 8
            $0.fitGeneration = 2
        }
        // Return selects every match.
        inspector.setMatches([9, 10])
        await store.send(.searchSubmitted) {
            $0.selection = [9, 10]
        }
        // Cleared: back where it started, the selection kept; the document's search dropped.
        await store.modify {
            $0.searchText = ""
        }
        await store.receive(\.searchCleared, timeout: .seconds(1)) {
            $0.searchZoom = nil
            $0.zoom = 2
            $0.fitGeneration = 3
        }
        #expect(inspector.searches == ["lib", "libz", ""])
        await store.dismount()
    }

    @Test func `clearing a search keeps a zoom the person chose meanwhile`() async {
        inspector.setSearch(SearchSummary(query: "a", matches: 2, folder: 5), for: "a")
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.modify {
            $0.searchText = "a"
        }
        await clock.waitForSleep(endingIn: Inspector.searchDelay)
        clock.advance(by: Inspector.searchDelay)
        await store.receive(\.searchFinished, timeout: .seconds(1)) {
            $0.searchZoom = Inspector.SearchZoom(before: nil, shown: 5)
            $0.zoom = 5
            $0.fitGeneration = 1
        }
        await store.send(.breadcrumbTapped(7)) {
            $0.zoom = 7
            $0.fitGeneration = 2
        }
        await store.modify {
            $0.searchText = ""
        }
        await store.receive(\.searchCleared, timeout: .seconds(1)) {
            $0.searchZoom = nil
        }
        await store.dismount()
    }

    @Test func `a search with no matches leaves the zoom`() async {
        inspector.setSearch(SearchSummary(query: "none", matches: 0, folder: nil), for: "none")
        let store = await TestStoreActor(initialState: Inspector.State(id: UUID(1), archive: Self.zip, isShown: true)) {
            Inspector()
        }
        await store.modify {
            $0.zoom = 4
            $0.searchText = "none"
        }
        await clock.waitForSleep(endingIn: Inspector.searchDelay)
        clock.advance(by: Inspector.searchDelay)
        await store.receive(\.searchFinished, timeout: .seconds(1)) {
            $0.searchZoom = Inspector.SearchZoom(before: 4, shown: 4)
        }
        await store.dismount()
    }
}

/// A reader whose reads end when the test says, recording what the feature asks of it.
final class ScriptedInspector: ArchiveInspector {
    struct View: Equatable {
        var zoom: Int32?
        var colorBy: Inspector.ColorBy
    }

    private struct Script {
        var reads: [URL: Int] = [:]
        var cancelled: [URL] = []
        var credentials: [URL: [ArchiveCredentials]] = [:]
        var outcomes: [URL: AsyncStream<InspectionOutcome>.Continuation] = [:]
        var views: [View] = []
        var extraction: ExpansionSelection?
        var previewItems: [Int32: PreviewItem] = [:]
        var staging: StagedSelection?
        var extractions: [[Int32]] = []
        var closed: [UUID] = []
        var runs: [SiblingRun: [Int32]] = [:]
        var runsAsked: [SiblingRun] = []
        var summaries: [String: SearchSummary] = [:]
        var searches: [String] = []
        var matches: [Int32] = []
        var outlineWanted: [Bool] = []
        var disclosures: [Disclosure] = []
    }

    struct Disclosure: Equatable {
        var folder: Int32
        var isExpanded: Bool
        var root: Int32
    }

    /// Each change to whether the document lists its outline, in order.
    var outlineWanted: [Bool] { script.read { $0.outlineWanted } }
    /// Each folder opened or closed in the outline, in order.
    var disclosures: [Disclosure] { script.read { $0.disclosures } }

    func setWantsOutline(of id: UUID, _ wantsOutline: Bool) {
        script.update { $0.outlineWanted.append(wantsOutline) }
    }

    func setExpanded(of id: UUID, folder: Int32, isExpanded: Bool, root: Int32) {
        script.update { $0.disclosures.append(Disclosure(folder: folder, isExpanded: isExpanded, root: root)) }
    }

    var searches: [String] { script.read { $0.searches } }

    func setSearch(_ summary: SearchSummary, for query: String) {
        script.update { $0.summaries[query] = summary }
    }

    func setMatches(_ nodes: [Int32]) {
        script.update { $0.matches = nodes }
    }

    func search(of id: UUID, for query: String) async -> SearchSummary? {
        script.update {
            $0.searches.append(query)
            return $0.summaries[query]
        }
    }

    func matches(of id: UUID) async -> [Int32] {
        script.update { $0.matches }
    }

    private let script = Watched(Script())

    var reads: [URL: Int] { script.read { $0.reads } }
    var credentials: [URL: [ArchiveCredentials]] { script.read { $0.credentials } }
    var views: [View] { script.read { $0.views } }
    var extractions: [[Int32]] { script.read { $0.extractions } }
    var runsAsked: [SiblingRun] { script.update { $0.runsAsked } }

    func setNodes(_ nodes: [Int32], for run: SiblingRun) {
        script.update { $0.runs[run] = nodes }
    }

    func nodes(of id: UUID, in run: SiblingRun) async -> [Int32] {
        script.update {
            $0.runsAsked.append(run)
            return $0.runs[run] ?? []
        }
    }

    var closed: [UUID] { script.read { $0.closed } }

    func read(_ archive: URL, id: UUID, credentials: ArchiveCredentials) async -> InspectionOutcome {
        let (outcomes, continuation) = AsyncStream<InspectionOutcome>.makeStream()
        script.update {
            $0.reads[archive, default: 0] += 1
            $0.credentials[archive, default: []].append(credentials)
            $0.outcomes[archive] = continuation
        }
        for await outcome in outcomes {
            return outcome
        }
        script.update { $0.cancelled.append(archive) }
        return .cancelled
    }

    func setView(of id: UUID, zoom: Int32?, colorBy: Inspector.ColorBy) {
        script.update { $0.views.append(View(zoom: zoom, colorBy: colorBy)) }
    }

    func extraction(of id: UUID, nodes: [Int32]) async -> ExpansionSelection? {
        script.update {
            $0.extractions.append(nodes)
            return $0.extraction
        }
    }

    func previewItems(of id: UUID, nodes: [Int32]) async -> [PreviewItem] {
        script.read { script in nodes.sorted().compactMap { script.previewItems[$0] } }
    }

    func staging(of id: UUID, nodes: [Int32]) async -> StagedSelection? {
        script.read { $0.staging }
    }

    /// The files there are to preview; any other node is a folder.
    func setPreviewItems(_ items: [PreviewItem]) {
        script.update { $0.previewItems = Dictionary(uniqueKeysWithValues: items.map { ($0.node, $0) }) }
    }

    func setStaging(_ staging: StagedSelection?) {
        script.update { $0.staging = staging }
    }

    func close(_ id: UUID) {
        script.update { $0.closed.append(id) }
    }

    func setExtraction(_ selection: ExpansionSelection?) {
        script.update { $0.extraction = selection }
    }

    func finish(_ archive: URL, with outcome: InspectionOutcome) {
        script.update { $0.outcomes[archive] }?.yield(outcome)
    }

    /// Returns once `archive` has been read `count` times: the store's task reaches the reader on its own schedule. A
    /// read that never comes is caught by the suite's time limit.
    func waitForRead(of archive: URL, count: Int = 1) async -> Bool {
        await wait { $0.reads[archive, default: 0] >= count }
    }

    func waitForCancel(of archive: URL) async -> Bool {
        await wait { $0.cancelled.contains(archive) }
    }

    private func wait(_ condition: @escaping @Sendable (Script) -> Bool) async -> Bool {
        await script.until(condition)
        return true
    }
}
