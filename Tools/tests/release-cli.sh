#!/bin/bash
# Tools/release-cli on a made-up package and tap, with a `mise` and a `brew` that do nothing, and so without sending or
# signing anything: `version` prints and changes the package's version; `build` makes the stripped program, its dSYM, and a zip; `cask` fills in the version, the SHA-256, and
# the addresses; dry runs change nothing; and what mustn't be released is refused: a program with a path of this machine in
# it, one for another macOS than the cask says, a cask that links what the zip doesn't have, an unsigned zip.
set -u
tools="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-release-cli.XXXXXX")"
trap 'rm -rf "$work"' EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; cat "$work/log"; exit 1; fi; }

mkdir -p "$work/repo/Tools/lib" "$work/repo/swing/.build/release" "$work/repo/swing/Sources/SwingCommand" "$work/bin" "$work/tap/Casks" "$work/brew/Library/Homebrew"
cp "$tools/release-cli" "$work/repo/Tools/"
cp "$tools/lib/common.sh" "$tools/lib/hardened-process.entitlements" "$work/repo/Tools/lib/"
printf '#!/bin/bash\n' > "$work/bin/mise"
printf '#!/bin/bash\n[[ "$1" != --repository ]] || echo "%s"\n' "$work/brew" > "$work/bin/brew"
# The gates: pass, unless there's a file that says not to, and keep what they were asked.
printf '#!/bin/bash\nprintf "%%s\n" "$*" > "%s/gates-asked"\n[[ ! -f "%s/gate-fails" ]] || { printf "FAIL\tT\tp\ta reason\n"; exit 1; }\nprintf "ok\tT\tp\ta reason\n"\n' "$work" "$work" > "$work/repo/Tools/codegen-gates"
chmod +x "$work/bin/mise" "$work/bin/brew" "$work/repo/Tools/codegen-gates"
printf '    golden_gate: "27",\n' > "$work/brew/Library/Homebrew/macos_version.rb"
cat > "$work/tap/Casks/swing.rb" << 'EOF'
cask "swing" do
  version "0.9.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://example.com/swing.zip"
  homepage "https://example.com"

  depends_on macos: :golden_gate

  binary "swing"
end
EOF
cp "$work/tap/Casks/swing.rb" "$work/swing.rb"
export PATH="$work/bin:$PATH"
run() { "$work/repo/Tools/release-cli" swing "$@" --output "$work/out" --tap "$work/tap" > "$work/log" 2>&1; }
cat > "$work/repo/swing/Sources/SwingCommand/Version.swift" << 'EOF'
package enum SwingVersion {
    package static let version = "1.2.3"
    package static let build = "4"
}
EOF
version() { "$work/repo/Tools/release-cli" swing version "$@" 2> "$work/log"; }
check "version" "$(version)" "1.2.3 (4)"
version --bump minor > /dev/null
check "a minor one more" "$(version)" "1.3.0 (5)"
version --set 2.0.0 > /dev/null
check "a version given" "$(version)" "2.0.0 (6)"
version --set 2.0 > /dev/null
check "one that isn't one" "$?/$(version)" "2/2.0.0 (6)"
version --bump major --build 9 > /dev/null
check "both ways at once" "$?/$(version)" "2/2.0.0 (6)"
version --set 1.2.3 --build 4 > /dev/null
# compile MINIMUM_MACOS TEXT [VERSION]: the package's program, which has TEXT in it.
compile() {
    printf '#include <stdio.h>\nconst char *volatile text = "%s";\nint main(void) { puts("swing %s"); return text == 0; }\n' "$2" "${3:-1.2.3 (4)}" > "$work/swing.c"
    xcrun clang -g -arch arm64 -mmacosx-version-min="$1" -o "$work/repo/swing/.build/release/swing" "$work/swing.c" 2> "$work/log"
}

compile 27.0 plain
: > "$work/gate-fails"
run build
check "a failing gate: no build" "$?" 1
check "a failing gate: it says which" "$(grep -c "a reason" "$work/log")" 1
check "a failing gate: nothing made" "$(ls "$work/out" 2> /dev/null)" ""
rm "$work/gate-fails"
run build
check "build" "$?" 0
check "the gates of every package in it, and the program's" "$(grep -cE "/swing --dependencies --program .*/swing/.build/release/swing$" "$work/gates-asked")" 1
check "what's there" "$(cd "$work/out/swing-1.2.3" && echo *)" "swing swing-1.2.3-unsigned.zip swing.dSYM"
check "the zip" "$(zipinfo -1 "$work/out/swing-1.2.3/swing-1.2.3-unsigned.zip")" swing
check "signed as it will be: the Hardened Runtime" "$(codesign -dv "$work/out/swing-1.2.3/swing" 2>&1 | grep -c "flags=.*runtime")" 1
check "and the hardened heap" "$(codesign -d --entitlements - --xml "$work/out/swing-1.2.3/swing" 2> /dev/null | plutil -extract "com\\.apple\\.security\\.hardened-process\\.hardened-heap" raw -)" true
run cask --dry-run
check "cask, dry" "$?" 0
cmp -s "$work/tap/Casks/swing.rb" "$work/swing.rb"
check "and the cask is as it was" "$?" 0
run publish --dry-run
check "publish, dry" "$?/$(grep -c 'nothing sent' "$work/log")" 0/1
run publish
check "an unsigned one isn't published" "$?/$(grep -c 'no .*swing-1.2.3.zip' "$work/log")" 2/1
run cask
check "nor in the cask" "$?" 2
# (`cask` doesn't ask who signed it: `publish` does.)
cp "$work/out/swing-1.2.3/swing-1.2.3-unsigned.zip" "$work/out/swing-1.2.3/swing-1.2.3.zip"
sed 's/binary "swing"/binary "swong"/' "$work/swing.rb" > "$work/tap/Casks/swing.rb"
run cask --dry-run
check "a cask that links what isn't in the zip" "$?" 1
cp "$work/swing.rb" "$work/tap/Casks/swing.rb"
run build
check "a build over a signed zip" "$?" 2
rm "$work/out/swing-1.2.3/swing-1.2.3.zip"
compile 27.0 /Users/somebody/Code
run build
check "a path of this machine" "$?/$(grep -c '/Users/somebody/Code' "$work/log")" 1/1
compile 27.0 plain "1.2.3 (3)"
run build
check "a program that says another version" "$?/$(grep -c 'Version.swift 1.2.3 (4)' "$work/log")" 1/1
compile 26.0 plain
run build
check "another macOS than the cask's" "$?/$(grep -c 'needs macOS 26.0' "$work/log")" 1/1
for arguments in "" "build --dry-run" "notarize --notes x" "publish --nope" "ship"; do
    # shellcheck disable=SC2086 # (Words.)
    "$work/repo/Tools/release-cli" swing $arguments > "$work/log" 2>&1
    check "bad usage: swing $arguments" "$?" 2
done
"$work/repo/Tools/release-cli" curl build > "$work/log" 2>&1
check "bad usage: another tool" "$?" 2
