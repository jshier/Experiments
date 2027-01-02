internal import Bytes
internal import BytesCrypto
package import BytesTLS
internal import Darwin
internal import FileBytes
internal import Synchronization

/// What connections leave for later ones to be made with: the TLS sessions servers gave, the roots and revocation lists read from files, the certificate chains found
/// good a moment ago, the client's own certificates, and the sockets of connections over QUIC that have ended. It's in memory, and nothing else has it.
///
/// A ``Client`` has one of its own. WebSockets and WebTransport sessions have ``shared`` unless they're given another: `ConnectionContext()` keeps a few of them, or
/// each, apart from all others.
///
/// What was found out by some rules never counts for a connection made by others. A session goes only to a connection that leads the same way to the same server and
/// has the same ``TLSOptions``, all of them: whether the certificate is checked, by which roots, who the client says it is. It's used once, and before that the
/// certificates it was given with are judged again, by the roots, lists, and pinned key there are now. A file that was replaced is read again: one of roots or lists within a second.
///
/// Sockets are kept only for connections that hand theirs on (``DatagramSocketUse/handedOn``) or share one, four of each without a connection at most. One that isn't used within five seconds is closed when the next secure
/// connection is made after that, with ``removeAll()``, when the process has no descriptor left for a connection, or with the context.
public final class ConnectionContext: Sendable {
    /// The process's: what connections have that weren't given another.
    ///
    /// Servers can tell by a session that two connections are the same process's, whatever else is said on them: cookies, or who the user is. Those who mustn't be linked
    /// need contexts of their own. So can the server that's asked for addresses, where one is asked by DNS over HTTPS (``ConnectionOptions/nameService``): to it, all that
    /// share this are one client that looks up all their names.
    ///
    /// It has the secrets of at most 256 sessions, and what 256 servers at most gave to know a client's address by over QUIC (tokens, by which too they can tell that it's the
    /// same one), until they're used, are over (seven days at most) and another connection is made, or ``removeAll()`` is called; or
    /// the process ends. It never has a client's private key, nor a password: a client certificate is read anew for each ``Client`` (each WebSocket has one), and
    /// connections made with a client certificate, or with credentials for a proxy, leave nothing here and take nothing from here but roots.
    public static let shared = ConnectionContext(keepsSecrets: false)

    /// Each is made when it's first needed: most clients speak without TLS, or to one server.
    private struct Parts: Sendable {
        var sessions: SessionStore?, trust: SharedTrust?, identities: IdentityTable?, sockets: SocketStore?, sharedSockets: SharedSocketStore?
    }

    private let made = Mutex(Parts())
    /// Where QUIC gets no answer.
    let blockedDatagrams: BlockedDatagrams
    /// Whether it may have what proves who the client is, to a server or a proxy.
    let keepsSecrets: Bool
    /// The time as certificates have it, when a session's are judged again, and as sessions do.
    private let unixTime: @Sendable () -> Int, sessionTime: @Sendable () -> UInt64
    /// How long a server may take to answer on a kept socket.
    let keptSocketPatience: UInt64
    /// Takes the lines of a key log, by which whoever has them can read what the connections carried.
    let keyLog: (@Sendable (_ line: RawSpan) -> Void)?

    /// - Parameter keyLog: Takes the secrets of every connection over TLS or QUIC, a proxy's and a name service's too, as lines in NSS's format, whole, each as soon as its secret is
    ///   there, for programs such as Wireshark to decrypt what they've recorded; from any thread. Each line is there only during the call. Nothing here looks for
    ///   `SSLKEYLOGFILE` by itself: a library that gave its secrets to whoever sets a variable would be a trap. The command does.
    ///
    ///   It's the context's, and no option of TLS: those are part of what makes two connections the same to each other (``TLSOptions``), which this has no say in.
    public convenience init(keyLog: (@Sendable (_ line: RawSpan) -> Void)? = nil) { self.init(keepsSecrets: true, keyLog: keyLog) }

