#!/bin/bash
# Tools/frames (Instruments' os_signpost instrument; no attach prompt once approved): a SwiftUI window animating every
# frame has no hitches; the same window with its main thread stalled 60 ms once a second has one per stall, found by
# AppKit's update-cycle signposts and gated by --max-hitches; the app's own Frame signposts (here from a timer, as a
# display link stops while the display sleeps) give the same; bad usage exits 2. About 40 s.
set -u
tool="$(cd "$(dirname "$0")/.." && pwd)/frames"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-frames.XXXXXX")"
cleanup() {
    pkill -KILL -f "$work/animate-debuggable" 2>/dev/null
    rm -rf "$work"
}
trap cleanup EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }
value() { echo "$1" | awk -F'\t' -v k="$2" '$1 == k { print $2 }'; }

# A window (shown, not activated: accessory policy) whose TimelineView redraws a Canvas every frame. Arguments: the
# stall in ms once a second (0: none), and `timer` to emit Frame signposts from a 100 Hz timer instead of drawing.
cat > "$work/animate.swift" <<'EOF'
import AppKit
import os
import SwiftUI
let args = CommandLine.arguments
let stall = args.count > 1 ? Double(args[1]) ?? 0 : 0
let timerMode = args.count > 2 && args[2] == "timer"
let signposter = OSSignposter(subsystem: "dev.experiments.frames-check", category: "FrameTiming")
func spin(_ ms: Double) {
    let end = DispatchTime.now().uptimeNanoseconds + UInt64(ms * 1e6)
    while DispatchTime.now().uptimeNanoseconds < end {}
}
struct Moving: View {
    var body: some View {
        TimelineView(.animation) { context in
            Canvas { g, size in
                let t = context.date.timeIntervalSinceReferenceDate
                for i in 0 ..< 500 {
                    let p = Double(i) * 0.618
                    g.fill(Path(CGRect(x: (sin(t + p) * 0.5 + 0.5) * (size.width - 6),
                                       y: (cos(t * 0.7 + p) * 0.5 + 0.5) * (size.height - 6), width: 6, height: 6)),
                           with: .color(.blue))
                }
            }
        }
    }
}
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 400, height: 300), styleMask: [.titled],
                          backing: .buffered, defer: false)
    if timerMode {
        var last = DispatchTime.now().uptimeNanoseconds
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
            let now = DispatchTime.now().uptimeNanoseconds
            signposter.emitEvent("Frame", "interval_us=\(Int((now - last) / 1000)) target_us=\(10000)")
            last = now
        }
    } else {
        window.contentView = NSHostingView(rootView: Moving())
        window.orderFrontRegardless()
    }
    if stall > 0 { Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in spin(stall) } }
    app.run()
}
EOF
xcrun swiftc -O -o "$work/animate" "$work/animate.swift" 2> "$work/build.err" || { cat "$work/build.err"; exit 1; }

out="$("$tool" --seconds 4 --max-hitches 1 -- "$work/animate" 0 2> "$work/err")"
rc=$?
[[ $rc == 0 ]] || { echo "the tool's stderr:"; cat "$work/err"; echo "$out"; }
check "no stall: exit 0 under --max-hitches 1" "$rc" 0
check "no stall: frames counted" "$(value "$out" frames | perl -ne 'print $_ > 100 ? "yes" : "no"')" yes
check "no stall: p50 within 10% of the target" \
    "$(perl -e 'print abs($ARGV[0] / $ARGV[1] - 1) < 0.1 ? "yes" : "no"' "$(value "$out" p50_ms)" "$(value "$out" target_ms)")" yes

out="$("$tool" --seconds 4 --max-hitches 0 --list -- "$work/animate" 60 2> "$work/err")"
rc=$?
check "60 ms stalls: --max-hitches 0 fails, exit 1" "$rc/$(grep -c 'FAIL: .* more than --max-hitches 0' "$work/err")" "1/1"
check "60 ms stalls: two or more hitches over 2x" "$(value "$out" over_2x | perl -ne 'print $_ >= 2 ? "yes" : "no"')" yes
check "60 ms stalls: --list shows one of at least 55 ms" \
    "$(echo "$out" | sed -n '/^== hitches/,$p' | perl -F'\t' -lane 'print "yes" if $F[1] >= 55' | head -1)" yes

out="$("$tool" --seconds 4 --source signpost --subsystem dev.experiments.frames-check --list -- "$work/animate" 60 timer 2> "$work/err")"
rc=$?
[[ $rc == 0 ]] || { echo "the tool's stderr:"; cat "$work/err"; }
check "signpost source: exit 0" "$rc" 0
check "signpost source: the message's target" "$(value "$out" target_ms)" 10.00
check "signpost source: the stalls" "$(value "$out" over_2x | perl -ne 'print $_ >= 2 ? "yes" : "no"')" yes

for bad in "--source bogus" "--subsystem x" "--seconds 0" "--target-ms 0" "--max-hitches x" "--keep x.txt"; do
    # shellcheck disable=SC2086 # Split on purpose.
    "$tool" $bad -- "$work/animate" 0 > /dev/null 2>&1
    check "bad usage $bad: exit 2" "$?" 2
done
"$tool" --trace "$work/none.trace" > /dev/null 2>&1
check "--trace without --process: exit 2" "$?" 2
