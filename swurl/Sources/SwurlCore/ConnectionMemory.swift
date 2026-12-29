internal import Bytes
internal import BytesSockets
internal import BytesTLS
internal import HTTP2
internal import HTTP3

// A connection's bytes on their way need three buffers of 64 KB with TLS, and most connections that are kept, or wait for a message, have no bytes at all. So the
// buffers are there while they're used, and whatever fills one sees that it has room: a loop and a client lend them (`SpareBuffers`), and one connection alone frees
// them a while after they were first used (and takes them again if it's still busy: once in five seconds that's nothing).

extension ByteBuffer {
    /// Has room for `byteCount` bytes, if it has none at all: receiving into no room would look like the end.
    @inline(__always)
    mutating func ensureRoom(_ byteCount: Int) { if capacity == 0 { self = ByteBuffer(capacity: byteCount) } }

    /// Frees its memory, if nothing is in it.
    mutating func releaseMemory() { if isEmpty, capacity > 0 { self = ByteBuffer(capacity: 0) } }
}

extension Connection {
    /// Gives TLS's buffers and an HTTP/2 tunnel's to `spares`, the empty ones; `errno` stays. (``received`` is the caller's to lend: a loop has one for all.)
    func giveMemory(to spares: inout SpareBuffers) {
        if let tunnel {
            spares.give(&tunnel.wire)
            spares.give(&tunnel.frames)
        }
        if let tls { Self.give(tls, to: &spares) }
        if let proxyTLS { Self.give(proxyTLS, to: &spares) }
    }

    /// Takes what it hasn't got of them, before it's used.
    func takeMemory(from spares: inout SpareBuffers) {
        if let tunnel {
            // (Without it each makes room of its own: opening records does so for the one, writing frames for the other.)
            if tunnel.wire.capacity == 0 { tunnel.wire = spares.take(Self.encryptedCapacity) }
            if tunnel.frames.capacity == 0 { tunnel.frames = spares.take(Self.outgoingCapacity) }
        }
        if let tls { Self.take(tls, from: &spares) }
        if let proxyTLS { Self.take(proxyTLS, from: &spares) }
    }

    private static func give(_ state: SecureState, to spares: inout SpareBuffers) {
        spares.give(&state.encrypted)
        // (An upload's are larger, and its own until it's over.)
        if !state.isUploading { spares.give(&state.outgoing) }
    }

    private static func take(_ state: SecureState, from spares: inout SpareBuffers) {
        if state.encrypted.capacity == 0 { state.encrypted = spares.take(encryptedCapacity) }
        if state.outgoing.capacity == 0 { state.outgoing = spares.take(outgoingCapacity) }
    }

    /// The room there is for what's on its way, besides ``received``: for tests.
    var transitByteCount: Int {
        [tls, proxyTLS].reduce((tunnel?.wire.capacity ?? 0) + (tunnel?.frames.capacity ?? 0)) { $0 + ($1.map { $0.encrypted.capacity + $0.outgoing.capacity } ?? 0) }
    }

    /// Frees what's empty: nothing has come or gone for a while.
    func releaseMemory() {
        received.releaseMemory()
        tunnel?.wire.releaseMemory()
        tunnel?.frames.releaseMemory()
        tunnel?.connection.releaseMemory()
        for state in [tls, proxyTLS] {
            guard let state else { continue }
            state.encrypted.releaseMemory()
            if !state.isUploading { state.outgoing.releaseMemory() }
            state.session.releaseMemory()
        }
        http2?.connection.releaseMemory()
        http3?.connection.releaseMemory()
        http3?.session.releaseMemory()
    }
}