    /// - Parameters:
    ///   - keepsSecrets: `false` for one like ``shared``.
    ///   - unixTime: For tests, which have no days to wait for a certificate to end.
    ///   - sessionTime: Likewise, for a session to, in nanoseconds from any time; and for a kept socket.
    ///   - keptSocketPatience: Likewise, which mustn't depend on how busy the machine is.
    package init(
        keepsSecrets: Bool, unixTime: @escaping @Sendable () -> Int = { Int(Timestamp.now.seconds) }, sessionTime: @escaping @Sendable () -> UInt64 = { SessionStore.time },
        keptSocketPatience: UInt64 = ProtocolRace.keptSocketPatience, keyLog: (@Sendable (_ line: RawSpan) -> Void)? = nil
    ) {
        self.keyLog = keyLog
        self.keptSocketPatience = keptSocketPatience
        self.sessionTime = sessionTime
        blockedDatagrams = BlockedDatagrams(time: sessionTime)
        self.keepsSecrets = keepsSecrets
        self.unixTime = unixTime
    }

    /// Forgets everything: secrets are cleared, and sockets closed. (Connections that are open may still leave new sessions, and their sockets.)
    public func removeAll() {
        let made = made.withLock { $0 }
        made.sessions?.removeAll()
        made.trust?.removeAll()
        made.identities?.removeAll()
        made.sockets?.closeAll()
        made.sharedSockets?.closeAll()
        blockedDatagrams.removeAll()
    }

    /// The sessions, and addresses' tokens, servers gave.
    private var sessions: SessionStore {
        made.withLock {
            let sessions = $0.sessions ?? SessionStore(time: sessionTime)
            $0.sessions = sessions
            return sessions
        }
    }

    /// The sockets of connections that are over.
    var sockets: SocketStore {
        made.withLock {
            let sockets = $0.sockets ?? SocketStore(time: sessionTime)
            $0.sockets = sockets
            return sockets
        }
    }

    /// The sockets that connections have in common.
    var sharedSockets: SharedSocketStore {
        made.withLock {
            let sockets = $0.sharedSockets ?? SharedSocketStore(time: sessionTime)
            $0.sharedSockets = sockets
            return sockets
        }
    }

    /// Closes the sockets that are kept, if that's what a new one needs.
    ///
    /// - Parameter error: Why there was none.
    /// - Returns: Whether it's worth another try.
    package func makesRoom(after error: Int32) -> Bool {
        guard error == EMFILE || error == ENFILE else { return false }
        let (kept, shared) = made.withLock { ($0.sockets, $0.sharedSockets) }
        let hasClosedKept = kept?.closeAll() ?? false, hasClosedShared = shared?.closeAll(isIdle: true) ?? false
        return hasClosedKept || hasClosedShared
    }

    /// The roots, and the lists.
    package var trust: SharedTrust {
        made.withLock {
            let trust = $0.trust ?? SharedTrust(time: sessionTime)
            $0.trust = trust
            return trust
        }
    }

    /// The client's own certificates and keys; `nil` if each client is to have its own.
    var identities: IdentityTable? {
        guard keepsSecrets else { return nil }
        return made.withLock {
            let identities = $0.identities ?? IdentityTable()
            $0.identities = identities
            return identities
        }
    }

    // MARK: - Sessions

    /// How many sessions there are, for tests.
    package var sessionCount: Int { made.withLock { $0.sessions }?.count ?? 0 }

    /// How many servers QUIC gets no answer from, for tests.
    package var blockedCount: Int { blockedDatagrams.count }

    /// How many sockets there are, for tests.
    package var socketCount: Int { made.withLock { $0.sockets }?.count ?? 0 }
    package var sharedSocketCount: Int { made.withLock { $0.sharedSockets }?.count ?? 0 }

    /// How many client certificates there are, with their keys, for tests.
    package var identityCount: Int { made.withLock { $0.identities }?.count ?? 0 }

    /// Where a connection for `route` puts what its server gives; `nil` if that isn't to be kept.
    func keeper(for route: Route) -> SessionKeeper? {
        made.withLock { $0.sockets }?.closeOld()
        made.withLock { $0.sharedSockets }?.closeOld()
        return keepsSecrets || !route.hasSecrets ? SessionKeeper(store: sessions, route: route) : nil
    }

