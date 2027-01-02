public extension TransferOptions {
    /// What an app wants of its own backend, and an ``AsyncClient`` does unless told otherwise, where ``init()`` is what curl does: one connection for all requests, compressed answers, and an end to waiting.
    ///
    /// - Over TLS, HTTP/2 is offered (``TLSOptions/offersHTTP2``): requests side by side share a connection, and 20 at once take as long as one, not as three.
    /// - Bodies may come compressed (``RequestOptions/acceptsCompression``), and are given as they were before.
    /// - Ten seconds for connecting. An answer may take as long as it likes, but not say nothing for 60 seconds (``PacingOptions/minimumRate``), whoever's fault it is. (The time in which
    ///   a body's reader holds the server back doesn't count, and of an upload what the server has acknowledged does.) A request that's meant to wait for longer, a long poll, sets ``pacing`` anew.
    /// - The text of heads isn't made (``wantsHeadText``): fields are what's read.
    ///
    /// Two things are the caller's to decide. **Early data** (``sendsEarlyData``) saves another round trip where a session is known, but whoever records such a request can send it again:
    /// it's for backends that see to that. **Redirects** aren't followed unless ``redirects`` say so; one that turns a request into a GET then does so whatever its method is called.
    ///
    /// - Parameter http3: Whether the backend speaks HTTP/3: it's asked over QUIC first then, which takes a round trip less to connect, with TCP right behind where UDP doesn't get through. One that
    ///   doesn't costs each new connection a tenth of a second, until that's known.
    static func api(http3: Bool = false) -> TransferOptions {
        var options = TransferOptions()
        options.tls.offersHTTP2 = true
        if http3 { options.http3 = .preferred }
        options.request.acceptsCompression = true
        options.wantsHeadText = false
        options.connection.connectTimeout = .seconds(10)
        (options.pacing.minimumRate, options.pacing.slowSeconds) = (1, 60)
        options.redirects.dropsCustomMethod = true
        return options
    }
}
