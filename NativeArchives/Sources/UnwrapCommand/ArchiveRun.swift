import ArchiveCommandLine
import ArgumentParser
import Bytes
import BytesAsync
import BytesCrypto
import Disk
import FileBytes
import Foundation
import NativeAEA
import NativeArchives
#if canImport(FoundationNetworking)
import FoundationNetworking // Linux's `URLSession`
#endif

/// What every subcommand that opens archives shares: the archives opened one after another with the credentials
/// (asking for a password on a terminal), errors reported on standard error, Ctrl-C cancelling the work, and, where
/// standard output is the product, its reader going away too.
struct ArchiveRun: Sendable {
    var credentials: Credentials
    var verify: Bool
    var verbosity: Verbosity
    /// The archive options the subcommand built (tuning, verification, storage).
    var options: ArchiveOptions
    /// Whether standard output is what the subcommand makes (`list`, `info`, `cat`, `decrypt`): its reader going away
    /// cancels the work, which ends quietly. Otherwise (`expand`, `extract`, `test`) standard output only carries notes:
    /// losing it changes nothing, and the work's own failures still set the status.
    var outputIsProduct: Bool

    init(credentials: Credentials, verification: Verification, verbosity: Verbosity, options: ArchiveOptions, outputIsProduct: Bool = true) {
        self.credentials = credentials
        verify = verification.verify
        self.verbosity = verbosity
        var options = options
        options.read.verifyMACs = verification.verify
        options.read.verifyChecksums = verification.verify
        options.disk.collectsTimings = verbosity.verbose
        self.options = options
        self.outputIsProduct = outputIsProduct
    }

    /// Runs `body` with each archive, in turn or, `together`, all at once (each finishing as it does; `body` then decides
    /// how many run, as `expand` does through ``ExpansionAdmission``); throws the exit status when any failed.
    ///
    /// The work runs in a task of its own at `.userInitiated` (`Interrupts.run`: its child tasks, decoders and writers,
    /// inherit it). Ctrl-C cancels it (a second exits at once). Where standard output is the product, so does its
    /// reader going away, after which the tool ends quietly with the status of the archives before (0 when they all
    /// succeeded). Secrets are read once, before the first archive (standard input can be read only once).
    func run(_ archives: [String], together: Bool = false, _ body: @escaping @Sendable (Archive) async throws(ArchiveError) -> Bool) async throws {
        try await run(archives, together: together, inTurnsWhereTheyMeet: false) { archive, _ async throws(ArchiveError) in try await body(archive) }
    }

    /// ``run(_:together:_:)`` for a `body` that only reads (`test`): as many archives at once as the machine's cores and memory
    /// take (``ReadingAdmission``), and what they print, on both outputs, as if in turn (``OrderedOutput``). One archive, or
    /// `--decoders 1`, takes the way of ``run(_:together:_:)``.
    ///
    /// After Ctrl-C, what the archives that were done had found is still printed.
    func runReading(_ archives: [String], _ body: @escaping @Sendable (Archive) async throws(ArchiveError) -> Bool) async throws {
        let admission = ReadingAdmission(options: options)
        guard archives.count > 1, admission.shares > 1 else { return try await run(archives, body) }
        let run = self
        try await perform(archives) { archives, secrets async -> Int32 in
            let output = OrderedOutput(count: archives.count)
            return await withTaskGroup(of: Bool.self) { group in
                for (index, path) in archives.enumerated() {
                    // Before it's opened, and in the command line's order.
                    let shares = await admission.admit(path)
                    if Task.isCancelled {
                        admission.release(shares)
                        break
                    }
                    group.addTask {
                        let place = output.place(index)
                        defer {
                            admission.release(shares)
                            place.end()
                        }
                        return await Console.$place.withValue(place) {
                            await run.process(path, secrets: secrets) { archive async throws(ArchiveError) in
                                try await admission.withMemory(for: archive) { () async throws(ArchiveError) in try await body(archive) }
                            }
                        }
                    }
                }
                return await Self.status(of: &group)
            }
        }
    }

    /// 1 if any of the group's archives failed, else 0.
    private static func status(of group: inout TaskGroup<Bool>) async -> Int32 {
        var status: Int32 = 0
        for await succeeded in group where !succeeded {
            status = 1
        }
        return status
    }

    /// The archives `paths` name: a set of volumes is one, whichever of its files are given (`backup.7z.*`).
    static func distinct(_ paths: [String]) -> [String] {
        ArchiveVolumeSet.unique(paths.map { FilePath($0) }).map(\.string)
    }