    /// Offers the newest session for `route` that's still good, and whose certificates are. It's gone from here then: twice used, it would tell anyone who listens
    /// that the two connections are the same client's.
    func offer(for route: Route, in configuration: inout TLSClientConfiguration) -> ResumedSession? {
        guard keepsSecrets || !route.hasSecrets, let sessions = made.withLock({ $0.sessions }) else { return nil }
        while let ticket = sessions.take(for: route, as: configuration.identity?.certificateChain ?? []) {
            guard isTrusted(ticket, for: route) else { return nil }
            if configuration.resume(ticket, now: sessionTime()) { return ResumedSession(applicationProtocol: ticket.applicationProtocol) }
        }
        return nil
    }

    /// Where the session that ``offer(for:in:)`` would take next is from, if a request may go along with it over QUIC.
    func earlyOrigin(for route: Route) -> SessionOrigin? {
        guard keepsSecrets || !route.hasSecrets, let next = made.withLock({ $0.sessions })?.next(for: route), next.ticket.maximumEarlyDataByteCount > 0,
              isTrusted(next.ticket, for: route) else { return nil }
        return next.origin
    }

    /// Whether the certificates `ticket` was given with would be accepted now, by the roots, lists, and pinned key as they are: nobody asks about them on a connection resumed
    /// with it. If that can't be found out they wouldn't. (Where nobody asked, there's nothing to find out.)
    ///
    /// If they wouldn't, the route's other sessions with the same ones go as well. Those with others are left for later connections: a connection has one judgement here at
    /// most that's a refusal, as in its handshake, which goes on from there with the caller's deadline. (Neither can be interrupted.)
    private func isTrusted(_ ticket: TLSSessionTicket, for route: Route) -> Bool {
        guard let options = route.tls?.wrappedValue, let host = route.securedName else { return false }
        do throws(Connection.CertificateRefusal) {
            try options.checkPin(ticket.certificateChain)
            if options.verifies { try trust.verify(ticket.certificateChain, status: nil, host: host, options, unixTime: unixTime()) }
        } catch {
            made.withLock { $0.sessions }?.drop(route, givenWith: ticket.certificateChain)
            return false
        }
        return true
    }
}

extension Route {
    /// Whether it has what proves who the client is: to a proxy, or, with a certificate, to the server, for whom a session is as good as the certificate.
    var hasSecrets: Bool {
        tunnelCredentials != nil || !tunnelFields.isEmpty || socks?.credentials != nil || proxyTLS?.clientCertificate != nil || tls?.wrappedValue.clientCertificate != nil
    }
}

// MARK: - What's read from files

/// The files something is made from: it reads them, and knows them as they were before that. What changes meanwhile is read the next time.
struct SourceFiles {
    /// (`nil` for what wasn't there, or couldn't be read.)
    private var sources: [(path: [UInt8], version: FileIO.Version?)] = []

    /// The file's contents, or `nil` if it can't be read or has more than `limit` bytes.
    ///
    /// What isn't a file, such as a pipe, can be read only once, and counts as unchanged until it's gone or another is there.
    mutating func contents(of path: [UInt8], limit: Int = TrustedRoots.maximumCertificateByteCount) -> [UInt8]? {
        let file = try? FileDescriptorOwner(opening: path, O_RDONLY)
        guard let file else {
            sources.append((path, nil))
            return nil
        }
        sources.append((path, FileIO.version(file.descriptor, openedAt: path)))
        var contents: [UInt8] = []
        guard (try? FileIO.readAll(file.descriptor, limit: limit, into: &contents)) != nil else { return nil }
        return contents
    }

    /// Its entries' names: whatever comes, goes, or gets another name changes the folder.
    mutating func willList(_ path: [UInt8]) { sources.append((path, FileIO.version(path))) }

    /// Whether they're all still those files, with nothing written to them, nor changed about who may read them. (A `stat` each: 1 for the system's roots, some 140 for a folder
    /// of them.)
    var areUnchanged: Bool { sources.allSatisfy { FileIO.version($0.path) == $0.version } }
}

/// A few things made from files. Each is made once, by the first who needs it, and again when its files have changed. Only those who need the same one wait for that.
final class FileTable<Key: Equatable & Sendable, Value: Sendable>: Sendable {
    // (`@unchecked`: what changes is only used with the lock, an entry's with its own.)
    private final class Entry: Sendable {
        let key: Key
        let made = Mutex<(value: Value, files: SourceFiles, time: UInt64)?>(nil)

