import Bytes
import Disk
import Foundation
import NativeAEA

/// What NativeAEA's archive readers share (`.aea`, `.aar`, `.xip`, tar and cpio): ``AppleReading``'s reader.
protocol AppleArchiveFormat: Sendable {
    @concurrent func extract(into destination: Destination, options: AEAExtractionOptions) async throws(AEAError) -> AEAStatistics
    @concurrent func forEachEntry(options: AEAReadOptions, _ body: @escaping (AAEntry) -> Void) async throws(AEAError) -> AEAStatistics
    @concurrent func verify(options: AEAReadOptions) async throws(AEAError) -> AEAStatistics
    func close()
    /// Entries a walk went past, for what's wrong with them (a tar's sparse files).
    var damagedEntries: [DamagedEntry] { get }
    /// A walk giving each entry's header to `decide`, and the entries it reads to the bodies.
    func readContents(
        options: AEAReadOptions, selecting decide: (_ entry: StreamEntryHeader, _ names: RawSpan) -> EntryDecision,
        range: Range<Int>?, verifies: Bool, begin: (StreamEntryHeader) -> ContentFlow, piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool
    /// The entries at `locations` (a walk's), read without walking where the format allows.
    func readContents(
        at locations: some Collection<StreamEntryLocation>, options: AEAReadOptions, range: Range<Int>?, verifies: Bool,
        begin: (StreamEntryLocation) -> ContentFlow, piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool
}

extension AppleArchiveFormat {
    var damagedEntries: [DamagedEntry] { [] }
}

extension ArchiveFailure {
    init(_ damaged: DamagedEntry) { self.init(path: damaged.path, error: ArchiveError(opening: damaged.error)) }
}

extension AEAArchive: AppleArchiveFormat {}
extension AppleArchiveFile: AppleArchiveFormat {}
extension XIPArchive: AppleArchiveFormat {}
extension StreamArchive: AppleArchiveFormat {}
extension DebianPackage: AppleArchiveFormat {}

extension ArchiveFormat {
    /// What `stream` holds.
    init(of stream: StreamArchive) {
        self = switch stream.kind {
        case .tar: .tar
        case .cpio: stream.isRPM ? .rpm : .cpio
        case .ar: .ar
        }
    }
}

/// The Apple formats, tar, cpio, `ar`, and Linux packages behind ``ArchiveReading``: NativeAEA's readers, their statistics as the summary.
struct AppleReading<Format: AppleArchiveFormat>: ArchiveReading {
    let archive: Format
    let format: ArchiveFormat

    /// The entries listing or reading the archive went past, once it has.
    var problems: [ArchiveFailure] { archive.damagedEntries.map(ArchiveFailure.init) }

    func close() {
        archive.close()
    }

    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var aea = options.aea
        // A selection: the walk asks the filter per entry (a catalog would be a second walk, a second decode).
        let filter = options.part?.filter ?? options.selection.map(SelectionFilter.init)
        aea.filter = filter
        // One of several archives extracted as one.
        if let part = options.part {
            aea.countedBytes = part.countedBytes
            aea.restoresDestinationMetadata = part.describesFolder
            // (A package's setuid files, as `pkgutil` leaves them; the other Apple formats keep the bits, as `aa extract` does.)
            aea.keepsSpecialBits = options.keepsSpecialBits
        }
        var summary = try await appleSummary { () async throws(AEAError) in try await archive.extract(into: destination, options: aea) }
        summary.unmatched = options.part == nil ? filter?.unmatched ?? [] : []
        return summary
    }

    /// The entries the walk could go past are returned (a tar's sparse files); any other failure ends it, thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        try await appleSummary { () async throws(AEAError) in try await archive.verify(options: options.read) }.failures
    }
}

extension ArchiveOptions {
    /// NativeAEA's options from the archive options.
    var aea: AEAExtractionOptions {
        var aea = AEAExtractionOptions(resources: resources)
        aea.read = read
        aea.disk = disk
        aea.diskCompression = diskCompression
        aea.existingItems = existingItems
        aea.restoresOwnership = restoresOwnership
        aea.restoresDestinationMetadata = archiveUtility
        aea.restoresXIPDirectoryTimes = archiveUtility
        aea.authenticatesContent = authenticatesContent
        return aea
    }
}