    /// ``run(_:together:_:)`` for archives extracted together into one directory: `body` gets each archive's turn
    /// (``ExtractionTurns``; `nil` for one archive), which it waits for before writing, so archives that may make one
    /// path run in the command line's order.
    func run(
        _ archives: [String], together: Bool, inTurnsWhereTheyMeet: Bool,
        _ body: @escaping @Sendable (Archive, ExtractionTurns.Turn?) async throws(ArchiveError) -> Bool
    ) async throws {
        let run = self
        try await perform(archives) { archives, secrets async -> Int32 in
            if together, archives.count > 1 {
                let turns = inTurnsWhereTheyMeet ? ExtractionTurns(count: archives.count) : nil
                return await withTaskGroup(of: Bool.self) { group in
                    for (index, path) in archives.enumerated() {
                        let turn = turns.map { ExtractionTurns.Turn(index: index, turns: $0) }
                        group.addTask {
                            // However it ends (it never opened, too): those after it that wait on it go on.
                            defer { turns?.end(index) }
                            return await run.process(path, secrets: secrets) { archive async throws(ArchiveError) in try await body(archive, turn) }
                        }
                    }
                    return await Self.status(of: &group)
                }
            }
            var status: Int32 = 0
            for path in archives {
                if Task.isCancelled { break }
                if await !run.process(path, secrets: secrets, { archive async throws(ArchiveError) in try await body(archive, nil) }) { status = 1 }
            }
            return status
        }
    }

    /// The archives' run: the secrets read, `work` with the distinct archives, interrupts and standard output's end handled; throws
    /// the exit status `work` gives.
    private func perform(_ archives: [String], _ work: @escaping @Sendable (_ archives: [FilePath], _ secrets: Secrets) async -> Int32) async throws {
        let secrets: Secrets
        do throws(ArchiveError) {
            secrets = try Secrets(credentials)
        } catch {
            Console.error("unwrap: \(error.message)")
            throw ExitCode(1)
        }
        if outputIsProduct {
            Console.onOutputFailure { Interrupts.cancelWork() }
        } else {
            Console.onOutputFailure {}
        }
        let archives = Self.distinct(archives).map { FilePath($0) }
        let status = await Interrupts.run { @concurrent () async -> Int32 in
            await work(archives, secrets)
        } then: {
            // A failed or stopped expansion's tree is removed in the background: waited for, or it's left hidden beside
            // the archive (gigabytes, for a `.xip`) until the next expansion there sweeps it.
            if ArchiveExpansion.hasPendingRemovals {
                if Interrupts.wasInterrupted { Console.error("unwrap: removing what was extracted (Ctrl-C again to leave it)") }
                await ArchiveExpansion.waitForRemovals()
            }
        }
        var final = status
        // A write that failed for another reason than its reader leaving (a full disk under `> file`) is a failure.
        if let failure = Console.outputFailure, failure != EPIPE {
            // Unsafe: `strerror`'s C string. Safe: a static message, read at once.
            Console.error("unwrap: standard output: \(unsafe String(cString: strerror(failure)))")
            final = 1
        }
        if final != 0 { throw ExitCode(final) }
    }

    /// Opens one archive and runs `body`, reporting on standard error; `false` if it failed.
    private func process(_ path: FilePath, secrets: Secrets, _ body: (Archive) async throws(ArchiveError) -> Bool) async -> Bool {
        let name = path.lastComponent?.string ?? path.string
        do throws(ArchiveError) {
            return try await withArchive(path, secrets: secrets, body)
        } catch {
            // Stopped by Ctrl-C, whatever it failed with (a prompt Ctrl-C ended reads as a missing password): the run says
            // so with its status.
            if Interrupts.wasInterrupted {
                Console.place?.discard()
                return false
            }
            if error.isCancellation {
                // Standard output, the product, lost its reader: not a failure of this archive's (only then is a
                // cancellation not an interrupt's).
                if outputIsProduct, Console.outputClosedByReader { return true }
            }
            // What to pass for what the archive needs (a password is asked for on a terminal; keys never are).
            let hint = switch error {
            case .credential(CredentialRequest(kind: .password, isRetry: false)): " Give it with --password or --password-file."
            case .credential(CredentialRequest(kind: .key, isRetry: false)): " Give it with --key or --key-file."
            case .credential(CredentialRequest(kind: .signingPublicKey, isRetry: false)): " Give it with --signer-key-file."
            case .credential(CredentialRequest(kind: .recipientPrivateKey, isRetry: false)): " Give it with --recipient-key-file."
            case .notWritable: " Use `unwrap extract -d DIR` to extract it elsewhere."
            default: ""
            }
            // These name the archive themselves.
            let named = switch error {
            case .archiveFile, .unrecognizedFormat: true
            default: false
            }
            Console.error("unwrap: \(named ? "" : "\(name): ")\(error.message)\(hint)")
            return false
        }
    }