        init(_ key: Key) { self.key = key }
    }

    /// The last used at the end.
    private let entries = Mutex<[Entry]>([])
    /// The most kept.
    private let capacity: Int
    /// How long the files are taken to be as they were, in nanoseconds, and by which clock.
    private let interval: UInt64, clock: @Sendable () -> UInt64

    init(capacity: Int = 8, askingEvery interval: UInt64 = 0, clock: @escaping @Sendable () -> UInt64 = { 0 }) { (self.capacity, self.interval, self.clock) = (capacity, interval, clock) }

    /// - Parameter make: Makes it, and says which files it reads, each before it does. (It may take a tenth of a second: a key's password.)
    func value<Failure: Error>(for key: Key, _ make: (inout SourceFiles) throws(Failure) -> Value) throws(Failure) -> Value {
        let entry = entry(for: key), time = clock()
        let made = entry.made.withLock { $0 }
        if let made {
            if interval > 0, time >= made.time, time - made.time < interval { return made.value }
            // (Looked at without the lock: many connections may be made with the same.)
            if made.files.areUnchanged {
                // (What another thread may have made of other files meanwhile was made later than this.)
                if interval > 0 { entry.made.withLock { if let other = $0, other.time < time { $0!.time = time } } }
                return made.value
            }
        }
        return try entry.made.withLock { made throws(Failure) in
            // (Another thread may have made it meanwhile.)
            if let made, made.files.areUnchanged { return made.value }
            made = nil
            var files = SourceFiles()
            let value = try make(&files)
            made = (value, files, time)
            return value
        }
    }

    private func entry(for key: Key) -> Entry {
        entries.withLock { entries in
            if let index = entries.lastIndex(where: { $0.key == key }) {
                let entry = entries[index]
                if index < entries.count - 1 { entries.append(entries.remove(at: index)) }
                return entry
            }
            if entries.count == capacity { entries.removeFirst() }
            let entry = Entry(key)
            entries.append(entry)
            return entry
        }
    }

    func removeAll() {
        entries.withLock { $0 = [] }
    }

    var count: Int {
        entries.withLock { $0.count }
    }
}

/// Client certificates with their keys.
typealias IdentityTable = FileTable<ClientCertificate, TLSClientIdentity>

/// What certificates are checked by: a judge for each set of roots and lists, which several threads may ask at once.
package final class SharedTrust: Sendable {
    /// What a judge is made from.
    private struct Source: Equatable {
        let rootFiles: [[UInt8]], rootDirectories: [[UInt8]], revocationFile: [UInt8]?
        /// (Without macOS to ask, no roots at all are an error.)
        let asksSystem: Bool
    }

    /// (Whether the files have changed is asked once a second at most: of a folder of roots each connection asked about some 140.)
    private let judges: FileTable<Source, TrustedRoots.Judge>

    /// - Parameter time: What tells the seconds, in nanoseconds from any time.
    package init(time: @escaping @Sendable () -> UInt64 = { SessionStore.time }) { judges = FileTable(askingEvery: 1_000_000_000, clock: time) }

    @discardableResult
    package func verify(
        _ chain: [[UInt8]], status: [UInt8]?, host: [UInt8], _ options: TLSOptions, unixTime: Int = Int(Timestamp.now.seconds)
    ) throws(Connection.CertificateRefusal) -> VerifiedChain? {
        try TrustedRoots.verify(chain, status: status, host: host, options, by: judge(for: options), unixTime: unixTime)
    }

    /// What checks certificates by `options`' roots and lists.
    package func judge(for options: TLSOptions) throws(Connection.CertificateRefusal) -> TrustedRoots.Judge {
        let source = Source(rootFiles: options.rootFiles, rootDirectories: options.rootDirectories, revocationFile: options.revocationFile, asksSystem: options.asksSystem)
        return try judges.value(for: source) { files throws(Connection.CertificateRefusal) in try TrustedRoots.judge(for: options, reading: &files) }
    }

    func removeAll() { judges.removeAll() }
}
