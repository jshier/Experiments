// Requests sent as early data (0-RTT) go by the settings the server had on the connection before (RFC 9114, 7.2.4.2).

public extension HTTP3ClientConnection {
    /// Goes by settings a server sent on an earlier connection until those of this one arrive, as a request in early data has to. They're ``peerSettings`` until then
    /// (while ``hasPeerSettings`` is still `false`), and a server whose new ones allow less has broken the protocol: H3_SETTINGS_ERROR.
    ///
    /// Without them, though the server has sent some before, nothing is checked.
    mutating func rememberSettings(_ settings: HTTP3Settings) {
        precondition(!hasPeerSettings && streamCount == 0, "Remembered too late")
        peerSettings = settings
        // (A session is never made in early data.)
        peerSettings.webTransport = HTTP3WebTransportSettings()
        rememberedSettings = peerSettings
    }

    /// The server took no early data: it's bound by nothing it said before.
    mutating func forgetSettings() {
        guard rememberedSettings != nil, !hasPeerSettings else { return }
        peerSettings = HTTP3Settings()
        rememberedSettings = nil
    }
}

extension HTTP3Settings {
    /// Whether what was done by `other` is still allowed.
    func allows(_ other: Self) -> Bool {
        // (QPACK: a table that was there has to stay as it was, RFC 9204, 3.2.3.)
        (other.qpackMaxTableCapacity == 0 || qpackMaxTableCapacity == other.qpackMaxTableCapacity)
            && qpackBlockedStreams >= other.qpackBlockedStreams
            && maxFieldSectionSize ?? .max >= other.maxFieldSectionSize ?? .max
            && (enableConnectProtocol || !other.enableConnectProtocol)
            && (h3Datagram || !other.h3Datagram)
    }
}
