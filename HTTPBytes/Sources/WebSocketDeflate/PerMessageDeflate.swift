public import WebSocket

/// Compression of messages (`permessage-deflate`, RFC 7692), as one end wants it, or as both have agreed.
///
/// A client offers it with its handshake, and looks at what the server made of it:
///
/// ```swift
/// let wanted = PerMessageDeflate()
/// var handshake = WebSocketClientHandshake(extensions: [wanted.offer])
/// …
/// if let agreed = try wanted.agreed(in: response) { deflate = WebSocketDeflate(agreed, role: .client, maximumMessageByteCount: …) }
/// ```
///
/// A server answers the client's offers:
///
/// ```swift
/// let agreed = PerMessageDeflate().answer(to: request)
/// try request.writeResponse(extensions: agreed.map { [$0.response] } ?? [], to: &writer)
/// ```
///
/// Both then give their connection ``WebSocketOptions/allowsCompressedMessages``.
///
/// Compressing what an attacker may have chosen part of together with a secret shows the secret by its size, whether it's encrypted or not (the CRIME attack; RFC 7692 §8):
/// don't, for such messages.
public struct PerMessageDeflate: Sendable, Hashable {
    static let name = "permessage-deflate"

    /// How hard messages are compressed, 1 (fastest) through 3. Only this end's business.
    public var level = 1
    /// Messages smaller than this are sent as they are. Only this end's business.
    public var minimumByteCount = 64
    /// Whether the client's messages may refer to earlier ones: smaller, for some 90 KB of memory at the client and 40 KB at the server for each connection.
    public var clientKeepsHistory = true
    /// The same for the server's.
    public var serverKeepsHistory = true
    /// How far back the client's messages may refer, as a power of two, 8 through 15.
    public var clientWindowBits = 15
    /// The same for the server's.
    public var serverWindowBits = 15
    /// Whether the client named a window for the server, which then has to be in the answer whatever its size (§7.1.2.1).
    private var namesServerWindow = false

    public init() {}

    /// Without history, for a server with many clients: compressing takes no memory for each of them.
    public static var withoutHistory: PerMessageDeflate {
        var result = PerMessageDeflate()
        (result.clientKeepsHistory, result.serverKeepsHistory) = (false, false)
        return result
    }

    // MARK: Offering

    /// What a client offers.
    public var offer: WebSocketExtension {
        checkWindows()
        // (That it understands `client_max_window_bits` it always says: a server with little memory asks for that.)
        return WebSocketExtension(Self.name, parameters(clientWindow: WebSocketExtension.Parameter("client_max_window_bits", clientWindowBits < 15 ? String(clientWindowBits) : nil)))
    }

    /// What a server answers to the offer this was agreed for.
    public var response: WebSocketExtension {
        WebSocketExtension(Self.name, parameters(clientWindow: clientWindowBits < 15 ? WebSocketExtension.Parameter("client_max_window_bits", String(clientWindowBits)) : nil))
    }

    private func parameters(clientWindow: WebSocketExtension.Parameter?) -> [WebSocketExtension.Parameter] {
        var result: [WebSocketExtension.Parameter] = []
        if !serverKeepsHistory { result.append(WebSocketExtension.Parameter("server_no_context_takeover")) }
        if !clientKeepsHistory { result.append(WebSocketExtension.Parameter("client_no_context_takeover")) }
        if serverWindowBits < 15 || namesServerWindow { result.append(WebSocketExtension.Parameter("server_max_window_bits", String(serverWindowBits))) }
        if let clientWindow { result.append(clientWindow) }
        return result
    }

    private func checkWindows() {
        precondition(8...15 ~= clientWindowBits && 8...15 ~= serverWindowBits, "a window has 8 to 15 bits")
    }

    // MARK: Agreeing

