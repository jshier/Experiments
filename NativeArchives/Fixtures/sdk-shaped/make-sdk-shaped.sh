#!/bin/bash
# Builds the sdk-shaped set into OUTPUT_DIR (default: the repository's TestData/sdk-shaped, where
# `Tools/test-data fetch sdk-shaped` puts it): real-shaped archives of a fixed part of the installed macOS SDK (Xcode's,
# `xcrun --sdk macosx --show-sdk-path`), about 90 MB of headers and frameworks with their symbolic links, 22 levels at
# the deepest, nearly every file APFS-compressed, plus a hard-link overlay; archived as each tool makes it, and a
# manifest of what each format's reference extractor makes of it, for NativeArchives' (and NativeAEA's, NativeZip's,
# Native7z's) bulk extraction tests and benchmarks.
#
# The tree, MacOSX.sdk/ (every archive holds it under that name):
#   - SUBTREES below, copied from the SDK with `ditto --noqtn` (APFS compression kept, checked; the SDK's quarantine
#     attribute left out); their parent directories made with the SDK's modes and times, and every symbolic link
#     given the SDK's times (ditto gives links the time of the copy), so nothing in the tree is new. Two are the SDK's own
#     framework-level symbolic links: vecLib.framework (into Accelerate.framework, with a `//`) and WebKit.framework
#     (into System/Cryptexes, not copied: dangling here).
#   - overlay.pl's hard links: 36 files given a second name elsewhere in the tree, 6 of them a third
#     (`hardlink-NN-NAME`, `hardlink-NN-again-NAME`); the directories they went into get the SDK's times back.
#
# The files:
#   sdk.aar             `aa archive` (its default, LZFSE)
#   sdk-ditto.zip       `ditto -c -k --sequesterRsrc --keepParent` (Finder's Compress: AppleDouble under __MACOSX)
#   sdk-zip-ry.zip      Info-ZIP `zip -r -y` (symbolic links as links; hard links stored as separate files)
#   sdk.tar.gz          `/usr/bin/tar -czf` (bsdtar: hard links as links, `._` AppleDouble entries for attributes)
#   sdk.cpgz            `ditto -c -z --keepParent` (gzip-compressed cpio)
#   sdk.7z              `7zz a -snl` (symbolic links as links; 7zz on macOS stores hard links as separate files);
#                       left out, with a note, when 7zz isn't installed
#   ARCHIVE.json        the manifest of the tree ARCHIVE's reference extractor made (`aa extract`, `ditto -x -k`,
#                       `ditto -x`, `/usr/bin/tar -xf`, `7zz x -snld20`), each into an empty directory on this volume
#   source.json         the manifest of the tree as archived
#   archives.tsv        each archive: format, manifest, the commands that made and extracted it, the extractor's exit
#                       status, its size
#   sdk.tsv             the SDK (path, version, build), macOS, 7-Zip's version, and the subtrees
#   summary.tsv         counts in each manifest (summary.pl): items by type, bytes, compressed files, hard links,
#                       depth, times the extraction set, extended attributes by name
#
# The manifests are Disk/Fixtures/archive-coverage/manifest.py's JSON (DiskTestSupport's `TreeManifest` reads it and
# makes the same from a tree): paths start with `MacOSX.sdk/`, `com.apple.provenance` and `com.apple.quarantine` are
# left out, and a time at or after the generator started reads `now`. TZ is UTC throughout (ZIP's DOS times are
# local). The same SDK gives the same tree, manifests, and archives' contents every run.
#
# It writes and deletes only inside the repository's TestData/: OUTPUT_DIR must be there, and the work directory is
# OUTPUT_DIR/.work (removed on exit). Needs Xcode's macOS SDK, python3 (manifest.py), Perl, macOS's aa, ditto, zip,
# and tar, and Homebrew's sevenzip (7zz) for the 7z archive. About 150 MB (and as much again in the work directory
# while it runs), a minute.
#
# What the reference extractors make differently from source.json (SDK 27.3): `aa` and bsdtar nothing (compression,
# hard links, nanosecond times all kept). Both ZIPs through `ditto -x -k`: no UF_COMPRESSED, no hard links (every
# name a separate file), whole-second times, links' times and (ditto's ZIP) the top directory's the extraction's, a
# link's mode 0755 (the SDK's usr/include/arpa/nameser.h is 0644). cpgz: the same, but hard links kept. 7z: no
# UF_COMPRESSED, no hard links, times to 100 ns, links 0755, and vecLib.framework's target's `//` made `/` by `7zz x`
# (the archive keeps `//`).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
experiments=$(git -C "$here" rev-parse --show-toplevel)
# shellcheck source=SCRIPTDIR/../../../Tools/lib/testdata.sh
source "$experiments/Tools/lib/testdata.sh"
out="${1:-$TESTDATA_ROOT/sdk-shaped}"
in_testdata "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work="$out/.work"
umask 022
export TZ=UTC