/// An Apple format's extraction or verification, its statistics as the summary.
private func appleSummary(_ body: () async throws(AEAError) -> AEAStatistics) async throws(ArchiveError) -> ArchiveSummary {
    let statistics: AEAStatistics
    do throws(AEAError) {
        statistics = try await body()
    } catch {
        throw .appleArchive(error)
    }
    var summary = ArchiveSummary()
    summary.entries = statistics.entries
    summary.files = statistics.files
    summary.directories = statistics.directories
    summary.symbolicLinks = statistics.symbolicLinks
    summary.hardLinks = statistics.hardLinks
    summary.fileBytes = statistics.fileBytes
    summary.shortfalls = statistics.shortfalls
    summary.duplicatesDropped = statistics.duplicatesDropped
    summary.topLevelNames = statistics.topLevelNames
    summary.failures = statistics.failures.map { failure in
        switch failure.error {
        case let .disk(error): ArchiveFailure(path: failure.path, error: .disk(error))
        }
    } + statistics.damagedEntries.map(ArchiveFailure.init)
    summary.seconds = statistics.seconds
    summary.phaseSeconds = statistics.phaseSeconds
    return summary
}

/// A single compressed file behind ``ArchiveReading``: NativeAEA's `CompressedFile`, decoded to `name`
/// (``Archive/decompressedName(for:)``).
struct CompressedFileReading: ArchiveReading {
    let file: CompressedFile
    let name: String

    var format: ArchiveFormat { .compressedFile }
    var knownEntryCount: Int? { 1 }

    func close() {
        file.close()
    }

    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        try await appleSummary { () async throws(AEAError) in try await file.extract(into: destination, name: name, options: options.aea) }
    }

    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(AEAError) {
            _ = try await file.verify(options: options.read)
        } catch {
            throw .appleArchive(error)
        }
        return []
    }
}

extension Archive {
    /// Opens an `.aea` with the key or password its profile needs, and its signer's public key if given: what's
    /// missing or wrong is a ``ArchiveError/credential(_:)`` to ask for.
    static func openEncryptedArchive(_ source: ArchiveSource, credentials: ArchiveCredentials) throws(ArchiveError) -> AEAArchive {
        let profile: AEAProfile
        let head = try source.openFile()
        defer { head.close() }
        do throws(AEAError) { profile = try AEAArchive.profile(of: head) } catch { throw .appleArchive(error) }
        var decryptionKey: AEADecryptionKey?
        var decryptionKind: CredentialKind?
        switch profile {
        case .signed:
            break
        case .symmetric, .symmetricSigned:
            guard let text = credentials[.key] else { throw .credential(CredentialRequest(kind: .key)) }
            // Text that isn't a 32-byte key in hex or base64: ask again.
            guard case let .symmetric(key)? = try? AEADecryptionKey.symmetric(text: text), key.byteCount == 32 else {
                throw .credential(CredentialRequest(kind: .key, isRetry: true))
            }
            decryptionKey = .symmetric(key)
            decryptionKind = .key
        case .scrypt:
            guard let password = credentials[.password] else { throw .credential(CredentialRequest(kind: .password)) }
            decryptionKey = .password(text: password)
            decryptionKind = .password
        case .ecdhe, .ecdheSigned:
            guard let text = credentials[.recipientPrivateKey] else { throw .credential(CredentialRequest(kind: .recipientPrivateKey)) }
            // Text that isn't a P-256 private key (PEM, or the scalar in hex or base64): ask again.
            guard let key = try? AEADecryptionKey.recipientPrivateKey(text: text) else {
                throw .credential(CredentialRequest(kind: .recipientPrivateKey, isRetry: true))
            }
            decryptionKey = key
            decryptionKind = .recipientPrivateKey
        }
        var signingKey = AEASigningKey.certificateChain
        if let text = credentials[.signingPublicKey] {
            guard let key = try? AEASigningKey.publicKey(text: text) else { throw .credential(CredentialRequest(kind: .signingPublicKey, isRetry: true)) }
            signingKey = key
        }
        let file = try source.openFile()
        do throws(AEAError) {
            return try AEAArchive(file: file, path: source.wholePath, signingKey: signingKey, decryptionKey: decryptionKey)
        } catch {
            switch error {
            case .untrustedSigningKey where profile.isSigned && credentials[.signingPublicKey] == nil:
                // No certificate chain to take the signer from (or one that doesn't lead to Apple's root).
                throw .credential(CredentialRequest(kind: .signingPublicKey))
            case .invalidSignature where credentials[.signingPublicKey] != nil:
                throw .credential(CredentialRequest(kind: .signingPublicKey, isRetry: true))
            case .incorrectKey:
                // The root header's MAC (or the encrypted signature's): the first thing a wrong key or password fails.
                if let decryptionKind { throw .credential(CredentialRequest(kind: decryptionKind, isRetry: true)) }
                throw .appleArchive(error)
            default:
                throw .appleArchive(error)
            }
        }
    }
}

