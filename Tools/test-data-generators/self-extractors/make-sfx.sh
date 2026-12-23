#!/bin/bash
# make-sfx.sh OUTPUT_DIR: self-extractors other than Windows ones, and 7-Zip's installer, with what each holds, for
# Native7z's, NativeRar's, and detection's tests.
#
#   7z2606-x64.exe     7-Zip 26.06's installer (the 7zip-installer set; never run): a 7z at offset 45568 of a program
#   programs/elf, programs/macho
#                      the programs the archives are appended to (make-programs.pl; clang for the Mach-O)
#   elf-7z, macho-7z   a 7z after each; elf-7z-config and macho-7z-config with an installer's `;!@Install@!` text first
#   elf-7z-aes         with encrypted headers (password `secret`)
#   elf-rar5, macho-rar5, elf-rar5-solid, elf-rar4, macho-rar4
#                      SharpCompress's RAR archives (rar-samples-downloads) after a program
#   rar5-linux.sfx     RARLAB's Linux self-extractor, from the same set
#   plain-elf, plain-macho
#                      programs with no archive: meant to be refused
#   expected/NAME/     what 7zz (7z) or unar (RAR, from the bare archive) extracts
#   NAME.slt           `7zz l -slt` of each 7z
#   readers.tsv        sample, tool, verdict (`ok`, `fails`): 7zz and unar on the whole program
#   tree.tsv           Tools/tree-manifest of what each self-extractor should expand to (not elf-7z-aes, which needs a password)
#
# Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
installer="$TESTDATA_ROOT/7zip-installer/7z2606-x64.exe"
rars="$TESTDATA_ROOT/rar-samples-downloads"
[[ -f "$installer" && -f "$rars/sharpcompress/Rar5.rar" ]] ||
    { echo "make-sfx: run Tools/test-data fetch 7zip-installer rar-samples-downloads first" >&2; exit 2; }
for tool in 7zz unar lsar; do
    command -v "$tool" > /dev/null || { echo "make-sfx: needs $tool (brew install sevenzip unar)" >&2; exit 2; }
done
out="${1:?usage: make-sfx.sh OUTPUT_DIR}"
in_testdata "$out"
mkdir -p "$out"
export TZ=UTC LC_ALL=en_US.UTF-8
umask 022
tree_manifest="$here/../../tree-manifest"
mkdir -p "$out/programs" "$out/payload/docs" "$out/archives" "$out/expected"
: > "$out/tree.tsv"
: > "$out/readers.tsv"

# The payload: text, a binary, an empty file, a nested folder, fixed times.
perl -e 'for my $i (1 .. 4000) { print "line $i of the self-extractor test, ", "abc" x ($i % 7), "\n" }' \
    > "$out/payload/docs/readme.txt"
perl -e 'my $s = 12345; print pack("V*", map { $s = ($s * 1103515245 + 12345) % 4294967296 } 1 .. 40000)' > "$out/payload/data.bin"
: > "$out/payload/docs/empty"
perl "$here/make-programs.pl" "$out/programs/elf"
printf 'int main(void) { return 0; }\n' > "$out/programs/main.c"
xcrun clang -O1 -arch arm64 -o "$out/programs/macho" "$out/programs/main.c"
cp "$out/programs/elf" "$out/payload/program"
find "$out/payload" -exec touch -h -t 202001021304.05 {} +

# sevenz NAME OPTIONS...: archives/NAME.7z of the payload.
sevenz() {
    local name="$1"
    shift
    (cd "$out/payload" && 7zz a -bd "$@" "$out/archives/$name.7z" . > /dev/null)
}
sevenz plain
sevenz aes -psecret -mhe=on
cp "$rars/sharpcompress/Rar5.rar" "$out/archives/rar5.rar"
cp "$rars/sharpcompress/Rar5.solid.rar" "$out/archives/rar5-solid.rar"
cp "$rars/sharpcompress/Rar4.rar" "$out/archives/rar4.rar"
printf ';!@Install@!UTF-8!\nTitle="Probe"\nRunProgram="program"\n;!@InstallEnd@!\n' > "$out/archives/config.txt"

# join NAME PART...
join() {
    local name="$1"
    shift
    cat "$@" > "$out/$name"
    chmod 755 "$out/$name"
}
for kind in elf macho; do
    join "$kind-7z" "$out/programs/$kind" "$out/archives/plain.7z"
    join "$kind-7z-config" "$out/programs/$kind" "$out/archives/config.txt" "$out/archives/plain.7z"
    join "$kind-rar5" "$out/programs/$kind" "$out/archives/rar5.rar"
    join "$kind-rar4" "$out/programs/$kind" "$out/archives/rar4.rar"
    join "plain-$kind" "$out/programs/$kind"
done
join elf-7z-aes "$out/programs/elf" "$out/archives/aes.7z"
join elf-rar5-solid "$out/programs/elf" "$out/archives/rar5-solid.rar"
cp "$rars/ssokolow/testfile.rar5.linux_sfx.bin" "$out/rar5-linux.sfx"
cp "$installer" "$out/"

# expect NAME extraction of ARCHIVE by 7zz or unar, then NAME's lines of tree.tsv.
expect() {
    local name="$1" tool="$2" archive="$3"
    mkdir -p "$out/expected/$name"
    case "$tool" in
        7zz) 7zz x -y -bd -psecret -o"$out/expected/$name" "$archive" > /dev/null ;;
        unar) unar -quiet -force-overwrite -no-directory -output-directory "$out/expected/$name" "$archive" > /dev/null ;;
    esac
    # The bulk tests have no passwords: an encrypted archive is left out.
    [[ "$name" == *-aes ]] || "$tree_manifest" --label "$name" "$out/expected/$name" >> "$out/tree.tsv"
}
for name in elf-7z macho-7z elf-7z-config macho-7z-config elf-7z-aes 7z2606-x64.exe; do
    expect "$name" 7zz "$out/$name"
    7zz l -slt -psecret "$out/$name" > "$out/$name.slt"
done
for kind in elf macho; do
    expect "$kind-rar5" unar "$out/archives/rar5.rar"
    expect "$kind-rar4" unar "$out/archives/rar4.rar"
done
expect elf-rar5-solid unar "$out/archives/rar5-solid.rar"
expect rar5-linux.sfx unar "$out/rar5-linux.sfx"

cd "$out"
for name in ./*-7z ./*-7z-config ./*-7z-aes ./*-rar5 ./*-rar5-solid ./*-rar4 ./*.sfx ./*.exe ./plain-*; do
    name="${name#./}"
    verdict=ok
    7zz t -bd -psecret "$name" > /dev/null 2>&1 || verdict=fails
    printf '%s\t7zz\t%s\n' "$name" "$verdict" >> readers.tsv
    verdict=ok
    lsar -test -password secret "$name" 2> /dev/null | perl -ne '$ok = 1 if /^\d+ passed, 0 failed/; END { exit !$ok }' || verdict=fails
    printf '%s\tunar\t%s\n' "$name" "$verdict" >> readers.tsv
done
echo "make-sfx: done" >&2
