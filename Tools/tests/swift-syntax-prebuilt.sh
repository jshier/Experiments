#!/bin/bash
# Tools/swift-syntax-prebuilt: with an empty store `flags` prints nothing on stdout and exits 1 (so a build that expands it
# always runs), `status` exits 1 and `install` refuses (2); with a manifest for the compiler in use `flags` names the store and
# its certificate, for swift and for xcodebuild; bad commands, options, and versions exit 2. (`build` takes minutes: not run.)
set -u
tool="$(cd "$(dirname "$0")/.." && pwd)/swift-syntax-prebuilt"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-swift-syntax-prebuilt.XXXXXX")"
trap 'rm -rf "$work"' EXIT
export SWIFT_SYNTAX_PREBUILTS="$work/store"
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

out="$("$tool" flags 2> /dev/null)"
check "flags without a prebuilt: status" "$?" 1
check "flags without a prebuilt: output" "$out" ""
name="$("$tool" status | sed -n 's/^looked for	//p')"
"$tool" status > /dev/null
check "status without a prebuilt" "$?" 1
"$tool" install 2> /dev/null
check "install without a prebuilt" "$?" 2
mkdir -p "$work/store/swift-syntax/604.0.0"
echo '{}' > "$work/store/swift-syntax/604.0.0/older.json"
"$tool" flags > /dev/null 2>&1
check "another compiler's prebuilt" "$?" 1
echo '{}' > "$work/store/swift-syntax/604.0.0/$name.json"
check "flags" "$("$tool" flags)" \
    "--experimental-prebuilts-download-url file://$work/store --experimental-prebuilts-root-cert $work/store/signing/root.cer"
check "flags --xcode" "$("$tool" flags --xcode)" \
    "-IDEPackagePrebuiltsDownloadURL=file://$work/store -IDEPackagePrebuiltsRootCert=$work/store/signing/root.cer"
"$tool" status > /dev/null
check "status with one" "$?" 0
export SWIFT_SYNTAX_PREBUILTS_OFFICIAL="file://$work/official"
check "swift.org without one" "$("$tool" status | grep '^swift.org')" "swift.org	swift-syntax 604.0.0	none"
mkdir -p "$work/official/swift-syntax/604.0.0"
echo '{}' > "$work/official/swift-syntax/604.0.0/$name.json"
check "swift.org with one" "$("$tool" status | grep '^swift.org')" "swift.org	swift-syntax 604.0.0	has one: Tools/swift-syntax-prebuilt uninstall"
export SWIFT_SYNTAX_PREBUILTS_OFFICIAL="http://127.0.0.1:1"
check "swift.org unreachable" "$("$tool" status | grep '^swift.org')" "swift.org	swift-syntax 604.0.0	unknown (unreachable)"
for arguments in "" "frobnicate" "flags --json" "build --version 604" "build --arch"; do
    # shellcheck disable=SC2086 # Split on purpose.
    "$tool" $arguments > /dev/null 2>&1
    check "'$arguments'" "$?" 2
done