extension AppleReading {
    /// A walk of the headers, recording each (its data passed, decoded and dropped where the stream is compressed):
    /// each entry's place in the walk its location.
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        var catalog = ArchiveCatalog()
        catalog.adopt(options)
        do throws(AEAError) {
            _ = try await archive.readContents(
                options: options.aeaReadOptions(listing: true), selecting: { header, names in
                    Self.record(header, names: names, in: &catalog)
                    return .skip
                }, range: nil, verifies: options.verifies,
                begin: { _ in .skipEntry }, piece: { _ in .skipEntry }, end: { _, _ in .continue }
            )
        } catch {
            options.interrupted?.catalog = catalog
            throw Self.wrap(error)
        }
        return catalog
    }

    /// One walk: each header recorded and matched as it comes, the selected entries read, and the walk stopped once
    /// every exact path has matched (with ``ContentRequest/Occurrence/first``, no globs, entries' scope). Items of a
    /// catalog: a walk stopped after the last.
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        if case let .items(indices, of) = request.entries,
           indices.allSatisfy({ of.locations[$0].primary >= 0 && of.locations[$0].secondary >= 0 }) {
            return try await read(indices, of: of, request: request, options: options, into: &sink)
        }
        var catalog: ArchiveCatalog
        var wanted: Set<Int> = []
        var last = -1
        let selection: EntrySelection?
        switch request.entries {
        case let .items(indices, of):
            catalog = of
            wanted = Set(indices)
            last = indices.max() ?? -1
            selection = nil
        case let .selection(chosen):
            catalog = ArchiveCatalog()
            catalog.archiveID = options.archiveID
            selection = chosen
        }
        var result = ContentReadResult()
        var matched = [Bool](repeating: false, count: selection?.selectors.count ?? 0)
        var remaining = matched.count
        var seen: Set<ArchivePath> = []
        var pastLast = false
        var foundAll = false
        let stopsWhenFound = selection?.canStopWhenFound == true
            && request.occurrence == .first
        // Following links, each path's first entry claims it, and entries beneath an earlier link or file are skipped
        // (`PathClaims`): decided from the entries passed, as a whole walk and the catalog's resolver decide.
        let followsLinks = request.followsLinks && selection != nil
        var claims = PathClaims()
        // Exact paths through links, resolved against the claims as the walk goes.
        var throughLinks = stopsWhenFound && followsLinks ? WalkLinkResolution(selection!) : nil
        // Selectors whose entry was behind the walk when found: `Archive.read` resolves them in the catalog and reads
        // them by location.
        var behind: [Int] = []
        // The entries the selection took, with more than one selector: for the selectors whose matches others took
        // first (``EntrySelection/creditOverlaps(_:names:)``).
        let keepsTaken = selection.map { !$0.matchesAll && $0.selectors.count > 1 } ?? false
        var taken: [Int] = []
        let progress = options.progress?.slot(0)
        do throws(AEAError) {
            result.stoppedEarly = try await archive.readContents(
                options: options.aeaReadOptions(listing: false), selecting: { header, names in
                    guard let selection else {
                        if header.index > last {
                            pastLast = true
                            return .stopWalk
                        }
                        return wanted.contains(header.index) ? .read : .skip
                    }
                    let index = Self.record(header, names: names, in: &catalog)
                    let path = catalog.path(at: index)
                    var reads = false
                    var status = PathClaims.Status.claimant
                    if followsLinks {
                        // New claims matter only to probes waiting on one.
                        if throughLinks != nil { claims.collectsClaims = throughLinks!.isWaiting }
                        status = claims.record(path, kind: catalog.kinds[index])
                        // Never the root (an empty name), nor an entry beneath an earlier link or file.
                        if status == .shadowed || path.count == 0 { return .skip }
                    }
                    if let selector = selection.matchMatchingSelector(path),
                       request.occurrence == .all || (followsLinks ? status == .claimant : seen.insert(path).inserted)
                       && !(selection.takesFirstMatchOnly(selector) && matched[selector]) {
                        reads = true
                        if keepsTaken { taken.append(index) }
                        if !selection.matchesAll, !matched[selector] {
                            matched[selector] = true
                            remaining -= 1
                        }
                    }
                    // Only a symbolic link, or a claim a probe waits on, can change what a selector resolves to.
                    if throughLinks != nil, header.kind == .symbolicLink || !claims.recentClaims.isEmpty {
                        throughLinks!.update(entry: index, status: status, claims: claims, catalog: catalog, matched: matched)
                        claims.recentClaims.removeAll(keepingCapacity: true)
                        for outcome in throughLinks!.outcomes where !matched[outcome.selector] {
                            matched[outcome.selector] = true
                            remaining -= 1
                            if outcome.behind { behind.append(outcome.selector) } else { reads = true }
                        }
                        // Every selector found, the last behind: nothing later can change the answers.
                        if !reads, remaining == 0 {
                            foundAll = true
                            return .stopWalk
                        }
                    }
                    return reads ? .read : .skip
                }, range: request.range, verifies: options.verifies,
                begin: { header in
                    sink.begin(catalog[header.index])
                }, piece: { bytes in
                    progress?.add(entries: 0, bytes: bytes.byteCount)
                    return sink.piece(bytes)
                }, end: { header, check in
                    progress?.add(entries: 1, bytes: 0)
                    let flow = sink.end(catalog[header.index], verification: Verification(check, Self.wrap))
                    // Every exact path found: nothing later can match.
                    guard flow == .continue, stopsWhenFound, remaining == 0 else { return flow }
                    foundAll = true
                    return .stop
                }
            )
        } catch {
            throw Self.wrap(error)
        }
        // A stop because every selector was found, or past the last item asked for, isn't the sink's.
        let stoppedBySink = result.stoppedEarly && !foundAll && !pastLast
        result.stoppedEarly = stoppedBySink
        if let selection {
            selection.creditOverlaps(&matched, names: taken.lazy.map { catalog.path(at: $0) })
            result.unmatched = zip(selection.selectors, matched).compactMap { $1 ? nil : UnmatchedSelector(selector: $0) }
            // Selectors found behind the walk through a link stay unmatched here: `Archive.read` resolves them in the
            // catalog and reads them by location.
            result.unmatched += behind.map { UnmatchedSelector(selector: selection.selectors[$0]) }
            // Stopped (every selector found, or the sink): the entries after the stop weren't recorded.
            catalog.isComplete = !foundAll && !stoppedBySink
            result.catalog = catalog
        }
        return result
    }

    /// Records `header` (its name and link target in `names`) in `catalog`.
    ///
    /// - Returns: Its index in the catalog.
    @discardableResult
    static func record(_ header: StreamEntryHeader, names: RawSpan, in catalog: inout ArchiveCatalog) -> Int {
        let kind: ArchiveItem.Kind = switch header.kind {
        case .file: .file
        case .directory: .directory
        case .symbolicLink: .symbolicLink
        case .hardLink: .hardLink
        case .other: .other
        }
        // Unsafe: the name's and target's bytes, copied into the catalog within the call.
        return names.extracting(header.path).withUnsafeBytes { name in
            let target = header.linkTarget.map { names.extracting($0).withUnsafeBytes { unsafe Array($0) } }
            return unsafe catalog.append(
                name: name, kind: kind, size: header.size, storedSize: header.location.dataSize < 0 ? nil : header.location.dataSize,
                modificationTime: header.modificationTime, mode: header.mode, linkTarget: target, isEncrypted: false,
                location: ArchiveItem.Location(primary: header.location.headerOffset, secondary: header.location.dataOffset),
                hardLinkCluster: header.hardLinkCluster
            )
        }
    }

    static func wrap(_ error: AEAError) -> ArchiveError {
        error.isCancellation ? .cancelled : .appleArchive(error)
    }
}

