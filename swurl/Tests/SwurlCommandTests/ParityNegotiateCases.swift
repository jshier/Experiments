import Darwin
import Foundation

/// `--negotiate` and what goes with it, by the tickets of a realm of the tests' own (Tests/Servers/kerberos): `user@SWURL.TEST`'s, for `HTTP` and `web` on localhost and `HTTP` on other.test.
///
/// A token is different each time, and a few bytes longer or shorter, but for the ticket in it, by which two are compared: the same ticket is the same service's. One that delegates has another, and is
/// twice as long.
extension Parity {
    static let realm = ProcessInfo.processInfo.environment["SWURL_KERBEROS_DIRECTORY"] ?? ""
    static let hasRealm = !realm.isEmpty && access("\(realm)/ready", F_OK) == 0
    private static let tickets = ["KRB5_CONFIG": "\(realm)/krb5.conf", "KRB5CCNAME": "FILE:\(realm)/cc"]
    private static let noTickets = ["KRB5_CONFIG": "\(realm)/krb5.conf", "KRB5CCNAME": "FILE:\(realm)/empty.cc"]

    static func judgingTokens(_ text: String) -> String {
        guard text.contains("Negotiate YI") else { return text }
        return text.replacing(#/Negotiate (YI[A-Za-z0-9+\/=]+)/#) { match in
            let token = Array(match.1.utf8)
            return "Negotiate {\(token.count > 1500 ? "delegating " : "")ticket \(String(decoding: token.dropFirst(120).prefix(400), as: UTF8.self))}"
        }
    }

    private static let asks = http("401 No", "WWW-Authenticate: Negotiate"), offersTwo = http("401 No", "WWW-Authenticate: Negotiate", "WWW-Authenticate: Basic realm=\"r\"")
    private static let url = "http://localhost:{p0}"

