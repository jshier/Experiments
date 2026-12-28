import Bytes
import BytesCrypto

// What a handshake needs until it's over, and a connection not any more: about 4 KB with the record layer's part, on the heap, cleared and freed when the driver
// has the keys. A connection that's open for hours has the rest.

/// What a handshake works with until it's over. Nothing in it is read after that.
///
/// (`package`, for the reason `TLSKeyShares` is.)
package struct TLSHandshakeWork: ~Copyable, Sendable {
    /// (Kilobytes, asked at every step.)
    private let staysInPlace = StaysInPlace()

    let configuration: TLSClientConfiguration
    /// legacy_session_id: 32 random bytes over TCP (the compatibility mode of RFC 8446, D.4), empty in QUIC.
    let sessionID: TLSSessionID
    /// The first ClientHello, until the suite it has to be hashed with is known.
    var clientHello: [UInt8]
    /// The extension types the ClientHello has: a server may answer only those.
    let offeredExtensions: TLSExtensionTypes
    /// The ticket the last ClientHello offers.
    var ticketOffer: TLSTicketOffer?
    /// The TLS 1.2 session it offers instead.
    var session12: TLSSessionTicket?
    /// The early data the ClientHello offers; nil again after a HelloRetryRequest, which refuses it.
    var earlyData: TLSEarlyData?

    /// The last ClientHello's shares.
    var shares: TLSKeyShares
    /// The suite of the HelloRetryRequest, if there was one: ServerHello must keep to it. (Its group too, which having
    /// that group's key only sees to.)
    var retrySuite: TLSCipherSuite?
    /// A test's second ClientHello, and the key of its P-256 share.
    var fixedRetryHello: [UInt8]?
    var fixedRetryKey: P256.PrivateKey?

    var transcript: TLSTranscript?
    /// The secrets it has, together: cleared when they've served, and when it goes, however far it got.
    var secrets = SecretCell(TLSHandshakeSecrets())

    /// What a TLS 1.2 handshake keeps, once the server has chosen it.
    var tls12: TLS12Handshake?

    /// Whether the server asked for a certificate, and the signature schemes it takes.
    var certificateRequested = false
    var acceptedSchemes: [UInt16] = []

    init(
        _ configuration: TLSClientConfiguration, sessionID: TLSSessionID, clientHello: [UInt8], _ offeredExtensions: TLSExtensionTypes,
        _ ticketOffer: TLSTicketOffer?, _ session12: TLSSessionTicket?, _ earlyData: TLSEarlyData?, _ shares: consuming TLSKeyShares
    ) {
        self.configuration = configuration
        self.sessionID = sessionID
        self.clientHello = clientHello
        self.offeredExtensions = offeredExtensions
        self.ticketOffer = ticketOffer
        self.session12 = session12
        self.earlyData = earlyData
        self.shares = shares
    }
}

/// The record layer's part of it.
package struct TLSHandshakeRecords: ~Copyable, Sendable {
    /// Opens the server's handshake records, from ServerHello to its Finished.
    var opener = SecretCell<TLSRecordProtection?>(nil)
    /// What sealed the early data, until its end is sent. (How much there was: `sentEarlyDataByteCount`.)
    var earlyProtection = SecretCell<TLSRecordProtection?>(nil)
    /// Opens a TLS 1.2 server's Finished; then `TLS12Records`' opener goes on from it.
    var reading12 = SecretCell<TLS12RecordProtection?>(nil)
}

/// A session ID: up to 32 bytes.
struct TLSSessionID: BitwiseCopyable {
    private var storage = InlineArray<32, UInt8>(repeating: 0)
    private var byteCount: UInt8 = 0

    init() {}

    init(_ bytes: RawSpan) {
        precondition(bytes.byteCount <= 32, "A session ID's length")
        var span = storage.mutableSpan
        span.copyBytes(from: bytes, toByteOffset: 0)
        byteCount = UInt8(bytes.byteCount)
    }

