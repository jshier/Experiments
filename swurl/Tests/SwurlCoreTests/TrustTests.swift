import SwurlCore
import Testing

struct TrustTests {
    /// macOS is asked about a server when no roots are named, or when told to: named roots are all that's trusted, and so is the
    /// system's file where there are revocation lists.
    @Test func whenSystemIsConsulted() {
        let path = Array("roots".utf8)
        #expect(TLSOptions().consultsSystem)
        let changes: [(consults: Bool, change: (inout TLSOptions) -> Void)] = [
            (false, { $0.rootFiles = [path] }), (false, { $0.rootDirectories = [path] }), (false, { $0.revocationFile = path }),
            (true, { $0.rootFiles = [path]; $0.asksSystem = true }), (true, { $0.rootDirectories = [path]; $0.asksSystem = true }),
        ]
        for (index, (consults, change)) in changes.enumerated() {
            var options = TLSOptions()
            change(&options)
            #expect(options.consultsSystem == consults, "change \(index)")
        }
    }
}
