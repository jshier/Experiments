import BytesTestSupport
import Foundation
import SwerfCommand
import SwerfTestSupport
import Testing

/// Command lines that neither program takes: the same words, and the same exit code.
struct ParameterErrorTests {
    private static let commands: [String] = [
        // No role, or too many.
        "", "-u", "-t 5", "-s -c x", "-c x -s", "-c", "-c x -c y", "-D", "-1", "-V", "-J",
        // Ports.
        "-c 127.0.0.1 -p 99999", "-c x -p 0", "-c x -p -1", "-c x -p abc", "-s -p 65536", "-c x --cport 0", "-c x --cport 70000",
        // Units, rates, bursts.
        "-c x -b 5x", "-c x -b 5M/0", "-c x -b 5M/1001", "-c x -b /5x", "-c x -n 5q", "-c x -k 1z", "-c x -l 1y", "-c x --fq-rate 7w", "-c x --pacing-timer 1x", "-c x -w 5h",
        "-c x --connect-timeout 5x", "-s --server-bitrate-limit 5x", "-s --server-bitrate-limit 5M/100", "-s --server-bitrate-limit 5M/0.01", "-c x -b ''", "-c x -n ''",
        // Numbers out of range.
        "-c x -t -1", "-c x -t 86401", "-c x -t 99999999999", "-c x -P 200", "-c x -P 0", "-c x -P -5", "-c x -P abc", "-c x -l 99999999", "-c x -l 1048577", "-c x -u -l 5",
        "-c x -u -l 65508", "-c x -u -l 2M", "-c x -i 100", "-c x -i 0.05", "-c x -i -1", "-c x -w 9G", "-c x -w 513M", "-c x -M 99999", "-c x -M -1", "-c x -O 700", "-c x -O -1",
        "-c x -S 300", "-c x -S -1", "-c x -S foo", "-c x -S 0x100", "-c x --dscp foo", "-c x --dscp 64", "-c x --dscp -1", "-c x --dscp 5x", "-c x --dscp ''",
        "-c x --rcv-timeout 5 -R", "-c x --rcv-timeout 99999999 -R", "-s --idle-timeout 0", "-s --idle-timeout 86401", "-s --time-skew-threshold 0", "-s --server-max-duration 86401",
        "-s --server-max-duration -1", "-s --gsro", "-c x -f z", "-c x -f ''",
        // Of the other role.
        "-s -t 5", "-s -R", "-s -u", "-s -b 5", "-s -n 5", "-s -k 5", "-s -l 5", "-s -P 2", "-s --bidir", "-s -w 5", "-s -M 500", "-s -N", "-s -S 5", "-s -Z", "-s -O 1", "-s -T x",
        "-s --extra-data x", "-s --get-server-output", "-s --udp-counters-64bit", "-s --repeating-payload", "-s --dont-fragment", "-s --username x", "-s --rsa-public-key-path x",
        "-s --connect-timeout 5", "-s --fq-rate 5", "-s --no-fq-socket-pacing", "-s --pacing-timer 5", "-s --skip-rx-copy", "-s --dscp 5",
        "-c x -D", "-c x -1", "-c x --idle-timeout 5", "-c x --server-bitrate-limit 5", "-c x --server-max-duration 5", "-c x --rsa-private-key-path x", "-c x --authorized-users-path x",
        "-c x --time-skew-threshold 5", "-c x --use-pkcs1-padding", "-c x -I x -1",
        // What doesn't go together.
        "-c x -R --bidir", "-c x --bidir -R", "-c x -n 5 -t 5", "-c x -t 5 -k 5", "-c x -n 5 -k 5", "-c x -u -F /dev/null", "-c x --rcv-timeout 500", "-c x --skip-rx-copy -R",
        "-c x --skip-rx-copy", "-c x --skip-rx-copy --bidir",
        // Of several, the first.
        "-c x -P 200 -t -1", "-c x -t -1 -P 200", "-c x -b 5x --bogus", "-c x --bogus -b 5x", "-c x -t -1 --help", "-s -t 5 -p 0", "-c x -A 1 -p 0", "-c x -P 200 -A 1",
        // What isn't there.
        "--bogus", "-c x --bogus=5", "-q", "-c x -uq", "-c x -Rq5", "-t", "-c x -t", "-c x --time", "-c x -P", "-c x --length", "--bi", "-c x --p 5", "-c x --server-b 5x", "-c x --re", "-c x --json-",
        "-c x --udp=5", "-c x --reverse=", "-c x -A 1", "-c x -C cubic", "-c x --congestion cubic", "-c x --affinity 1", "-c x -L 5", "-c x --flowlabel 5", "-m", "-c x -m", "-c x --sctp", "-c x --nstreams 5",
        "-c x --cntl-ka", "-c x --cntl-ka=1/2/3", "-c x --snd-timeout 5", "-c x --mptcp", "-c x -A", "-c x -L", "-c x --", "x y z",
        // Authentication.
        "-c x --username x", "-c x --rsa-public-key-path /nope", "-c x --username x --rsa-public-key-path /nope", "-s --rsa-private-key-path /nope", "-s --authorized-users-path /nope",
        "-s --rsa-private-key-path /nope --authorized-users-path /nope", "-s --rsa-private-key-path /nope --authorized-users-path /dev/null",
        // What fails before a test.
        "-c 127.0.0.1 -F /nope/nope -p 1", "-c 127.0.0.1 -p 1", "-c 127.0.0.1 -p 1 -u", "-c no.such.name.invalid", "-c x --logfile /nope/nope", "-s -I /nope/nope", "-c 127.0.0.1 -p 1 -J", "-s -B 1.2.3.4",
        "-c 127.0.0.1 -p 1 -B 1.2.3.4", "-c 127.0.0.1 -p 1 --bind-dev nope0", "-c ::1 -4", "-c 127.0.0.1 -6",
    ]

