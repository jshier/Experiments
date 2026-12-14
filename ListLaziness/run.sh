#!/bin/bash
# Builds ListLaziness and runs each mode's scripted steps, printing what List read per step:
#   ./run.sh [--ios] [--lazy none|indices|ids] [--capturing] [MODE...]
#   ./run.sh [--ios] --checks    LazyRows' value semantics, laziness, and Observation checks (no UI)
#       modes: list forEach forEachKeyPath forEachMixed lazyVStack (default: all)
# --ios runs on a booted iPhone simulator instead of macOS; --lazy wraps the items in LazyRows (by position, or from a
# separate id collection); --capturing builds rows with closures that capture. Builds go to .build/DerivedData.
set -u
cd "$(dirname "$0")" || exit 2

platform=macos lazy=none capturing=NO checks=0 modes=()
while [ $# -gt 0 ]; do
    case $1 in
        --ios) platform=ios ;;
        --lazy) lazy=${2:?--lazy needs none, indices, or ids}; shift ;;
        --capturing) capturing=YES ;;
        --checks) checks=1 ;;
        -h|--help) sed -n '2,7p' "$0" | cut -c3-; exit 0 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) modes+=("$1") ;;
    esac
    shift
done
[ ${#modes[@]} -gt 0 ] || modes=(list forEach forEachKeyPath forEachMixed lazyVStack)

DERIVED="$PWD/.build/DerivedData"
if [ $platform = ios ]; then
    device=$(xcrun simctl list devices booted --json | jq -r '[.devices[][] | select(.name | startswith("iPhone"))][0].udid // empty')
    [ -n "$device" ] || { echo "boot an iPhone simulator first" >&2; exit 2; }
    destination="platform=iOS Simulator,id=$device" products=Debug-iphonesimulator
else
    destination="platform=macOS" products=Debug
fi

xcodebuild build -project ListLaziness.xcodeproj -scheme ListLaziness -configuration Debug \
    -destination "$destination" -derivedDataPath "$DERIVED" -quiet 2>&1 | grep -v IDERunDestination
[ "${PIPESTATUS[0]}" = 0 ] || exit 1
APP="$DERIVED/Build/Products/$products/ListLaziness.app"

if [ $platform = ios ]; then
    xcrun simctl install "$device" "$APP" || exit 1
fi
if [ $checks = 1 ]; then
    if [ $platform = ios ]; then
        # simctl launch doesn't return the app's exit status: the checks' last line says whether all passed.
        output=$(gtimeout 60 xcrun simctl launch --console-pty --terminate-running-process "$device" \
            com.example.experiments.ListLaziness -Checks YES 2>/dev/null | tr -d '\r' | grep -v '^com\.example')
        echo "$output"
        grep -q -x 'all checks passed' <<< "$output"
        exit $?
    fi
    exec "$APP/Contents/MacOS/ListLaziness" -Checks YES 2>/dev/null
fi
for mode in "${modes[@]}"; do
    echo
    if [ $platform = ios ]; then
        gtimeout 60 xcrun simctl launch --console-pty --terminate-running-process "$device" \
            com.example.experiments.ListLaziness -Mode "$mode" -Lazy "$lazy" -CapturingRow $capturing 2>/dev/null | tr -d '\r' | grep -v '^com\.example'
    else
        gtimeout 60 "$APP/Contents/MacOS/ListLaziness" -Mode "$mode" -Lazy "$lazy" -CapturingRow $capturing -ApplePersistenceIgnoreState YES 2>/dev/null
    fi
done
