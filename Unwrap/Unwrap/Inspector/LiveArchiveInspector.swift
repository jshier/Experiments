public import BytesAsync
import Foundation
import NativeArchives
import os
import Synchronization
import System

/// Reads archives' catalogs into ``InspectorDocument``s: the walk on one task, and on the document's queue the feed's
/// batches taken into it every ``InspectorDocument/publishInterval`` (pulled, never pushed per entry).
///
/// The calls that read archives or the tree are `@concurrent`: a feature's task runs on the main actor, and opening an
/// archive can derive a key (7z's 2^19 SHA-256 rounds) or check a signature (`.xip`), and a selection walks a subtree.
public final class LiveArchiveInspector: ArchiveInspector {
    public static let shared = LiveArchiveInspector()

    private struct Registry {
        var documents: [UUID: InspectorDocument] = [:]
        /// Windows closed: a read that starts after its window closed makes no document (it would never be dropped).
        var closed: Set<UUID> = []
    }

    private let registry = Mutex(Registry())
    /// Reads that walk the archive's stream to list it (the Apple formats, tar, StuffIt: an Xcode archive takes every
    /// core for about 2 s) go one at a time: an archive opened while another is read doesn't slow it. Those whose
    /// entries opening read (ZIP, 7z, RAR, LHA, cabinets, one compressed file: ``Archive/knownEntryCount``) list them at once.
    private static let walks = AsyncLimiter(1)
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.jonshier.Unwrap", category: "inspection")

    /// The machine archives are read on: each format takes from it the decoders and memory it can use.
    private let resources: SystemResources

    public init(resources: SystemResources = .current) {
        self.resources = resources
    }

    /// What document `id`'s window says is wrong with its archive, for tests.
    @MainActor public func problem(of id: UUID) -> String? {
        existingDocument(id)?.model.problem
    }

    /// Whether document `id`'s archive has been opened, or failed to open, for tests.
    @MainActor public func hasAnswered(_ id: UUID) -> Bool {
        existingDocument(id)?.model.hasAnswered ?? false
    }

    /// The node at `path` in document `id` (an archive path as stored), for tests choosing what to extract.
    public func node(in id: UUID, at path: String) -> Int32? {
        existingDocument(id)?.node(at: path)
    }

    /// Document `id`'s outline with `expanded` open (and the path to `zoom`), for tests of what the outline lists.
    public func outline(of id: UUID, expanding expanded: Set<Int32> = [], zoom: Int32? = nil) async -> [OutlineRow] {
        await existingDocument(id)?.outline(expanding: expanded, zoom: zoom) ?? []
    }

    public func search(of id: UUID, for query: String) async -> SearchSummary? {
        await existingDocument(id)?.search(query)
    }

    public func matches(of id: UUID) async -> [Int32] {
        await existingDocument(id)?.coveringMatches() ?? []
    }

    /// The document `id` (made if it's new): its window's views draw its model. `nil` once its window closed.
    func document(for id: UUID) -> InspectorDocument? {
        registry.withLock { registry in
            guard !registry.closed.contains(id) else { return nil }
            if let document = registry.documents[id] { return document }
            let document = InspectorDocument()
            registry.documents[id] = document
            return document
        }
    }

    private func existingDocument(_ id: UUID) -> InspectorDocument? {
        registry.withLock { $0.documents[id] }
    }

    @concurrent
    public func read(_ archive: URL, id: UUID, credentials: ArchiveCredentials) async -> InspectionOutcome {
        let started = ContinuousClock.now
        guard let document = document(for: id) else { return .cancelled }
        await document.reset()
        let path = FilePath(archive.path(percentEncoded: false))
        let opened: Archive
        do throws(ArchiveError) {
            opened = try await Archive.open(at: path, credentials: credentials)
        } catch {
            await MainActor.run { document.model.hasAnswered = true }
            if case let .credential(request) = error { return .needsCredential(request) }
            Self.log.error("Inspecting \(archive.lastPathComponent, privacy: .public) failed: \(error.message, privacy: .public)")
            return .failed(error.message)
        }
        defer { opened.close() }
        // For previews, once every entry is known (some formats list them only as they're read).
        defer { document.setDecodingGroups(opened.decodingGroups) }
        // Said beside the entries: a set's missing volume, a header that hides what follows it.
        let problem = opened.problems.first?.error.message
        await MainActor.run {
            document.model.problem = problem
            document.model.hasAnswered = true
        }
        let walks = opened.knownEntryCount == nil
        // Not cancellable: a window closed meanwhile waits for the read ahead (its read then ends at once).
        if walks { await Self.walks.acquire() }
        defer { if walks { Self.walks.release() } }
        let feed = CatalogFeed()
        var options = ContentOptions(resources: resources)
        options.feed = feed

        // The walk in this task; beside it, the document's timer taking its batches until it ends.
        let pump = document.pump(feed)
        let outcome: InspectionOutcome
        do throws(ArchiveError) {
            _ = try await opened.catalog(options: options)
            outcome = .read
        } catch {
            if Task.isCancelled {
                outcome = .cancelled
            } else if case let .credential(request) = error {
                outcome = .needsCredential(request)
            } else {
                outcome = .failed(error.message)
            }
        }
        // What the walk published last, and the end.
        await document.finish(feed, pump: pump, isComplete: outcome == .read)
        switch outcome {
        case let .failed(message):
            Self.log.error("Inspecting \(archive.lastPathComponent, privacy: .public) failed: \(message, privacy: .public)")
        case .read:
            let seconds = started.duration(to: .now) / .seconds(1)
            Self.log.info("\(archive.lastPathComponent, privacy: .public): inspected in \(seconds, format: .fixed(precision: 2), privacy: .public) s, \(feed.entryCount, privacy: .public) entries")
        case .cancelled, .needsCredential:
            break
        }
        return outcome
    }

    @concurrent
    public func extraction(of id: UUID, nodes: [Int32]) async -> ExpansionSelection? {
        existingDocument(id)?.extraction(of: nodes)
    }

    @concurrent
    public func previewItems(of id: UUID, nodes: [Int32]) async -> [PreviewItem] {
        existingDocument(id)?.previewItems(of: nodes) ?? []
    }

    @concurrent
    public func staging(of id: UUID, nodes: [Int32]) async -> StagedSelection? {
        existingDocument(id)?.staging(of: nodes)
    }

    @concurrent
    public func nodes(of id: UUID, in run: SiblingRun) async -> [Int32] {
        existingDocument(id)?.nodes(in: run) ?? []
    }

    /// `node`'s place on the map at zoom 1 in a view of `size` (what a zoom to fit it aims at): the map pane asks its
    /// document directly; this is the same answer for tests.
    @concurrent
    public func worldRect(of id: UUID, node: Int32, in size: CGSize) async -> CGRect? {
        guard let document = existingDocument(id) else { return nil }
        document.setSize(size)
        return await document.worldRect(of: node)
    }

    public func setView(of id: UUID, zoom: Int32?, colorBy: Inspector.ColorBy) {
        existingDocument(id)?.setView(zoom: zoom, colorBy: colorBy)
    }

    public func setWantsOutline(of id: UUID, _ wantsOutline: Bool) {
        existingDocument(id)?.setWantsOutline(wantsOutline)
    }

    public func setExpanded(of id: UUID, folder: Int32, isExpanded: Bool, root: Int32) {
        existingDocument(id)?.setExpanded(folder, isExpanded, root: root)
    }

    public func close(_ id: UUID) {
        registry.withLock { registry in
            registry.documents[id] = nil
            registry.closed.insert(id)
        }
    }
}
