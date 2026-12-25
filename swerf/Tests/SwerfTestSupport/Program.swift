import BytesTestSupport
import Darwin

/// The two programs.
package enum Programs {
    /// Homebrew's.
    package static let iperf3: String? = {
        let path = getenv("HOMEBREW_PREFIX").map { String(cString: $0) } ?? "/opt/homebrew"
        return access("\(path)/bin/iperf3", X_OK) == 0 ? "\(path)/bin/iperf3" : nil
    }()

    package static let swerf = Program.built("swerf", beside: #dsohandle)

    /// A program's name in what it says, made the same for both.
    package static func plain(_ text: String) -> String {
        text.replacing("iperf3: ", with: "swerf: ").replacing("Usage: iperf3 ", with: "Usage: swerf ").replacing("iperf3 --help", with: "swerf --help").replacing("iperf Done.", with: "swerf Done.")
    }
}