    /// Opens `path` and runs `body` with it, then closes it. A password that's missing or wrong, at opening or in
    /// `body` (a ZIP's entries are checked as they're extracted), is asked for on a terminal and everything tried
    /// again: three times at most, as Info-ZIP asks.
    private func withArchive<R>(_ path: FilePath, secrets: Secrets, _ body: (Archive) async throws(ArchiveError) -> R) async throws(ArchiveError) -> R {
        var credentials = secrets.credentials
        var asked = 0
        while true {
            do throws(ArchiveError) {
                let archive = try await open(path, credentials: credentials, secrets: secrets)
                defer { archive.close() }
                return try await body(archive)
            } catch {
                // Not once the work is cancelled (an archive opened together with others, after Ctrl-C).
                guard case let .credential(request) = error, asked < 3, !Task.isCancelled, let answer = await promptInTurn(for: request, archive: path) else {
                    throw error
                }
                asked += 1
                credentials[request.kind] = answer
            }
        }
    }

    /// A note on standard error, unless `-q`.
    func note(_ line: String) {
        if !verbosity.quiet { Console.error(line) }
    }

    // MARK: Opening

    /// Opens `path`: through `Archive.open` with `credentials`, or, for what it doesn't take (WKMS, a signer's key
    /// from a file, an unevaluated chain, a `.xip` without its signature checked), with the format's
    /// reader directly.
    private func open(_ path: FilePath, credentials: ArchiveCredentials, secrets: Secrets) async throws(ArchiveError) -> Archive {
        let source = try ArchiveSource(path), format = source.format
        if format == .appleEncryptedArchive, self.credentials.needsDirectAEA {
            do {
                let signingKey: AEASigningKey = if let bytes = secrets.signerKey {
                    // Read once a run, handed to NativeAEA's reader (PEM or X9.63) through a pipe.
                    try Self.withPipedBytes(bytes) { path throws in try AEASigningKey.publicKey(contentsOf: path) }
                } else {
                    self.credentials.noTrustEvaluation ? .untrustedCertificateChain : .certificateChain
                }
                let key = try await decryptionKey(for: source, credentials: credentials, secrets: secrets)
                return try Archive(path: path, parts: source.parts, reader: .appleEncryptedArchive(AEAArchive(
                    file: source.openFile(), path: source.wholePath, signingKey: signingKey, decryptionKey: key
                )))
            } catch let error as AEAError {
                throw .appleArchive(error)
            } catch let error as DiskError {
                throw .disk(error)
            } catch let error as ArchiveError {
                throw error
            } catch {
                throw .option("\(error)")
            }
        }
        if format == .xip, !verify || self.credentials.noTrustEvaluation {
            // `--no-verify` skips what `xip --expand` skips: the signature and the content's SHA-1.
            let check: XIPSignatureCheck = !verify ? .none : .untrustedCertificateChain
            let file = try source.openFile()
            return try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in
                try Archive(path: path, parts: source.parts, reader: .xip(XIPArchive(file: file, path: source.wholePath, signature: check)))
            }
        }
        return try Archive.open(source, credentials: credentials)
    }

    /// The secrets the options name, read once a run, before the first archive: standard input (`-`) can be read only
    /// once, and a file read again per archive could change between them.
    struct Secrets: Sendable {
        /// The password, symmetric key, and recipient's private key, from the options or their files (so every
        /// subcommand, and every format, takes them).
        var credentials = ArchiveCredentials()
        /// `--signer-key-file`'s bytes, PEM or X9.63.
        var signerKey: [UInt8]?
        /// `--wkms-key-file`'s PEM.
        var wkmsKey: String?

        init(_ options: Credentials) throws(ArchiveError) {
            if let password = options.password { credentials[.password] = password }
            if let passwordFile = options.passwordFile {
                var bytes = try Self.contents(of: passwordFile)
                // (The text made from it stays: `ArchiveCredentials` holds strings.)
                defer { secureZero(&bytes) }
                while let last = bytes.last, last == 0x0A || last == 0x0D {
                    bytes.removeLast()
                }
                guard let text = String(validating: bytes, as: UTF8.self) else { throw .option("\(passwordFile) isn’t UTF-8 text") }
                credentials[.password] = text
            }
            if let key = options.key { credentials[.key] = key }
            // The key's bytes, as the hex `Archive.open` reads.
            if let keyFile = options.keyFile {
                var bytes = try Self.contents(of: keyFile)
                defer { secureZero(&bytes) }
                credentials[.key] = String(hexadecimal: bytes.span.bytes)
            }
            if let file = options.signerKeyFile { signerKey = try Self.contents(of: file) }
            if let file = options.recipientKeyFile {
                // A PEM as its text; a raw 32-byte scalar as the hex `Archive.open` reads. (Kept as text, like a
                // password: `ArchiveCredentials` holds strings, which can't be cleared.)
                var bytes = try Self.contents(of: file)
                defer { secureZero(&bytes) }
                if bytes.count == 32 {
                    credentials[.recipientPrivateKey] = String(hexadecimal: bytes.span.bytes)
                } else {
                    guard let text = String(validating: bytes, as: UTF8.self) else { throw .option("\(file) isn’t a PEM or a 32-byte key") }
                    credentials[.recipientPrivateKey] = text
                }
            }
            if let file = options.wkmsKeyFile { wkmsKey = try Self.text(of: file) }
        }

        /// The most bytes a key or password file is read for (Disk's `InputFile.contents(of:maximumCount:)`): keys and
        /// PEMs are a few hundred bytes.
        private static let keyFileLimit = 64 << 10

        /// A secret file's bytes; `-` is standard input (`Credentials` allows one `-`).
        private static func contents(of file: String) throws(ArchiveError) -> [UInt8] {
            try rethrowing(as: { ArchiveError.disk($0) }) { () throws(DiskError) in
                try InputFile.contents(of: FilePath(file == "-" ? "/dev/stdin" : file), maximumCount: keyFileLimit)
            }
        }

        /// A secret file's text (a PEM).
        private static func text(of file: String) throws(ArchiveError) -> String {
            var bytes = try contents(of: file)
            defer { secureZero(&bytes) }
            guard let text = String(validating: bytes, as: UTF8.self) else { throw .option("\(file) isn’t UTF-8 text") }
            return text
        }
    }

    /// Prompts one at a time: archives opened together may each need a password.
    private static let prompts = AsyncLimiter(1)

    /// ``prompt(for:archive:)`` once no other archive's prompt is under way, and, where the archives' output is in the command
    /// line's order (``runReading(_:_:)``), once all before it are done and printed.
    private func promptInTurn(for request: CredentialRequest, archive: FilePath) async -> String? {
        guard request.kind == .password, isatty(STDIN_FILENO) != 0 else { return nil }
        await Console.place?.waitForTurn()
        await Self.prompts.acquire()
        defer { Self.prompts.release() }
        // Cancelled while another archive's prompt was up.
        if Task.isCancelled { return nil }
        return prompt(for: request, archive: archive)
    }

    /// Asks for a password on the terminal, or `nil` (nothing entered).
    private func prompt(for request: CredentialRequest, archive: FilePath) -> String? {
        let name = archive.lastComponent?.string ?? archive.string
        let answer = Console.readPassword(request.isRetry ? "Wrong password for \(name); try again: " : "Password for \(name): ")
        return answer?.isEmpty == false ? answer : nil
    }

    /// The key an encrypted archive opened directly needs, from the credentials (the options' and the prompts') or the
    /// options only this path takes.
    private func decryptionKey(for source: ArchiveSource, credentials: ArchiveCredentials, secrets: Secrets) async throws -> AEADecryptionKey? {
        if let key = credentials[.key] { return try AEADecryptionKey.symmetric(text: key) }
        if let key = credentials[.recipientPrivateKey] { return try AEADecryptionKey.recipientPrivateKey(text: key) }
        if let password = credentials[.password] { return .password(text: password) }
        if self.credentials.wkmsKeyFile != nil || self.credentials.fetchWkmsKey {
            let file = try source.openFile()
            defer { file.close() }
            guard let request = try WKMS.request(in: AEAArchive.prologue(of: file)) else {
                throw ValidationError("The archive has no WKMS request in its auth data.")
            }
            let pem: String
            if let wkmsKey = secrets.wkmsKey {
                pem = wkmsKey
            } else {
                guard let url = request.keyURL, url.scheme == "https" else {
                    throw ValidationError("The archive's key URL is missing or not HTTPS.")
                }
                pem = try await Self.fetch(url)
            }
            return try WKMS.key(request, privateKeyPEM: pem)
        }
        return nil
    }

    /// `body` with `bytes` behind a path only this process can open: a pipe's reading end (`/dev/fd/N`), never a file.
    /// For NativeAEA's key readers, which take a path. `bytes` must fit the pipe's buffer (a key or a PEM does).
    private static func withPipedBytes<R>(_ bytes: [UInt8], _ body: (FilePath) throws -> R) throws -> R {
        guard bytes.count <= 8_192 else { throw ArchiveError.option("the key from standard input is too large") }
        var descriptors: [Int32] = [0, 0]
        // Unsafe: `pipe` fills the two-element array. Safe: it holds two.
        guard unsafe pipe(&descriptors) == 0 else { throw ArchiveError.option("can't pass the key from standard input") }
        defer { close(descriptors[0]) }
        let failed = FileIO.writeAll(descriptors[1], bytes.span.bytes) != 0
        close(descriptors[1])
        if failed { throw ArchiveError.option("can't pass the key from standard input") }
        return try body(FilePath("/dev/fd/\(descriptors[0])"))
    }

    /// Downloads a small text file (the WKMS private key).
    private static func fetch(_ url: URL) async throws -> String {
        // A PEM key is a few hundred bytes: a 30-second limit, and nothing over 64 KB accepted.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard data.count <= 65_536, status == 200, let text = String(data: data, encoding: .utf8) else {
            throw ValidationError("\(url): HTTP \(status)")
        }
        return text
    }

    // MARK: Reporting

    /// The summary's notes; `duplicates`: the rule entries with one name were extracted under, for what
    /// `duplicatesDropped` counts (the later entries dropped, or the earlier ones replaced; `.fail` lists failures).
    func report(_ summary: ArchiveSummary, duplicates: DuplicatePolicy) {
        if !verbosity.quiet { ShortfallNotes.print(summary.shortfalls, tool: "unwrap") }
        let count = summary.duplicatesDropped
        if count > 0 {
            switch duplicates {
            case .keepFirst:
                let entries = count == 1 ? "entry" : "entries"
                note("unwrap: \(count) \(entries) not written: an earlier entry had the same name (Archive Utility keeps the first)")
            case .keepLast:
                let entries = count == 1 ? "entry was" : "entries were"
                note("unwrap: \(count) \(entries) replaced by later entries with the same name")
            case .fail:
                break
            }
        }
        guard verbosity.verbose else { return }
        let milliseconds = Int((summary.seconds * 1_000).rounded())
        Console.out(
            "\(summary.entries) entries: \(summary.files) files (\(summary.fileBytes) bytes), \(summary.directories) directories, \(summary.symbolicLinks) symbolic links, \(summary.hardLinks) hard links in \(milliseconds) ms"
        )
        // Disk's phases, in the order they run (an Apple format's walk reports what it timed).
        let phases = ExtractionPhase.allCases.compactMap { phase in
            summary.phaseSeconds[phase].map { "\(phase) \(Int(($0 * 1_000).rounded())) ms" }
        }
        if !phases.isEmpty { Console.out("phases: \(phases.joined(separator: ", "))") }
    }

    /// Says what's wrong with the archive itself (``Archive/problems``), on standard error.
    ///
    /// - Returns: Whether nothing is.
    static func reportProblems(of archive: Archive) -> Bool {
        let problems = archive.problems, name = archive.path.lastComponent?.string ?? archive.path.string
        for problem in problems {
            Console.error("unwrap: \(name): \(problem.message)")
        }
        return problems.isEmpty
    }

    /// The archive's header (`info`, and `-v` elsewhere), on standard error where standard output is the product (`list -j`).
    static func printInfo(_ archive: Archive, onStandardError: Bool = false) {
        func emit(_ line: String) {
            if onStandardError { Console.error(line) } else { Console.out(line) }
        }
        let volumes = archive.volumePaths.count > 1 ? " in \(archive.volumePaths.count) volumes" : ""
        switch archive.reader {
        case let .zip(zip, _):
            emit("ZIP, \(zip.entries.count) entries\(volumes)\(zip.comment.isEmpty ? "" : ", comment: \(zip.comment)")")
        case let .appleEncryptedArchive(aea):
            let root = aea.rootHeader
            let signer = aea.signer.map { "\($0.subject ?? "given key")\($0.isTrusted ? " (trusted)" : " (not evaluated)")" } ?? "none"
            let identifier = aea.identifier
            emit("""
            profile: \(aea.prologue.profile.name)
            signer: \(signer)
            identifier: \(String(hexadecimal: identifier.span.bytes))
            raw size: \(root.rawSize), container size: \(root.containerSize)
            segments: \(aea.segments.count) of \(root.segmentSize) bytes, \(root.segmentsPerCluster) per cluster, \
            compression '\(Character(Unicode.Scalar(root.compression.rawValue)))', checksum \(root.checksum)
            """)
        case let .appleArchive(file):
            emit("Apple Archive, \(file.compression.map { "pbz '\(Character(Unicode.Scalar($0.rawValue)))', blocks of \(file.blockSize) bytes" } ?? "uncompressed")")
        case let .xip(file):
            let signer = file.signer.map { "\($0)\(file.isSignatureTrusted ? " (trusted)" : " (not evaluated)")" } ?? "not checked"
            emit("""
            xip: content \(file.contentSize) bytes in pbzx blocks of \(file.blockSize)
            signature: \(file.signatureStyle ?? "none") with \(file.certificates.count) certificates, signer: \(signer)
            metadata: \(file.metadata.map { "cpio \($0.uncompressedSize.map(String.init) ?? "?") bytes, file system compression \($0.fileSystemCompressionFormat ?? "?")" } ?? "none")
            """)
        case let .compressedFile(file):
            emit("compressed file: \(file.format), \(file.size) bytes, decoding to \(Archive.decompressedName(for: archive.path))")
        case let .stream(stream):
            let kind = stream.isRPM ? "RPM package" : stream.kind == .tar ? "tar archive" : stream.kind == .ar ? "ar archive" : "cpio archive"
            emit("\(kind), \(stream.compression.map { "compressed: \($0)" } ?? "uncompressed"), \(stream.size) bytes")
        case let .debian(package):
            emit("Debian package, \(package.size) bytes")
        case let .macEncoded(file):
            emit("\(file.format): \(file.files.map { "\($0.name) (data \($0.dataForkSize.map(String.init) ?? "?"), resource \($0.resourceForkSize))" }.joined(separator: ", "))")
        case let .sevenZip(sevenZip):
            emit("7z, \(sevenZip.entries.count) entries in \(sevenZip.folderCount) folders\(volumes)\(sevenZip.hasEncryptedHeader ? ", header encrypted" : "")\(sevenZip.hasEncryptedData ? ", data encrypted" : "")")
        case let .rar(rar):
            emit("RAR5, \(rar.entries.count) entries\(volumes)\(rar.isSolid ? ", solid" : "")\(rar.isLocked ? ", locked" : "")")
        case let .stuffIt(archive, _):
            let entries = archive.entries
            let forks = entries.reduce(0) { $0 + ($1.resourceFork == nil ? 0 : 1) }
            emit("\(archive.format), \(entries.count) entries, \(forks) with resource forks\(archive.hasEncryptedForks ? ", encrypted" : "")")
        case let .lha(archive):
            let entries = archive.entries
            // Sizes as stated, as large as a damaged header likes.
            emit("LHA, \(entries.count) entries, \(entries.reduce(0) { $0.addingSaturating($1.size).addingSaturating($1.resourceForkSize) }) bytes")
        case let .tnef(archive):
            let entries = archive.entries
            emit("TNEF, \(entries.count) entries, \(entries.reduce(0) { $0 + $1.size }) bytes")
        case let .cabinet(archive):
            let cabinets = archive.cabinetCount
            emit("cabinet, \(archive.entries.count) entries in \(archive.folderCount) folders\(cabinets > 1 ? ", \(cabinets) cabinets" : "")")
        case let .splitFile(file):
            emit("split file, \(file.parts.count) bytes in \(file.parts.partCount) parts, making \(file.name)")
        case let .xar(archive):
            let entries = archive.entries
            emit("XAR, \(entries.count) entries, \(entries.reduce(0) { $0 + $1.size }) bytes")
        case let .package(package, _):
            let payloads = package.payloads.map { payload in
                let form = switch payload.archive {
                case let .success(archive): archive.formDescription
                case let .failure(error): error.description
                }
                return "\n    \(String(decoding: payload.folder, as: UTF8.self)): \(form)"
            }
            emit("installer package, \(package.payloads.count) payloads and scripts\(payloads.joined())")
        }
    }
}