    private static func split(_ command: String) -> [String] { command.split(separator: " ").map { $0 == "''" ? "" : String($0) } }

    /// Numbers that aren't the same twice in a report as JSON: times, and what the system gives.
    private static func plain(_ text: String) -> String {
        // (OpenSSL's own line, before iperf3's.)
        var text = Programs.plain(text.replacing(#/iperf3: error:[0-9A-F]+:.*\n\n/#, with: ""))
        guard text.hasPrefix("{") else { return text }
        text = text.replacing(#/"version":\s*"[^"]*"/#, with: "\"version\"").replacing(#/"system_info":\s*"[^"]*"/#, with: "\"system_info\"")
        return text.replacing(#/\s+/#, with: " ")
    }

    @Test(.enabled(if: Programs.iperf3 != nil, "needs iperf3 (brew install iperf3)"), arguments: commands) func `the same words`(command: String) throws {
        let arguments = Self.split(command)
        let iperf3 = try Program.run(#require(Programs.iperf3), arguments), swerf = try Program.run(#require(Programs.swerf), arguments)
        #expect(swerf.exitCode == iperf3.exitCode && iperf3.exitCode != Program.hung)
        #expect(Self.plain(swerf.errors) == Self.plain(iperf3.errors))
        #expect(Self.plain(swerf.output) == Self.plain(iperf3.output))
    }

    @Test func `help and version`() throws {
        let program = try #require(Programs.swerf)
        for arguments in [["-h"], ["--help"], ["--he"], ["-c", "x", "-h", "--bogus"]] {
            let result = try Program.run(program, arguments)
            #expect(result.exitCode == 0 && result.errors.isEmpty && result.output.hasPrefix("Usage: swerf [-s|-c host] [options]"))
        }
        for arguments in [["-v"], ["--version"], ["-uv"], ["-V", "-J", "-v"]] {
            let result = try Program.run(program, arguments)
            #expect(result.exitCode == 0 && result.errors.isEmpty && result.output.hasPrefix("swerf \(SwerfVersion.version) (\(SwerfVersion.build)) iperf 3."))
        }
    }

    /// swerf's own options.
    @Test func `threads and batches`() throws {
        let program = try #require(Programs.swerf)
        for (arguments, message) in [
            (["-c", "x", "--threads", "0"], "invalid number of threads (min = 1, max = 128)"), (["-c", "x", "--threads", "129"], "invalid number of threads (min = 1, max = 128)"),
            (["-c", "x", "--batch", "65"], "invalid number of datagrams in a call (min = 1, max = 64)"),
        ] {
            let result = try Program.run(program, arguments)
            #expect(result.exitCode == 1 && result.errors.hasPrefix("swerf: parameter error - \(message)\n"))
        }
    }
}