# Read-only files and directories (the SDK's are) stop removal of what's in them: make them writable first (`chmod -R`
# follows no links).
remove_tree() {
    in_testdata "$1"
    [[ -e "$1" || -L "$1" ]] || return 0
    chmod -R u+w "$1"
    rm -rf "$1"
}
remove_tree "$work"
mkdir "$work"
trap 'remove_tree "$work"' EXIT

# Relative to the SDK; together 60–100 MB. A symbolic link is copied as a link.
SUBTREES=(
    usr/include
    System/Library/Frameworks/Accelerate.framework
    System/Library/Frameworks/AppKit.framework
    System/Library/Frameworks/Carbon.framework
    System/Library/Frameworks/CoreFoundation.framework
    System/Library/Frameworks/CoreServices.framework
    System/Library/Frameworks/Foundation.framework
    System/Library/Frameworks/IOKit.framework
    System/Library/Frameworks/Quartz.framework
    System/Library/Frameworks/Ruby.framework
    System/Library/Frameworks/Security.framework
    System/Library/Frameworks/Tcl.framework
    System/Library/Frameworks/Tk.framework
    System/Library/Frameworks/vecLib.framework
    System/Library/Frameworks/WebKit.framework
)
HARD_LINKS=36
MIN_BYTES=$((60 * 1000 * 1000))
MAX_BYTES=$((100 * 1000 * 1000))

sdk=$(xcrun --sdk macosx --show-sdk-path)
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
sdk_build=$(xcrun --sdk macosx --show-sdk-build-version)
[[ -d "$sdk" ]] || { echo "error: no macOS SDK at '$sdk' (xcrun --sdk macosx)" >&2; exit 2; }
sevenzip=$(command -v 7zz || true)
echo "sdk-shaped: SDK $sdk_version ($sdk_build) at $sdk" >&2

started=$(date +%s)
manifest() {
    in_testdata "$2"
    python3 -I "$experiments/Disk/Fixtures/archive-coverage/manifest.py" "$1" "$2" --now-after "$started"
}

# The tree. Directories this makes itself (the subtrees' parents) and the subtrees' tops get the SDK's mode, and every
# directory whose contents change after its copy gets the SDK's times at the end (`touch -r`, nanoseconds and all).
top="$work/tree"
tree="$top/MacOSX.sdk"
in_testdata "$tree"
mkdir -p "$tree"
fixed=(.)
for subtree in "${SUBTREES[@]}"; do
    source_path="$sdk/$subtree"
    [[ -e "$source_path" || -L "$source_path" ]] || { echo "error: $source_path isn't in this SDK" >&2; exit 1; }
    parent=$(dirname "$subtree")
    partial=""
    while IFS= read -r part; do
        partial="${partial:+$partial/}$part"
        if [[ ! -d "$tree/$partial" ]]; then
            mkdir "$tree/$partial"
            fixed+=("$partial")
        fi
    done < <(tr '/' '\n' <<< "$parent")
    if [[ -L "$source_path" ]]; then
        ln -s "$(readlink "$source_path")" "$tree/$subtree"
        touch -h -r "$source_path" "$tree/$subtree"
    else
        ditto --noqtn "$source_path" "$tree/$subtree"
        fixed+=("$subtree")
    fi
done
for directory in "${fixed[@]}"; do
    chmod "$(stat -f %Lp "$sdk/$directory")" "$tree/$directory"
done
# `ditto` gives the links it copies the time of the copy: the SDK's instead.
while IFS= read -r link; do
    touch -h -r "$sdk/${link#"$tree"/}" "$link"
done < <(find "$tree" -type l)

# Checks: the size, and that every file the SDK has compressed is compressed here too.
copied=()
for subtree in "${SUBTREES[@]}"; do
    if [[ ! -L "$sdk/$subtree" ]]; then copied+=("$sdk/$subtree"); fi
done
bytes=$(perl -MFile::Find -e 'my $sum = 0; find(sub { lstat($_); $sum += -s _ if -f _ }, @ARGV); print $sum' "$tree")
if (( bytes < MIN_BYTES || bytes > MAX_BYTES )); then
    echo "error: the subtrees hold $bytes bytes, outside $MIN_BYTES–$MAX_BYTES: change SUBTREES for this SDK" >&2
    exit 1
fi
sdk_compressed=$(find "${copied[@]}" -type f -flags -compressed | wc -l | tr -d ' ')
tree_compressed=$(find "$tree" -type f -flags -compressed | wc -l | tr -d ' ')
tree_files=$(find "$tree" -type f | wc -l | tr -d ' ')
if [[ "$sdk_compressed" != "$tree_compressed" ]]; then
    echo "error: the SDK's subtrees have $sdk_compressed compressed files, the copy $tree_compressed" >&2
    exit 1
fi
echo "sdk-shaped: $tree_files files, $bytes bytes, $tree_compressed compressed" >&2

# The hard-link overlay, then the SDK's times back on every directory changed.
perl "$here/overlay.pl" "$tree" "$HARD_LINKS" > "$work/overlay.txt"
while IFS= read -r directory; do fixed+=("$directory"); done < "$work/overlay.txt"
for directory in "${fixed[@]}"; do
    touch -r "$sdk/$directory" "$tree/$directory"