extension CompressedFileReading {
    /// One item: the decompressed name, its size unknown without decoding.
    func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        var catalog = ArchiveCatalog(reservingCapacity: 1)
        catalog.adopt(options)
        catalog.append(
            name: Array(name.utf8), kind: .file, size: nil, storedSize: nil, modificationTime: nil, mode: nil,
            linkTarget: [UInt8]?.none, isEncrypted: false, location: ArchiveItem.Location(primary: 0)
        )
        return catalog
    }

    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let catalog = try await catalog(options: options)
        let (indices, unmatched) = ContentSelection.indices(for: request, in: catalog)
        var result = ContentReadResult()
        result.unmatched = unmatched.map { UnmatchedSelector(selector: $0) }
        if case .selection = request.entries { result.catalog = catalog }
        guard !indices.isEmpty else { return result }
        let item = catalog[0]
        let progress = options.progress?.slot(0)
        do throws(AEAError) {
            result.stoppedEarly = try await file.readContents(
                options: options.aeaReadOptions(listing: false), selecting: { _, _ in .read }, range: request.range, verifies: options.verifies,
                begin: { _ in sink.begin(item) },
                piece: { bytes in
                    progress?.add(entries: 0, bytes: bytes.byteCount)
                    return sink.piece(bytes)
                }, end: { _, check in
                    progress?.add(entries: 1, bytes: 0)
                    return sink.end(item, verification: Verification(check, AppleReading<StreamArchive>.wrap))
                }
            )
        } catch {
            throw AppleReading<StreamArchive>.wrap(error)
        }
        return result
    }
}

