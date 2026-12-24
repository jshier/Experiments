import HTTP3
import Testing

/// Requests that go by an earlier connection's settings (RFC 9114, 7.2.4.2).
struct RememberedSettingsTests {
    private static func remembered() -> HTTP3Settings {
        var settings = HTTP3Settings()
        (settings.qpackMaxTableCapacity, settings.qpackBlockedStreams, settings.maxFieldSectionSize) = (4096, 10, 1000)
        (settings.enableConnectProtocol, settings.h3Datagram) = (true, true)
        return settings
    }

    /// The server's settings: `nil` leaves one out.
    private static func opening(_ changes: [UInt64: UInt64?] = [:]) -> Delivery {
        var settings: [UInt64: UInt64] = [1: 4096, 7: 10, 6: 1000, 8: 1, 0x33: 1]
        for (id, value) in changes { settings[id] = value }
        let pairs = settings.flatMap { id, value in [UInt8(id), 0x40 | UInt8(value >> 8), UInt8(truncatingIfNeeded: value)] }
        return Delivery(stream: 3, bytes: [0] + h3frame(4, pairs))
    }

    @Test func limitsRequests() {
        var client = ClientHarness()
        client.connection.rememberSettings(Self.remembered())
        #expect(client.connection.hasPeerSettings == false && client.connection.peerSettings == Self.remembered())
        #expect(throws: HTTP3OpenStreamError.self) { try client.request(fields: [("a", String(repeating: "a", count: 1000))]) }
        client.connection.forgetSettings()
        #expect(client.connection.peerSettings == HTTP3Settings())
    }

    @Test(arguments: [(1, 4095), (1, 4097), (1, nil), (7, 9), (7, nil), (6, 999), (8, 0), (8, nil), (0x33, 0), (0x33, nil)] as [(UInt64, UInt64?)])
    func reduced(id: UInt64, value: UInt64?) throws {
        for isForgotten in [false, true] {
            var client = ClientHarness()
            client.connection.rememberSettings(Self.remembered())
            try client.request()
            if isForgotten { client.connection.forgetSettings() }
            client.receive([Self.opening([id: value])])
            #expect(client.connection.failure == (isForgotten ? nil : .connection(.settingsError)))
        }
    }

    /// The same, more, and no limit where there was one.
    @Test(arguments: [[:], [7: 11, 6: 1001], [6: nil]] as [[UInt64: UInt64?]]) func kept(changes: [UInt64: UInt64?]) throws {
        var client = ClientHarness()
        client.connection.rememberSettings(Self.remembered())
        try client.request()
        client.receive([Self.opening(changes)])
        #expect(client.connection.failure == nil && client.connection.hasPeerSettings == true)
    }
}
