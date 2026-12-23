/// A process of this machine, told from a later one with its ID by when it started: for files one process leaves that
/// another may clear away only once it has ended, as staging directories are (``Destination/sweepAbandoned(in:)``, whose
/// names carry the same marker).
public struct ProcessMarker: Hashable, Sendable {
    /// `HOST.PID.START`: fits in a file's name.
    public let name: String
    private let host: String
    private let pid: Int32
    private let start: UInt64

    /// This process.
    public static let current = ProcessMarker(name: StagingName.marker)!

    /// The one named `name`; `nil` if it's no marker.
    public init?(name: String) {
        let fields = name.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3, let pid = Int32(fields[1]), let start = UInt64(fields[2], radix: 16) else { return nil }
        self.name = name
        host = String(fields[0])
        self.pid = pid
        self.start = start
    }

    /// The process running with an ID; `nil` for none, or where the system doesn't say.
    public init?(runningWithID pid: Int32) {
        guard case let .running(start) = StagingName.state(of: pid) else { return nil }
        self.init(name: "\(StagingName.hostTag).\(pid).\(String(start, radix: 16))")
    }

    /// Whether it's known to have ended: another machine's, and one the system says nothing about, aren't.
    public var hasEnded: Bool {
        guard host == StagingName.hostTag else { return false }
        return switch StagingName.state(of: pid) {
        case .gone: true
        case let .running(start): start != self.start
        case .unknown: false
        }
    }
}