    static let negotiated: [Parity] = [
        Parity("--negotiate", "-sS --negotiate -u : \(url)/a \(url)/b", environment: tickets),
        Parity("--negotiate without -u", "-sS --negotiate \(url)/a", environment: tickets),
        Parity("--negotiate with a name and password", "-sS --negotiate -u a:b \(url)/a", environment: tickets),
        Parity("--negotiate, refused", "-sS --negotiate -u : -w %{http_code} \(url)/a", [answer(asks)], environment: tickets),
        Parity("--negotiate, an answer that's none", "-sS --negotiate -u : -w %{http_code} \(url)/a", [answer(http("401 No", "WWW-Authenticate: Negotiate oRQwEqADCgEC"))], environment: tickets),
        Parity("--negotiate -d", "-sS --negotiate -u : -d abc \(url)/a", environment: tickets),
        Parity("--negotiate -T -", "-sS --negotiate -u : -T - \(url)/a", input: bytes("abc"), environment: tickets),
        Parity("--negotiate -Z", "-sS -Z --parallel-max 1 --negotiate -u : \(url)/a \(url)/b", environment: tickets),
        Parity("--negotiate without a ticket", "-sS --negotiate -u : \(url)/a", [answer(asks)], environment: noTickets),
        Parity("--negotiate to an address", "-sS --negotiate -u : http://{0}/a", [answer(asks)], environment: tickets),
        Parity("--negotiate with one's own header", "-sS --negotiate -u : -H Authorization:x \(url)/a", environment: tickets),
        Parity("--negotiate -H Host", "-sS --negotiate -u : -H Host:other.test \(url)/a", environment: tickets),
        Parity("--negotiate -L", "-sSL --negotiate -u : \(url)/a", [answer(redirect(302, "/b"), http())], environment: tickets),
        Parity("--negotiate -L elsewhere", "-sSL --negotiate -u : --resolve other.test:{p1}:127.0.0.1 \(url)/a", [answer(redirect(302, "http://other.test:{p1}/b"))], [answer(http())], environment: tickets),
        Parity("--negotiate -L to another port", "-sSL --negotiate -u : \(url)/a", [answer(redirect(302, "http://localhost:{p1}/b"))], [answer(http())], environment: tickets),
        Parity("--negotiate --location-trusted", "-sSL --location-trusted --negotiate -u : --resolve other.test:{p1}:127.0.0.1 \(url)/a", [answer(redirect(302, "http://other.test:{p1}/b"))], [answer(http())],
               environment: tickets),
        Parity("--negotiate, then --next without", "-sS --negotiate -u : \(url)/a --next -sS \(url)/b", environment: tickets),
        Parity("without, then --next --negotiate", "-sS \(url)/a --next -sS --negotiate -u : \(url)/b", environment: tickets),
        Parity("--negotiate, then --next without, -Z", "-sS -Z --parallel-max 1 --negotiate -u : \(url)/a --next -sS \(url)/b", environment: tickets),
        Parity("--proxy-negotiate, then --next without", "-sS --proxy-negotiate -U : -x \(url) http://a.test/a --next -sS -x \(url) http://a.test/b", environment: tickets),
        Parity("--negotiate, ws:", "-sS --negotiate -u : ws://localhost:{p0}/a", [[.readRequest, .openWebSocket(message("x")), .close]], environment: tickets),
        Parity("--service-name", "-sS --negotiate -u : --service-name web \(url)/a", environment: tickets),
        Parity("--service-name, unknown", "-sS --negotiate -u : --service-name ftp \(url)/a", environment: tickets),
        Parity("--delegation always", "-sS --negotiate -u : --delegation ALWAYS \(url)/a", environment: tickets),
        Parity("--delegation policy", "-sS --negotiate -u : --delegation policy \(url)/a", environment: tickets),
        Parity("--delegation, unknown", "-s --no-progress-meter --negotiate -u : --delegation x \(url)/a", environment: tickets),
        Parity("--anyauth, Negotiate alone", "-sS --anyauth -u : \(url)/a", [answer(asks, http())], environment: tickets),
        Parity("--anyauth, Negotiate and Basic", "-sS --anyauth -u a:b \(url)/a", [answer(offersTwo, http())], environment: tickets),
        Parity("--anyauth, Negotiate and Basic, without a ticket", "-sS --anyauth -u a:b \(url)/a", [answer(offersTwo, http())], environment: noTickets),
        Parity("--negotiate --basic, Basic alone", "-sS --negotiate --basic -u a:b \(url)/a", [answer(http("401 No", "WWW-Authenticate: Basic realm=\"r\""), http())], environment: tickets),
        Parity("--proxy-negotiate", "-sS --proxy-negotiate -U : -x \(url) http://a.test/a http://b.test/b", environment: tickets),
        Parity("--proxy-negotiate to an address", "-sS --proxy-negotiate -U : -x http://{0} http://a.test/a", environment: tickets),
        Parity("--proxy-negotiate -p", "-sS --proxy-negotiate -U : -p -x \(url) http://a.test/a", [[.readRequest, .send(bytes("HTTP/1.1 200 Go\r\n\r\n"))] + answer(http())], environment: tickets),
        Parity("--proxy-negotiate -p, refused", "-sS --proxy-negotiate -U : -p -x \(url) http://a.test/a", [answer(http("407 No", "Proxy-Authenticate: Negotiate"))], environment: tickets),
        Parity("--proxy-service-name", "-sS --proxy-negotiate -U : --proxy-service-name web --service-name ftp -x \(url) http://a.test/a", environment: tickets),
        Parity("--proxy-anyauth, Negotiate", "-sS --proxy-anyauth -U : -x \(url) http://a.test/a", [answer(http("407 No", "Proxy-Authenticate: Negotiate"), http())], environment: tickets),
        // (What the server wants is never told by what a proxy says, nor the other way round.)
        Parity("--negotiate, and a proxy's 401", "-sS --negotiate -u : -p -x \(url) http://a.test/a", [answer(http("401 No", "WWW-Authenticate: Negotiate"))], environment: tickets),
        Parity("--negotiate and --proxy-negotiate", "-sS --negotiate -u : --proxy-negotiate -U : --resolve other.test:80:127.0.0.1 -x \(url) http://other.test/a", environment: tickets),
    ]
}
