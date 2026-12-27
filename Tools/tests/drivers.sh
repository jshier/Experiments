#!/bin/bash
# The packages' own drivers (`bench`, `compare`, swurl's `servers` and `internet`): --help from another folder, an option
# without its value is bad usage, and swurl's compare says which tool failed, and why. Nothing is built or measured.
repo="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-drivers.XXXXXX")" || exit 1
trap 'rm -rf "$work"' EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

cd "$repo" || exit 1
for driver in Bytes/bench BytesCompression/bench CryptoComparison/bench Disk/bench swurl/compare swurl/servers swurl/internet \
    swerf/compare Native7z/compare; do
    "$driver" --help > "$work/there" 2> "$work/err"
    check "$driver --help, by a relative path: status" "$?" 0
    check "  says how it's used, and nothing on stderr" "$(grep -ci '^usage:' "$work/there")$(cat "$work/err")" 1
    (cd "${driver%/*}" && "./${driver##*/}" --help) > "$work/here" 2>&1
    check "  the same as from its own folder" "$(cmp "$work/there" "$work/here" && echo same)" same
done

# without DRIVER OPTION: the option as the last argument
without() {
    "$1" "$2" > /dev/null 2> "$work/err"
    check "$1 $2 without a value" "$?/$(cat "$work/err")" "2/error: $2 needs a value"
}
for option in --rounds --tools; do without swurl/compare "$option"; done
for option in --rounds --seconds --programs; do without swerf/compare "$option"; done
for option in --rounds --mode; do without Native7z/compare "$option"; done
CryptoComparison/bench --reference > /dev/null 2> "$work/err"
check "CryptoComparison/bench --reference without a value" "$?/$(cat "$work/err")" "2/bench: --reference asm or noasm"
swurl/servers > /dev/null 2> "$work/err"
check "swurl/servers without a command: its usage" "$?/$(cut -c1-24 "$work/err")" "2/usage: ./servers start ["

# A tool that fails, with servers and a home that stand in.
mkdir -p "$work/repo/swurl" "$work/home/Scratch/swurl.noindex/nginx/tmp"
ln -s "$repo/Tools" "$work/repo/Tools"
cp "$repo/swurl/compare" "$work/repo/swurl/"
printf '#!/bin/bash\nexit 0\n' > "$work/repo/swurl/servers"
printf '#!/bin/bash\necho "no route to the moon" >&2\nexit 7\n' > "$work/swurl"
chmod +x "$work/repo/swurl/servers" "$work/swurl"
HOME="$work/home" SWURL="$work/swurl" "$work/repo/swurl/compare" --tools swurl small > "$work/out" 2> "$work/err"
check "swurl/compare, a tool that fails: status" "$?" 1
check "  which, and what it said" "$(cat "$work/err")" "no route to the moon
FAIL: swurl-small exited 7"
check "  nothing left behind" "$(ls "$work/home/Scratch/swurl.noindex/nginx/tmp")" ""
printf '#!/bin/bash\nexit 0\n' > "$work/swurl"
HOME="$work/home" SWURL="$work/swurl" "$work/repo/swurl/compare" --rounds 1 --tools swurl small > "$work/out" 2> "$work/err"
check "swurl/compare, one that works: status, one line, no notes" "$?/$(cut -f1 "$work/out")/$(cat "$work/err")" "0/swurl-small/"
