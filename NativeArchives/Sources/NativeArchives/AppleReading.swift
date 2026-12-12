import Disk
import Foundation
import NativeAEA
import System

/// What NativeAEA's archive readers share (`.aea`, `.aar`, `.xip`, tar and cpio): ``AppleReading``'s reader.
protocol AppleArchiveFormat: Sendable {
    @concurrent func extract(into destination: Destination, options: AEAExtractionOptions) async throws(AEAError) -> AEAStatistics
    @concurrent func forEachEntry(options: AEAReadOptions, _ body: @escaping (AAEntry) -> Void) async throws(AEAError) -> AEAStatistics
    @concurrent func verify(options: AEAReadOptions) async throws(AEAError) -> AEAStatistics
    func close()
}

extension AEAArchive: AppleArchiveFormat {}
extension AppleArchiveFile: AppleArchiveFormat {}
extension XIPArchive: AppleArchiveFormat {}
extension StreamArchive: AppleArchiveFormat {}

/// The Apple formats, tar, and cpio behind ``ArchiveReading``: NativeAEA's readers, their statistics as the summary.
struct AppleReading<Format: AppleArchiveFormat>: ArchiveReading {
    let archive: Format
    let format: ArchiveFormat

    func close() {
        archive.close()
    }

    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        try await appleSummary { () async throws(AEAError) in try await archive.extract(into: destination, options: options.aea) }
    }

    @concurrent func list(options: ArchiveOptions, _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError) {
        do throws(AEAError) {
            _ = try await archive.forEachEntry(options: options.read) { entry in
                let kind: ArchiveEntry.Kind = switch entry.header.type {
                // (A cluster's names: Apple Archive's and cpio's; a link to an earlier path: tar's.)
                case .regularFile?: entry.header.hardLinkCluster == nil && entry.header.hardLinkTarget == nil ? .file : .hardLink
                case .directory?: .directory
                case .symbolicLink?: .symbolicLink
                default: .other
                }
                let time = entry.header.modificationTime.map { ArchiveEntry.date(seconds: $0.seconds, nanoseconds: $0.nanoseconds) }
                body(ArchiveEntry(path: entry.path, kind: kind, size: entry.size, linkTarget: entry.linkTarget, modificationTime: time))
            }
        } catch {
            throw .appleArchive(error)
        }
    }

    /// The first failure is thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        _ = try await appleSummary { () async throws(AEAError) in try await archive.verify(options: options.read) }
        return []
    }
}

extension ArchiveOptions {
    /// NativeAEA's options from the archive options.
    var aea: AEAExtractionOptions {
        var aea = AEAExtractionOptions()
        aea.read = read
        aea.disk = disk
        aea.diskCompression = diskCompression
        aea.overwrite = existingItems == .replace
        aea.restoresOwnership = restoresOwnership
        aea.restoresDestinationMetadata = archiveUtility
        aea.restoresXIPDirectoryTimes = archiveUtility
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
    }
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

    func close() {
        file.close()
    }

    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        try await appleSummary { () async throws(AEAError) in try await file.extract(into: destination, name: name, options: options.aea) }
    }

    /// One file, its size unknown without decoding (gzip's trailer has it modulo 2^32 for one member only).
    @concurrent func list(options _: ArchiveOptions, _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError) {
        body(ArchiveEntry(path: name, kind: .file, size: 0, linkTarget: nil, modificationTime: nil))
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
    static func openEncryptedArchive(_ path: FilePath, credentials: ArchiveCredentials) throws(ArchiveError) -> AEAArchive {
        let profile: AEAProfile
        do throws(AEAError) { profile = try AEAArchive.profile(at: path) } catch { throw .appleArchive(error) }
        var decryptionKey: AEADecryptionKey?
        var decryptionKind: CredentialKind?
        switch profile {
        case .signed:
            break
        case .symmetric, .symmetricSigned:
            guard let text = credentials[.key] else { throw .credential(CredentialRequest(kind: .key)) }
            // Text that isn't a 32-byte key in hex or base64: ask again.
            guard case let .symmetric(key)? = try? AEADecryptionKey.symmetric(text: text), key.count == 32 else {
                throw .credential(CredentialRequest(kind: .key, isRetry: true))
            }
            decryptionKey = .symmetric(key)
            decryptionKind = .key
        case .scrypt:
            guard let password = credentials[.password] else { throw .credential(CredentialRequest(kind: .password)) }
            decryptionKey = .password(Array(password.utf8))
            decryptionKind = .password
        case .ecdhe, .ecdheSigned:
            throw .unsupported("An archive encrypted for a recipient’s private key")
        }
        var signingKey = AEASigningKey.certificateChain
        if let text = credentials[.signingPublicKey] {
            guard let key = try? AEASigningKey.publicKey(text: text) else { throw .credential(CredentialRequest(kind: .signingPublicKey, isRetry: true)) }
            signingKey = key
        }
        do throws(AEAError) {
            return try AEAArchive(path: path, signingKey: signingKey, decryptionKey: decryptionKey)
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