    var isEmpty: Bool { byteCount == 0 }

    var bytes: RawSpan {
        @_lifetime(borrow self) get { storage.span.bytes.extracting(first: Int(byteCount)) }
    }
}

/// The types of a message's extensions.
struct TLSExtensionTypes: BitwiseCopyable {
    private var types = InlineArray<24, UInt16>(repeating: 0)
    private var count = 0

    /// - Precondition: There's room: a ClientHello of this side's has fourteen at most.
    mutating func append(_ type: UInt16) {
        types[count] = type
        count += 1
    }

    func contains(_ type: UInt16) -> Bool {
        for index in 0..<count where types[index] == type { return true }
        return false
    }
}

package extension TLSClientConnection {
    /// What the handshake has on the heap, empty once it's over: for tests that look for secrets in it, while it has it.
    var handshakeMemory: [UnsafeRawBufferPointer] { unsafe [handshake.work.memory, handshakeRecords.memory].filter { unsafe !$0.isEmpty } }
}

/// The working state by its own names, for the messages' code.
///
/// - Precondition: The handshake isn't over: `work` is there.
///
/// (What's changed in many places is changed in `work` itself: where an accessor isn't inlined, its coroutine's frame is an allocation each time.)
extension TLSClientHandshake {
    var configuration: TLSClientConfiguration {
        @inline(__always) _read { yield work.value.configuration }
    }

    var sessionID: TLSSessionID {
        @inline(__always) _read { yield work.value.sessionID }
    }

    var clientHello: [UInt8] {
        @inline(__always) _read { yield work.value.clientHello }
        @inline(__always) _modify { yield &work.value.clientHello }
    }

    var offeredExtensions: TLSExtensionTypes {
        @inline(__always) _read { yield work.value.offeredExtensions }
    }

    var ticketOffer: TLSTicketOffer? {
        @inline(__always) _read { yield work.value.ticketOffer }
        @inline(__always) _modify { yield &work.value.ticketOffer }
    }

    var session12: TLSSessionTicket? {
        @inline(__always) _read { yield work.value.session12 }
        @inline(__always) _modify { yield &work.value.session12 }
    }

    var earlyData: TLSEarlyData? {
        @inline(__always) _read { yield work.value.earlyData }
        @inline(__always) _modify { yield &work.value.earlyData }
    }

    var shares: TLSKeyShares {
        @inline(__always) _read { yield work.value.shares }
        @inline(__always) _modify { yield &work.value.shares }
    }

    var retrySuite: TLSCipherSuite? {
        @inline(__always) _read { yield work.value.retrySuite }
        @inline(__always) _modify { yield &work.value.retrySuite }
    }

    var fixedRetryHello: [UInt8]? {
        @inline(__always) _read { yield work.value.fixedRetryHello }
        @inline(__always) _modify { yield &work.value.fixedRetryHello }
    }

    var fixedRetryKey: P256.PrivateKey? {
        @inline(__always) _read { yield work.value.fixedRetryKey }
        @inline(__always) _modify { yield &work.value.fixedRetryKey }
    }

    var transcript: TLSTranscript? {
        @inline(__always) _read { yield work.value.transcript }
    }

    var secrets: SecretCell<TLSHandshakeSecrets> {
        @inline(__always) _read { yield work.value.secrets }
        @inline(__always) _modify { yield &work.value.secrets }
    }

    var tls12: TLS12Handshake? {
        @inline(__always) _read { yield work.value.tls12 }
    }

    var certificateRequested: Bool {
        @inline(__always) _read { yield work.value.certificateRequested }
        @inline(__always) _modify { yield &work.value.certificateRequested }
    }

    var acceptedSchemes: [UInt16] {
        @inline(__always) _read { yield work.value.acceptedSchemes }
        @inline(__always) _modify { yield &work.value.acceptedSchemes }
    }
}
