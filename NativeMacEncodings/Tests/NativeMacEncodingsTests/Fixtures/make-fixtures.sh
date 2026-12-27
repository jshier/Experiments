#!/bin/bash
# Builds the fixtures for NativeMacEncodings' tests into OUTPUT_DIR (default: the repository's
# TestData/mac-encodings, where `Tools/test-data fetch mac-encodings` puts them): MacBinary I, II, and III, BinHex 4.0
# (lines ended with LF, CRLF, and CR), AppleSingle versions 1 and 2, an AppleDouble file, all from macencode.pl's
# encoders (written from the specifications), and uuencode and `uuencode -m` from macOS's /usr/bin/uuencode.
#
# Then what the reference tools make of each, in OUTPUT_DIR/reference: Apple's `macbinary`, `binhex`, and
# `applesingle` (the tools Archive Utility runs), Homebrew's unar, and macOS's uudecode. Each tool's output goes in
# reference/FIXTURE/TOOL/ (the decoded files), resource forks in reference/FIXTURE/TOOL.rsrc/NAME, and one line per file
# in reference/manifest.tsv:
#     fixture  tool  status (ok, or the tool's exit status)  name  size  FinderInfo (hex, or -)  birth  mtime  mode
# Needs Perl, macOS, and unar (`brew install unar`). Run from anywhere.
#
# It writes and deletes only inside the repository's TestData/: OUTPUT_DIR must be there, and the work directory is
# OUTPUT_DIR/.work (removed on exit).
set -euo pipefail
# MacBinary and AppleSingle version 1 hold local times without a zone: read in UTC, the references are those wall-clock times,
# whatever this Mac's zone (and unar, which gives every date today's offset, agrees all year). The tests read them in theirs.
export TZ=UTC
here=$(cd "$(dirname "$0")" && pwd)
source "$(git -C "$here" rev-parse --show-toplevel)/Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/mac-encodings}"
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work="$out/.work"
in_testdata "$work"
rm -rf "$work"
mkdir "$work"
trap 'rm -rf "$work"' EXIT

perl "$here/macencode.pl" fixtures "$out" "$work"

# An AppleDouble file as `copyfile` writes one (`ditto -c -k --sequesterRsrc` puts it in the zip as
# __MACOSX/._note.txt): Finder info, then the extended attributes after it, and the resource fork.
mkdir "$work/double"
printf 'hello\n' > "$work/double/note.txt"
xattr -w com.example.tag "a value" "$work/double/note.txt"
xattr -wx com.apple.FinderInfo 5445585474747874040000000000000000000000000000000000000000000000 "$work/double/note.txt"
xattr -w com.apple.ResourceFork "fork bytes" "$work/double/note.txt"
(cd "$work/double" && ditto -c -k --sequesterRsrc note.txt ../note.zip)
in_testdata "$out/._note.txt"
unzip -p "$work/note.zip" __MACOSX/._note.txt > "$out/._note.txt"

unar=$(command -v unar || true)
[[ -n "$unar" ]] || { echo "error: unar is missing (brew install unar)" >&2; exit 2; }

ref="$out/reference"
in_testdata "$ref"
rm -rf "$ref"
mkdir "$ref"
manifest="$ref/manifest.tsv"
in_testdata "$manifest"
: > "$manifest"

# One line per file TOOL made in DIR for FIXTURE (or one line with the failure), and each resource fork beside.
record() {
    local fixture="$1" tool="$2" status="$3" dir="$4" item name info
    if [[ "$status" != ok ]]; then
        printf '%s\t%s\t%s\t-\t-\t-\t-\t-\t-\n' "$fixture" "$tool" "$status" >> "$manifest"
        return 0
    fi
    for item in "$dir"/* "$dir"/.[!.]*; do
        [[ -e "$item" ]] || continue
        name="$(basename "$item")"
        [[ "$name" == "$fixture" ]] && continue
        info="$(xattr -px com.apple.FinderInfo "$item" 2> /dev/null | tr -d ' \n' || true)"
        if xattr -p com.apple.ResourceFork "$item" > /dev/null 2>&1; then
            in_testdata "$dir.rsrc"
            mkdir -p "$dir.rsrc"
            in_testdata "$dir.rsrc/$name"
            xattr -px com.apple.ResourceFork "$item" | xxd -r -p > "$dir.rsrc/$name"
        fi
        printf '%s\t%s\tok\t%s\t%s\t%s\t%s\t%s\t%s\n' "$fixture" "$tool" "$name" "$(stat -f %z "$item")" "${info:--}" \
            "$(stat -f %B "$item")" "$(stat -f %m "$item")" "$(stat -f %Lp "$item")" >> "$manifest"
    done
}

# Runs TOOL (a command and its arguments, run in the output directory with the fixture copied there) for FIXTURE.
reference() {
    local fixture="$1" tool="$2" dir status
    shift 2
    dir="$ref/$fixture/$tool"
    in_testdata "$dir"
    mkdir -p "$dir"
    in_testdata "$dir/$fixture"
    cp "$out/$fixture" "$dir/$fixture"
    status=ok
    (cd "$dir" && "$@" > /dev/null 2>&1) || status="failed"
    rm -f "$dir/$fixture"
    record "$fixture" "$tool" "$status" "$dir"
}

for path in "$out"/*.bin "$out"/*.hqx "$out"/*.as "$out"/appledouble2 "$out"/._note.txt "$out"/*.uu; do
    fixture="$(basename "$path")"
    case "$fixture" in
        *.bin) reference "$fixture" apple /usr/bin/macbinary decode "$fixture" ;;
        *.hqx) reference "$fixture" apple /usr/bin/binhex decode "$fixture" ;;
        *.as | appledouble2 | ._note.txt) reference "$fixture" apple /usr/bin/applesingle decode "$fixture" ;;
        *.uu) reference "$fixture" uudecode /usr/bin/uudecode "$fixture" ;;
    esac
    case "$fixture" in
        *.uu) ;;
        *) reference "$fixture" unar "$unar" -q -e macintosh -o . -D "$fixture" ;;
    esac
done