done
manifest "$top" "$out/source.json"

index="$out/archives.tsv"
in_testdata "$index"
printf 'archive\tformat\tmanifest\tmade by\treference\treference status\tbytes\n' > "$index"

# make ARCHIVE FORMAT MADE-BY REFERENCE: records ARCHIVE (made already, in OUTPUT_DIR), extracted by REFERENCE (one of
# the cases below) into an empty directory, as ARCHIVE.json, with REFERENCE's exit status (its messages in the
# generator's output).
reference() {
    local archive="$1" format="$2" made_by="$3" tool="$4" directory="$work/reference" rc=0
    remove_tree "$directory"
    mkdir "$directory"
    case "$tool" in
        aa) aa extract -i "$out/$archive" -d "$directory" || rc=$? ;;
        ditto-k) ditto -x -k "$out/$archive" "$directory" || rc=$? ;;
        ditto) ditto -x "$out/$archive" "$directory" || rc=$? ;;
        tar) /usr/bin/tar -xf "$out/$archive" -C "$directory" || rc=$? ;;
        7zz) "$sevenzip" x -bd -snld20 -y "-o$directory" "$out/$archive" > /dev/null || rc=$? ;;
    esac
    if (( rc != 0 )); then echo "sdk-shaped: $tool exited $rc extracting $archive" >&2; fi
    manifest "$directory" "$out/$archive.json"
    remove_tree "$directory"
    local command
    case "$tool" in
        aa) command="aa extract -i ARCHIVE -d DIR" ;;
        ditto-k) command="ditto -x -k ARCHIVE DIR" ;;
        ditto) command="ditto -x ARCHIVE DIR" ;;
        tar) command="/usr/bin/tar -xf ARCHIVE -C DIR" ;;
        7zz) command="7zz x -bd -snld20 -y -oDIR ARCHIVE" ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$archive" "$format" "$archive.json" "$made_by" "$command" "$rc" \
        "$(stat -f %z "$out/$archive")" >> "$index"
}
# fresh ARCHIVE: checks ARCHIVE's place and removes what's there (tools add to an existing archive).
fresh() {
    in_testdata "$out/$1"
    rm -f "$out/$1"
}

fresh sdk.aar
aa archive -d "$top" -o "$out/sdk.aar"
reference sdk.aar aar "aa archive -d TREE -o ARCHIVE" aa

fresh sdk-ditto.zip
(cd "$top" && ditto -c -k --sequesterRsrc --keepParent MacOSX.sdk "$out/sdk-ditto.zip")
reference sdk-ditto.zip zip "ditto -c -k --sequesterRsrc --keepParent MacOSX.sdk ARCHIVE" ditto-k

fresh sdk-zip-ry.zip
(cd "$top" && /usr/bin/zip -q -r -y "$out/sdk-zip-ry.zip" MacOSX.sdk)
reference sdk-zip-ry.zip zip "zip -q -r -y ARCHIVE MacOSX.sdk" ditto-k

fresh sdk.tar.gz
/usr/bin/tar -czf "$out/sdk.tar.gz" -C "$top" MacOSX.sdk
reference sdk.tar.gz tar.gz "/usr/bin/tar -czf ARCHIVE -C TREE MacOSX.sdk" tar

fresh sdk.cpgz
ditto -c -z --keepParent "$tree" "$out/sdk.cpgz"
reference sdk.cpgz cpgz "ditto -c -z --keepParent MacOSX.sdk ARCHIVE" ditto

if [[ -n "$sevenzip" ]]; then
    fresh sdk.7z
    (cd "$top" && "$sevenzip" a -bd -snl "$out/sdk.7z" MacOSX.sdk > /dev/null)
    reference sdk.7z 7z "7zz a -bd -snl ARCHIVE MacOSX.sdk" 7zz
else
    echo "sdk-shaped: note: 7zz isn't installed (brew install sevenzip): no sdk.7z" >&2
fi

# What the set came from.
in_testdata "$out/sdk.tsv"
{
    printf 'sdk path\t%s\n' "$sdk"
    printf 'sdk version\t%s\n' "$sdk_version"
    printf 'sdk build\t%s\n' "$sdk_build"
    printf 'macos\t%s %s\n' "$(sw_vers -productVersion)" "$(sw_vers -buildVersion)"
    printf '7zz\t%s\n' "$(if [[ -n "$sevenzip" ]]; then "$sevenzip" i | sed -n 2p; else echo missing; fi)"
    printf 'hard links\t%s\n' "$HARD_LINKS"
    for subtree in "${SUBTREES[@]}"; do printf 'subtree\t%s\n' "$subtree"; done
} > "$out/sdk.tsv"

in_testdata "$out/summary.tsv"
perl "$here/summary.pl" "$out/source.json" "$out"/sdk*.json > "$out/summary.tsv"
echo "sdk-shaped: $(du -sk "$out" | cut -f1) KB in $out" >&2
