import BytesTesting
import BytesTestSupport
import ComposableArchitecture
import ComposableArchitectureTestSupport
import Foundation
import Testing
import Unwrap

/// Opening while the disk is asked which archives are the same: the answers come later than the requests, and the state
/// they find may have changed; and a disk that never answers holds up only what's on it.
@Suite(
    .ownThreads(timeLimit: .seconds(5)),
    .transformEnvironment {
        $0.archiveExpander = ScriptedExpander()
        $0.archiveIdentifier = HeldArchiveIdentifier()
        $0.archiveInspector = ScriptedInspector()
        $0.continuousClock = ControlledClock()
        $0.uuid = .incrementing
        $0.workspace = MockWorkspace(revealsExpandedItems: false)
    }
)
struct OpenRequestTests {
    @FeatureEnvironment(\.archiveExpander, as: ScriptedExpander.self) var expander
    @FeatureEnvironment(\.continuousClock, as: ControlledClock.self) var clock
    @FeatureEnvironment(\.archiveIdentifier, as: HeldArchiveIdentifier.self) var identifier

    static let first = URL(filePath: "/archives/Set.part1.rar")
    static let second = URL(filePath: "/archives/Set.part2.rar")
    static let zip = URL(filePath: "/archives/Photos.zip")

    /// A set opened twice before either request is answered: one row, and the rows in the order asked for.
    @Test func `opened twice at once, an archive gets one row`() async {
        let store = await TestStoreActor(initialState: Archiver.State()) {
            Archiver()
        }
        await store.send(.archivesOpened([Self.first])) {
            $0.openRequests = [OpenRequest(id: 1, archives: [Self.first], action: .expand)]
        }
        // Launched to open it, the app isn't done.
        #expect(await store.run { $0.state.isIdle } == false)
        await store.send(.archivesOpened([Self.second, Self.zip])) {
            $0.openRequests.append(OpenRequest(id: 2, archives: [Self.second, Self.zip], action: .expand))
        }
        identifier.release()
        #expect(await expander.waitForStart(of: Self.zip))
        await store.expect {
            $0.openRequests = []
            $0.expansions = [
                Expansion.State.DebugSnapshot(id: UUID(1), archive: Self.first),
                Expansion.State.DebugSnapshot(id: UUID(2), archive: Self.zip),
            ]
        }
        // Each asked about once.
        #expect(identifier.asked == [[Self.first], [Self.second, Self.zip]])
        #expect(expander.starts == [Self.first: 1, Self.zip: 1])
        for archive in [Self.first, Self.zip] {
            expander.finish(archive, with: .cancelled)
            await store.receive(\.expansions, timeout: .seconds(5)) {
                $0.expansions.removeFirst()
            }
        }
        await store.dismount()
    }

    /// The same for the inspector: one window, which the second request brings forward.
    @Test func `inspected twice at once, an archive gets one window`() async {
        let store = await TestStoreActor(initialState: Archiver.State()) {
            Archiver()
        }
        await store.send(.serviceInvoked([Self.first], .inspect)) {
            $0.openRequests = [OpenRequest(id: 1, archives: [Self.first], action: .inspect)]
        }
        await store.send(.serviceInvoked([Self.second], .inspect)) {
            $0.openRequests.append(OpenRequest(id: 2, archives: [Self.second], action: .inspect))
        }
        // Its row says when both were answered: requests are answered in order.
        await store.send(.serviceInvoked([Self.zip], .expand)) {
            $0.openRequests.append(OpenRequest(id: 3, archives: [Self.zip], action: .expand))
        }
        identifier.release()
        #expect(await expander.waitForStart(of: Self.zip))
        await store.expect {
            $0.openRequests = []
            $0.inspectors = [Inspector.State.DebugSnapshot(id: UUID(1), archive: Self.first)]
            $0.inspectorFocusRequest = FocusRequest(id: UUID(1), serial: 1)
            $0.expansions = [Expansion.State.DebugSnapshot(id: UUID(2), archive: Self.zip)]
        }
        expander.finish(Self.zip, with: .cancelled)
        await store.receive(\.expansions, timeout: .seconds(5)) {
            $0.expansions = []
        }
        await store.dismount()
    }

    /// An archive on a server that has stopped answering, opened when it still did: another opens without asking about it.
    @Test func `an open archive isn't asked about again`() async {
        let store = await TestStoreActor(initialState: Archiver.State()) {
            Archiver()
        }
        identifier.release(Self.first)
        await store.send(.archivesOpened([Self.first])) {
            $0.expansions = [Expansion.State.DebugSnapshot(id: UUID(1), archive: Self.first)]
        }
        // Another volume of the same set is still it.
        identifier.release(Self.second, Self.zip)
        await store.send(.archivesOpened([Self.second, Self.zip])) {
            $0.expansions.append(Expansion.State.DebugSnapshot(id: UUID(2), archive: Self.zip))
        }
        #expect(identifier.asked == [[Self.first], [Self.second, Self.zip]])
        await end(store, expanding: [Self.first, Self.zip])
    }