extension AppleReading {
    /// Items of a walk's catalog, read by their locations: an `.aea`'s segments or a `pbz`'s blocks holding them, a
    /// plain stream's bytes in place; formats that can't go back walk again (NativeAEA decides).
    func read<Sink: ContentSink & ~Copyable>(
        _ indices: [Int], of catalog: ArchiveCatalog, request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        // Archive order, each entry once.
        let ordered = Set(indices).sorted { catalog.locations[$0].primary < catalog.locations[$1].primary }
        var byHeader: [Int: Int] = [:]
        byHeader.reserveCapacity(ordered.count)
        for index in ordered {
            byHeader[catalog.locations[index].primary] = index
        }
        let locations = ordered.map { index in
            StreamEntryLocation(
                headerOffset: catalog.locations[index].primary, dataOffset: catalog.locations[index].secondary,
                dataSize: catalog[index].storedSize ?? -1
            )
        }
        let progress = options.progress?.slot(0)
        var result = ContentReadResult()
        do throws(AEAError) {
            result.stoppedEarly = try await archive.readContents(
                at: locations, options: options.aeaReadOptions(listing: false), range: request.range, verifies: options.verifies,
                begin: { location in
                    // A location given back is one of `locations`.
                    sink.begin(catalog[byHeader[location.headerOffset]!])
                }, piece: { bytes in
                    progress?.add(entries: 0, bytes: bytes.byteCount)
                    return sink.piece(bytes)
                }, end: { location, check in
                    progress?.add(entries: 1, bytes: 0)
                    return sink.end(catalog[byHeader[location.headerOffset]!], verification: Verification(check, Self.wrap))
                }
            )
        } catch {
            throw Self.wrap(error)
        }
        return result
    }
}

extension ContentOptions {
    /// NativeAEA's settings for this read: ``decoders`` and ``memoryBudget`` where given; a read of contents (`cat`)
    /// holds twice the decoders' worth of segments ahead of the walk, a listing NativeAEA's own default (three times:
    /// throughput, nothing written).
    func aeaReadOptions(listing: Bool) -> AEAReadOptions {
        var read = AEAReadOptions(resources: resources)
        if let decoders { read.decodeThreads = max(1, decoders) }
        if !listing { read.extraBuffersPerDecoder = 2 }
        read.bufferBudget = memoryBudget
        return read
    }
}