    /// For a client: what the server agreed to.
    ///
    /// - Returns: `nil` if it won't compress.
    /// - Throws: ``WebSocketUpgradeError/unofferedExtension`` for parameters nobody defined, or that don't answer ``offer`` (RFC 7692 §7.1): the connection has to be
    ///   closed.
    public func agreed(in response: WebSocketUpgradeResponse) throws(WebSocketUpgradeError) -> PerMessageDeflate? {
        guard let answer = response.extensions.first(where: { $0.name == Self.name }) else { return nil }
        guard let parameters = Parameters(answer, isOffer: false) else { throw .unofferedExtension }
        // Asked not to keep history, or to keep less, the server has to say that it does as asked.
        guard serverKeepsHistory || parameters.serverForgets, parameters.serverWindowBits ?? 15 <= serverWindowBits else { throw .unofferedExtension }
        // Nor may it allow the client more than the client said it would use (§7.1.2.2).
        guard parameters.clientWindowBits ?? clientWindowBits <= clientWindowBits else { throw .unofferedExtension }
        var result = self
        result.serverKeepsHistory = !parameters.serverForgets
        // (What the client does with its own is its own to say, unless the server wants less.)
        result.clientKeepsHistory = clientKeepsHistory && !parameters.clientForgets
        result.serverWindowBits = parameters.serverWindowBits ?? 15
        result.clientWindowBits = min(clientWindowBits, parameters.clientWindowBits ?? 15)
        return result
    }

    /// For a server: what comes of the client's offers, the first that can be had.
    ///
    /// - Returns: `nil` if there's none: messages go as they are.
    public func answer(to request: borrowing WebSocketUpgradeRequest) -> PerMessageDeflate? { answer(to: request.extensions) }

    func answer(to offers: [WebSocketExtension]) -> PerMessageDeflate? {
        checkWindows()
        for offer in offers where offer.name == Self.name {
            guard let parameters = Parameters(offer, isOffer: true) else { continue }
            var result = self
            result.serverKeepsHistory = serverKeepsHistory && !parameters.serverForgets
            result.clientKeepsHistory = clientKeepsHistory && !parameters.clientForgets
            result.serverWindowBits = min(serverWindowBits, parameters.serverWindowBits ?? 15)
            result.namesServerWindow = parameters.serverWindowBits != nil
            // A client that doesn't say it understands the parameter can't be told to keep less: it may use all 32 KB then.
            result.clientWindowBits = parameters.namesClientWindow ? min(clientWindowBits, parameters.clientWindowBits ?? 15) : 15
            return result
        }
        return nil
    }

    /// The parameters of an offer or an answer (RFC 7692 §7.1).
    private struct Parameters {
        var serverForgets = false, clientForgets = false, namesClientWindow = false
        var serverWindowBits: Int?, clientWindowBits: Int?

        /// `nil` for one nobody defined, one that's there twice, or one with a value it can't have.
        init?(_ offer: WebSocketExtension, isOffer: Bool) {
            for parameter in offer.parameters {
                switch parameter.name {
                case "server_no_context_takeover":
                    guard parameter.value == nil, !serverForgets else { return nil }
                    serverForgets = true
                case "client_no_context_takeover":
                    guard parameter.value == nil, !clientForgets else { return nil }
                    clientForgets = true
                case "server_max_window_bits":
                    guard serverWindowBits == nil, let value = parameter.value, let bits = Self.windowBits(value) else { return nil }
                    serverWindowBits = bits
                case "client_max_window_bits":
                    guard !namesClientWindow else { return nil }
                    namesClientWindow = true
                    // (Only an offer may leave the number out.)
                    if let value = parameter.value {
                        guard let bits = Self.windowBits(value) else { return nil }
                        clientWindowBits = bits
                    } else if !isOffer { return nil }
                default: return nil
                }
            }
        }

        /// 8 through 15, without a leading zero.
        private static func windowBits(_ text: String) -> Int? {
            guard text.utf8.first != 0x30, text.utf8.allSatisfy({ 0x30...0x39 ~= $0 }), let bits = Int(text), 8...15 ~= bits else { return nil }
            return bits
        }
    }
}