    /// A request on a server that doesn't answer: the next waits its turn for a moment, then opens. The first, answered at
    /// last, is still told apart from what's open.
    @Test func `a request that waits lets the next go ahead`() async {
        let store = await TestStoreActor(initialState: Archiver.State()) {
            Archiver()
        }
        let waiting = OpenRequest(id: 1, archives: [Self.first], action: .expand)
        let asking = await store.send(.archivesOpened([Self.first])) {
            $0.openRequests = [waiting]
        }
        identifier.release(Self.second, Self.zip)
        var next = OpenRequest(id: 2, archives: [Self.zip, Self.second], action: .expand)
        next.identities = [Self.zip: NamedArchiveIdentifier.identity(Self.zip), Self.second: NamedArchiveIdentifier.identity(Self.second)]
        await store.send(.archivesOpened([Self.zip, Self.second])) { [next] in
            $0.openRequests.append(next)
        }
        await clock.waitForSleep(endingIn: Archiver.turnDelay)
        clock.advance(by: Archiver.turnDelay)
        #expect(await expander.waitForStart(of: Self.second))
        await store.expect {
            $0.openRequests = [waiting]
            $0.expansions = [
                Expansion.State.DebugSnapshot(id: UUID(1), archive: Self.zip),
                Expansion.State.DebugSnapshot(id: UUID(2), archive: Self.second),
            ]
        }
        // Its set is open by now: no second row.
        identifier.release(Self.first)
        await asking?.value
        await store.expect {
            $0.openRequests = []
        }
        await end(store, expanding: [Self.zip, Self.second])
        #expect(expander.starts == [Self.zip: 1, Self.second: 1])
    }

    /// Ends each expansion, and the store.
    private func end(_ store: TestStoreActor<Archiver>, expanding archives: [URL]) async {
        for archive in archives {
            #expect(await expander.waitForStart(of: archive))
            expander.finish(archive, with: .cancelled)
            await store.receive(\.expansions, timeout: .seconds(5)) {
                $0.expansions.removeFirst()
            }
        }
        await store.dismount()
    }

    /// Quitting before a request is answered: nothing starts, whenever the answer comes.
    @Test func `quitting drops what isn't open yet`() async {
        let store = await TestStoreActor(initialState: Archiver.State()) {
            Archiver()
        }
        await store.send(.archivesOpened([Self.first])) {
            $0.openRequests = [OpenRequest(id: 1, archives: [Self.first], action: .expand)]
        }
        await store.send(.quitRequested) {
            $0.openRequests = []
        }
        identifier.release()
        await store.dismount()
        #expect(expander.starts.isEmpty)
    }
}

/// The disk's answer: which paths are one archive.
@Suite struct LiveArchiveIdentifierTests {
    @Test func `one file by two paths, and a set's volumes, are one archive`() async throws {
        let directory = try TemporaryDirectory(prefix: "UnwrapTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let folder = directory.url.appending(path: "Folder"), link = directory.url.appending(path: "Link")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let zip = folder.appending(path: "Photos.zip"), linked = link.appending(path: "Photos.zip")
        let part = folder.appending(path: "Set.part1.rar"), later = link.appending(path: "Set.part2.rar")
        let other = directory.url.appending(path: "Photos.zip")
        for file in [zip, part, folder.appending(path: "Set.part2.rar"), other] { try Data("x".utf8).write(to: file) }

        let identities = await LiveArchiveIdentifier().identities(of: [zip, linked, part, later, other, zip])
        #expect(identities.count == 5)
        #expect(identities[zip] != nil && identities[zip] == identities[linked])
        #expect(identities[part] != nil && identities[part] == identities[later])
        #expect(Set(identities.values).count == 3)
    }
}

/// Tells archives apart by their names alone, at once: enough for paths to nothing. A RAR volume is its set's
/// (`NAME.partN.rar`; `NAME.r00` is `NAME.rar`'s).
struct NamedArchiveIdentifier: ArchiveIdentifier {
    func identities(of archives: [URL]) async -> [URL: String] {
        Dictionary(archives.map { ($0, Self.identity($0)) }) { first, _ in first }
    }

    static func identity(_ archive: URL) -> String {
        archive.path(percentEncoded: false).lowercased()
            .replacing(#/\.part\d+\.rar$/#, with: ".part#.rar")
            .replacing(#/\.r\d\d$/#, with: ".rar")
    }
}

/// ``NamedArchiveIdentifier``'s answers, each held until the test releases every archive it's about, as disks hold them.
final class HeldArchiveIdentifier: ArchiveIdentifier {
    private struct Script {
        var asked: [[URL]] = []
        var isReleased = false
        var released: Set<URL> = []
    }

    private let script = Watched(Script())

    /// What each call was asked about, in order.
    var asked: [[URL]] { script.read { $0.asked } }

    func release() {
        script.update { $0.isReleased = true }
    }

    func release(_ archives: URL...) {
        script.update { $0.released.formUnion(archives) }
    }

    func identities(of archives: [URL]) async -> [URL: String] {
        script.update { $0.asked.append(archives) }
        await script.until { $0.isReleased || $0.released.isSuperset(of: archives) }
        return await NamedArchiveIdentifier().identities(of: archives)
    }
}
