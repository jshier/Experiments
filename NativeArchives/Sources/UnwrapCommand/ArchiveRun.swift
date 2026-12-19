import ArchiveCommandLine
import ArgumentParser
import Bytes
import Disk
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

    /// Runs `body` with each archive in turn; throws the exit status when any failed.
    ///
    /// The work runs in a task of its own at `.userInitiated` (`Interrupts.run`: its child tasks, decoders and writers,
    /// inherit it). Ctrl-C cancels it (a second exits at once). Where standard output is the product, so does its
    /// reader going away, after which the tool ends quietly with the status of the archives before (0 when they all
    /// succeeded). Secrets are read once, before the first archive (standard input can be read only once).
    func run(_ archives: [String], _ body: @escaping @Sendable (Archive) async throws(ArchiveError) -> Bool) async throws {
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
        let run = self
        let status = await Interrupts.run { @concurrent () async -> Int32 in
            var status: Int32 = 0
            for path in archives {
                if Task.isCancelled { break }
                if await !run.process(FilePath(path), secrets: secrets, body) { status = 1 }
            }
            return status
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
            if error.isCancellation {
                if Interrupts.wasInterrupted { return false }
                // Standard output, the product, lost its reader: not a failure of this archive's (only then is a
                // cancellation not an interrupt's).
                if outputIsProduct, Console.outputClosedByReader { return true }
            }
            // What to pass for what the archive needs (a password is asked for on a terminal; keys never are).
            let hint = switch error {
            case .credential(CredentialRequest(kind: .password, isRetry: false)): " Give it with --password or --password-file."
            case .credential(CredentialRequest(kind: .key, isRetry: false)): " Give it with --key or --key-file."
            case .credential(CredentialRequest(kind: .signingPublicKey, isRetry: false)): " Give it with --signer-key-file."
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
                guard case let .credential(request) = error, asked < 3, let answer = prompt(for: request, archive: path) else { throw error }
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

    /// Opens `path`: through `Archive.open` with `credentials`, or, for what it doesn't take (a recipient's key, WKMS,
    /// a signer's key from a file, an unevaluated chain, a `.xip` without its signature checked), with the format's
    /// reader directly.
    private func open(_ path: FilePath, credentials: ArchiveCredentials, secrets: Secrets) async throws(ArchiveError) -> Archive {
        let format = try ArchiveFormat(detecting: path)
        if format == .appleEncryptedArchive, self.credentials.needsDirectAEA {
            do {
                let signingKey: AEASigningKey = if let bytes = secrets.signerKey {
                    // Read once a run, handed to NativeAEA's reader (PEM or X9.63) through a pipe.
                    try Self.withPipedBytes(bytes) { path throws in try AEASigningKey.publicKey(contentsOf: path) }
                } else {
                    self.credentials.noTrustEvaluation ? .untrustedCertificateChain : .certificateChain
                }
                let key = try await decryptionKey(for: path, credentials: credentials, secrets: secrets)
                return try Archive(path: path, reader: .appleEncryptedArchive(AEAArchive(path: path, signingKey: signingKey, decryptionKey: key)))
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
            return try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in
                try Archive(path: path, reader: .xip(XIPArchive(path: path, signature: check)))
            }
        }
        return try Archive.open(path, credentials: credentials)
    }

    /// The secrets the options name, read once a run, before the first archive: standard input (`-`) can be read only
    /// once, and a file read again per archive could change between them.
    struct Secrets: Sendable {
        /// The password and symmetric key, from the options or their files (so every subcommand, and every format,
        /// takes them).
        var credentials = ArchiveCredentials()
        /// `--signer-key-file`'s bytes, PEM or X9.63.
        var signerKey: [UInt8]?
        /// `--recipient-key-file -`'s bytes (a named file is left to NativeAEA's own reader, which clears them).
        var recipientKey: [UInt8]?
        /// `--wkms-key-file`'s PEM.
        var wkmsKey: String?

        init(_ options: Credentials) throws(ArchiveError) {
            if let password = options.password { credentials[.password] = password }
            if let passwordFile = options.passwordFile {
                var bytes = try Self.contents(of: passwordFile)
                while let last = bytes.last, last == 0x0A || last == 0x0D {
                    bytes.removeLast()
                }
                guard let text = String(validating: bytes, as: UTF8.self) else { throw .option("\(passwordFile) isn’t UTF-8 text") }
                credentials[.password] = text
            }
            if let key = options.key { credentials[.key] = key }
            // The key's bytes, as the hex `Archive.open` reads.
            if let keyFile = options.keyFile {
                let bytes = try Self.contents(of: keyFile)
                credentials[.key] = String(hexadecimal: bytes.span.bytes)
            }
            if let file = options.signerKeyFile { signerKey = try Self.contents(of: file) }
            if options.recipientKeyFile == "-" { recipientKey = try Self.contents(of: "-") }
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
            let bytes = try contents(of: file)
            guard let text = String(validating: bytes, as: UTF8.self) else { throw .option("\(file) isn’t UTF-8 text") }
            return text
        }
    }

    /// Asks for a password on the terminal (only a password: keys come from options), or `nil` (no terminal, or
    /// nothing entered).
    private func prompt(for request: CredentialRequest, archive: FilePath) -> String? {
        guard request.kind == .password, isatty(STDIN_FILENO) != 0 else { return nil }
        let name = archive.lastComponent?.string ?? archive.string
        let answer = Console.readPassword(request.isRetry ? "Wrong password for \(name); try again: " : "Password for \(name): ")
        return answer?.isEmpty == false ? answer : nil
    }

    /// The key an encrypted archive opened directly needs, from the credentials (the options' and the prompts') or the
    /// options only this path takes.
    private func decryptionKey(for path: FilePath, credentials: ArchiveCredentials, secrets: Secrets) async throws -> AEADecryptionKey? {
        if let key = credentials[.key] { return try AEADecryptionKey.symmetric(text: key) }
        if let file = self.credentials.recipientKeyFile {
            if let bytes = secrets.recipientKey {
                // Standard input's key, read once a run, through a pipe NativeAEA reads (its reader takes a path).
                return try Self.withPipedBytes(bytes) { path throws in try AEADecryptionKey.recipientPrivateKey(contentsOf: path) }
            }
            return try AEADecryptionKey.recipientPrivateKey(contentsOf: FilePath(file))
        }
        if let password = credentials[.password] { return .password(Array(password.utf8)) }
        if self.credentials.wkmsKeyFile != nil || self.credentials.fetchWkmsKey {
            guard let request = try WKMS.request(in: AEAArchive.prologue(at: path)) else {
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
        let failed = Console.writeAll(descriptors[1], bytes.span.bytes) != 0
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

    /// The archive's header (`info`, and `-v` elsewhere), on standard error where standard output is the product (`list -j`).
    static func printInfo(_ archive: Archive, onStandardError: Bool = false) {
        func emit(_ line: String) {
            if onStandardError { Console.error(line) } else { Console.out(line) }
        }
        switch archive.reader {
        case let .zip(zip, _):
            emit("ZIP, \(zip.entries.count) entries\(zip.comment.isEmpty ? "" : ", comment: \(zip.comment)")")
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
            emit("\(stream.kind == .tar ? "tar" : "cpio") archive, \(stream.compression.map { "compressed: \($0)" } ?? "uncompressed"), \(stream.size) bytes")
        case let .macEncoded(file):
            emit("\(file.format): \(file.files.map { "\($0.name) (data \($0.dataForkSize.map(String.init) ?? "?"), resource \($0.resourceForkSize))" }.joined(separator: ", "))")
        case let .sevenZip(sevenZip, _):
            emit("7z, \(sevenZip.entries.count) entries in \(sevenZip.folderCount) folders\(sevenZip.hasEncryptedHeader ? ", header encrypted" : "")\(sevenZip.hasEncryptedData ? ", data encrypted" : "")")
        case let .rar(rar):
            let volumes = rar.volumePaths.count
            emit("RAR5, \(rar.entries.count) entries\(volumes > 1 ? " in \(volumes) volumes" : "")\(rar.isSolid ? ", solid" : "")\(rar.isLocked ? ", locked" : "")")
        case let .stuffIt(archive, _):
            let entries = archive.entries
            let forks = entries.reduce(0) { $0 + ($1.resourceFork == nil ? 0 : 1) }
            emit("\(archive.format), \(entries.count) entries, \(forks) with resource forks\(archive.hasEncryptedForks ? ", encrypted" : "")")
        case let .xar(archive):
            let entries = archive.entries
            emit("XAR, \(entries.count) entries, \(entries.reduce(0) { $0 + $1.size }) bytes")
        }
    }
}
