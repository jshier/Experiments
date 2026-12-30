import Foundation
import HTTPBytes
import Security
import SwurlCore

/// A client that asks for one thing, for any number of tasks.
protocol Asker: Sendable {
    /// Whether an answer came. (Any other than a 200 by the right protocol is a mistake of this program's.)
    func ask() async -> Bool
}

struct Ours: Asker {
    let client: AsyncClient, url: HTTPURL, options: TransferOptions
    /// `nil` if any will do.
    let version: HTTPVersion?

    func ask() async -> Bool {
        do {
            let response = try await client.response(to: url, options)
            precondition(response.status.code == 200 && (version == nil || response.version == version), "\(response.status.code) by \(response.version)")
            return true
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            return false
        }
    }
}

/// URLSession with its defaults, but for the cache, and the servers' root.
final class Theirs: NSObject, Asker, URLSessionDelegate {
    private let session: URLSession, request: URLRequest

    init(_ url: String, root: String, isHTTP3: Bool, timeout: Double) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = timeout
        session = URLSession(configuration: configuration, delegate: Trust(root), delegateQueue: nil)
        var request = URLRequest(url: URL(string: url)!)
        request.assumesHTTP3Capable = isHTTP3
        self.request = request
    }

    deinit { session.invalidateAndCancel() }

    func ask() async -> Bool {
        guard let answer = try? await session.data(for: request) else { return false }
        precondition((answer.1 as? HTTPURLResponse)?.statusCode == 200)
        return true
    }

    private final class Trust: NSObject, URLSessionDelegate {
        private let root: SecCertificate

        init(_ path: String) {
            let text = try! String(contentsOfFile: path, encoding: .utf8)
            let base64 = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
            root = SecCertificateCreateWithData(nil, Data(base64Encoded: base64)! as CFData)!
        }

        func urlSession(_: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
            SecTrustSetAnchorCertificates(trust, [root] as CFArray)
            return SecTrustEvaluateWithError(trust, nil) ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
        }
    }
}
