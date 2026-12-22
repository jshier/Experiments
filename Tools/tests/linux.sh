#!/bin/bash
# Tools/linux with a fake `container` (it records its arguments and exits with $FAKE_STATUS) and a fake `curl`
# (Docker Hub's tags from $FAKE_HUB, Ubuntu's release list from $FAKE_UBUNTU, else it fails: no network): bad usage
# exits 2; the image is the newest patch at or below the compiler's, then the newest Ubuntu base for it (not Debian's,
# not a newer Ubuntu without an image), or --distro's; the choice is remembered for a day; with Docker Hub unreachable,
# the best local image with a note, and none exits 2; `swift` runs in the full image for linux/arm64 with the package's
# scratch path, the target-CPU flags after the subcommand (none for --cpu generic), a cache volume no other run has
# (four started together get four), and the
# container's exit status; `exec` runs the program in the slim image with its directory mounted; `list` shows swift.org's
# images, their containers, the volume, builds, static SDKs, and caches as current, stale, or custom, and `prune`
# removes the stale ones (`--all`: everything but a running container and a directory outside a .build-linux).
tools="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-linux.XXXXXX")" || exit 1
trap 'rm -rf "$work"' EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }
has() { if [[ "$2" == *"$3"* ]]; then echo "ok: $1"; else echo "FAIL: $1: '$3' not in '$2'"; exit 1; fi; }
lacks() { if [[ "$2" != *"$3"* ]]; then echo "ok: $1"; else echo "FAIL: $1: '$3' in '$2'"; exit 1; fi; }

mkdir -p "$work/bin" "$work/cache" "$work/package/Sources" "$work/programs"
cat > "$work/bin/container" <<'EOF'
#!/bin/bash
# Images from $FAKE_IMAGES, containers from $FAKE_CONTAINERS (id,reference,state …), the volume's file from
# $FAKE_VOLUME; deletions logged to $FAKE_DELETED; anything else's arguments to $FAKE_LOG.
case "$*" in
    "image list -q") printf '%s\n' $FAKE_IMAGES; exit 0 ;;
    "image list --format json")
        printf '%s\n' $FAKE_IMAGES | jq -R 'select(. != "") | {configuration: {name: ("docker.io/" +
            (if test("/") then . else "library/" + . end))}, variants: [{size: 1073741824}]}' | jq -s .; exit 0 ;;
    "list --all --format json")
        printf '%s\n' ${FAKE_CONTAINERS:-} | jq -R 'select(. != "") | split(",") |
            {configuration: {id: .[0], image: {reference: .[1]}}, status: {state: .[2]}}' | jq -s .; exit 0 ;;
    "volume list --format json")
        if [[ -n "${FAKE_VOLUME:-}" ]]; then
            jq -n --arg s "$FAKE_VOLUME" '[{configuration: {name: "swift-linux-cache", source: $s}}]'
        else
            echo '[]'
        fi; exit 0 ;;
    "list --format json") # running containers holding the volumes in $FAKE_BUSY_VOLUMES
        printf '%s\n' ${FAKE_BUSY_VOLUMES:-} | jq -R 'select(. != "") |
            {configuration: {mounts: [{type: {volume: {name: .}}}]}}' | jq -s .; exit 0 ;;
    "volume create "*) echo "$*" >> "${FAKE_CREATED:-/dev/null}"; exit 0 ;;
    "system status") exit 0 ;;
    "builder status --format json") # the image builder in state $FAKE_BUILDER, or none
        if [[ -n "${FAKE_BUILDER:-}" ]]; then
            jq -n --arg s "$FAKE_BUILDER" '[{id: "buildkit", configuration: {id: "buildkit"}, status: {state: $s}}]'
        else
            echo '[]'
        fi; exit 0 ;;
    "builder start"* | "builder stop"* | "build "*) echo "$*" >> "${FAKE_BUILDS:-/dev/null}"; exit 0 ;;
    "image delete "* | "volume delete "* | "delete "* | "builder delete") echo "$*" >> "$FAKE_DELETED"; exit 0 ;;
esac
if [[ -n "${FAKE_HOLD:-}" ]]; then # started with others: say with which volume, then stay until the pipe closes
    printf '%s\n' "$@" | grep -o '^swift-linux-cache[^:]*' >> "$FAKE_HOLD.volumes"
    read -r _ < "$FAKE_HOLD"
    exit 0
fi
printf '%s\n' "$@" > "$FAKE_LOG"
exit "${FAKE_STATUS:-0}"
EOF
cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
for url; do :; done
case "$url" in
    *hub.docker.com*) [[ -n "${FAKE_HUB:-}" ]] || exit 22
        printf '%s\n' $FAKE_HUB | jq -R . | jq -s '{results: map({name: .})}' ;;
    *changelogs.ubuntu.com*) [[ -n "${FAKE_UBUNTU:-}" ]] || exit 22
        for name in $FAKE_UBUNTU; do printf 'Dist: %s\nVersion: x\n\n' "$name"; done ;;
    *) exit 22 ;;
esac
EOF
chmod +x "$work/bin/container" "$work/bin/curl"
touch "$work/package/Package.swift"
printf '#!/bin/sh\n' > "$work/programs/hello" && chmod +x "$work/programs/hello"
export PATH="$work/bin:$PATH" EXPERIMENTS_TOOLS_CACHE="$work/cache" FAKE_LOG="$work/args" FAKE_IMAGES=''
version="$(xcrun swift --version 2>&1 | perl -ne 'if (/Swift version (\d+\.\d+(?:\.\d+)?)\b/) { $v = $1; $v .= ".0" if $v !~ /\.\d+\./; print $v; exit }')"
[[ -n "$version" ]] || { echo "FAIL: can't read Xcode's Swift version"; exit 1; }
minor="${version%.*}"
forget() { rm -f "$work/cache/linux-images.tsv" "$work/cache/ubuntu-releases.txt"; }

"$tools/linux" > /dev/null 2>&1
check "no arguments" "$?" 2
"$tools/linux" frobnicate > /dev/null 2>&1
check "unknown command" "$?" 2
"$tools/linux" swift > /dev/null 2>&1
check "swift without a package" "$?" 2
"$tools/linux" swift "$work" > /dev/null 2>&1
check "swift with a directory that isn't a package" "$?" 2
"$tools/linux" swift --memory 16 "$work/package" > /dev/null 2>&1
check "--memory without a unit" "$?" 2
"$tools/linux" exec hello > /dev/null 2>&1
check "exec of a bare name" "$?" 2

# Docker Hub: the newest Ubuntu base with an image (stonking has none; trixie is Debian's), slim apart from full.
export FAKE_UBUNTU="jammy noble resolute stonking"
export FAKE_HUB="$version-noble $version-noble-slim $version-resolute $version-resolute-slim $version-trixie $minor.0-stonking"
[[ "$version" == "$minor.0" ]] && FAKE_HUB="${FAKE_HUB% *}" # (the same patch: stonking would be newest)
out="$("$tools/linux" image 2> "$work/err")"
check "newest Ubuntu base" "$?/$out/$(cat "$work/err")" "0/swift:$version-resolute/"
out="$("$tools/linux" image --slim 2> /dev/null)"
check "newest Ubuntu base, slim" "$out" "swift:$version-resolute-slim"
out="$("$tools/linux" image --distro noble 2> /dev/null)"
check "--distro" "$out" "swift:$version-noble"
remembered="$version-resolute"
if [[ "$version" != "$minor.0" ]]; then
    remembered="$version-noble"
    # The compiler's patch beats a newer base: an older patch only on the older base, a newer base only for .0.
    forget
    out="$(FAKE_HUB="$version-noble $minor.0-resolute" "$tools/linux" image 2> "$work/err")"
    check "the compiler's patch first" "$?/$out/$(cat "$work/err")" "0/swift:$version-noble/"
fi
# Remembered for a day: Docker Hub isn't asked again.
out="$(FAKE_HUB='' "$tools/linux" image 2> /dev/null)"
check "remembered choice" "$out" "swift:$remembered"
forget
printf '%s\t%s\t%s\n' "$version-ubuntu-slim" "$(date +%s)" "$minor.0-noble-slim" > "$work/cache/linux-images.tsv"
out="$(FAKE_HUB='' "$tools/linux" image --slim 2> "$work/err")"
check "remembered lookup" "$?/$out" "0/swift:$minor.0-noble-slim"
if [[ "$version" != "$minor.0" ]]; then has "note for an older patch" "$(cat "$work/err")" "no image for Swift $version"; fi
unset FAKE_HUB FAKE_UBUNTU

# Docker Hub unreachable: the best local image (Ubuntu's list built in), with a note; none, or a stale choice, exits 2.
forget
printf '%s\t%s\t%s\n' "$version-ubuntu-slim" 1 "$minor.0-noble-slim" > "$work/cache/linux-images.tsv"
"$tools/linux" image --slim > /dev/null 2>&1
check "stale lookup, Docker Hub unreachable, nothing local" "$?" 2
out="$(FAKE_IMAGES="swift:$version-noble swift:$version-resolute other:1" "$tools/linux" image 2> "$work/err")"
check "local image" "$?/$out" "0/swift:$version-resolute"
has "note for a local image" "$(cat "$work/err")" "Docker Hub unreachable"
out="$("$tools/linux" image --image example/thing:1 2> /dev/null)"
check "--image" "$out" "example/thing:1"

tools_ref="experiments-swift:$version-resolute-tools-$(shasum -a 256 "$tools/lib/linux-tools.Containerfile" | cut -c1-8)"
export FAKE_IMAGES="swift:$version-resolute swift:$version-resolute-slim"
out="$("$tools/linux" image --tools 2> /dev/null)"
check "image --tools: the tools image, named for the full image and the Containerfile" "$out" "$tools_ref"
"$tools/linux" image --tools --slim > /dev/null 2>&1
check "image --tools --slim" "$?" 2

# The tools image, built when missing: the builder started for it (with the containers' DNS) and stopped after.
export FAKE_IMAGES="swift:$version-resolute swift:$version-resolute-slim"
FAKE_BUILDS="$work/builds" "$tools/linux" swift --dns 192.0.2.1 "$work/package" > /dev/null 2>&1
check "swift: builds the tools image" "$?" 0
built="$(cat "$work/builds")"
has "tools image: builder started with the DNS" "$built" "builder start --dns 192.0.2.1"
has "tools image: from the full image, with this tag" "$built" "--build-arg BASE=swift:$version-resolute --tag $tools_ref --file $tools/lib/linux-tools.Containerfile"
has "tools image: builder stopped after" "$(tail -1 "$work/builds")" "builder stop"
args="$(tr '\n' ' ' < "$work/args")"
has "swift: runs in the tools image" "$args" "$tools_ref swift build --scratch-path $(cd "$work/package" && pwd)/.build-linux/$version-resolute "
rm -f "$work/builds"
FAKE_BUILDER=running FAKE_BUILDS="$work/builds" "$tools/linux" swift "$work/package" > /dev/null 2>&1
lacks "tools image: a running builder left as it was" "$(cat "$work/builds")" "builder st"
rm -f "$work/builds"
export FAKE_IMAGES="swift:$version-resolute swift:$version-resolute-slim $tools_ref"
FAKE_BUILDS="$work/builds" "$tools/linux" swift "$work/package" > /dev/null 2>&1
[[ ! -e "$work/builds" ]]; rc=$?
check "tools image: not rebuilt when present" "$rc" 0
"$tools/linux" swift --image example/thing:1 "$work/package" > /dev/null 2>&1
has "swift: --image as given" "$(tr '\n' ' ' < "$work/args")" "example/thing:1 swift build"

FAKE_STATUS=7 "$tools/linux" swift "$work/package" test --filter Some > /dev/null 2>&1
check "swift: the container's exit status" "$?" 7
args="$(tr '\n' ' ' < "$work/args")"
package="$(cd "$work/package" && pwd)"
has "swift: linux/arm64" "$args" "--platform linux/arm64"
has "swift: resources" "$args" "--cpus "
has "swift: package mounted at its own path" "$args" "--volume $package:$package"
has "swift: working directory" "$args" "--workdir $package"
has "swift: cache volume" "$args" "--volume swift-linux-cache:/root/.cache"
has "swift: tools image, then the command with flags after the subcommand" "$args" \
    "$tools_ref swift test --scratch-path $package/.build-linux/$version-resolute -Xswiftc -target-cpu -Xswiftc apple-m1 -Xcc -mcpu=apple-m1 --filter Some"
"$tools/linux" swift --cpu generic --dns 192.0.2.1 --cpus 3 --memory 5G "$work/package" > /dev/null 2>&1
args="$(tr '\n' ' ' < "$work/args")"
check "swift: --cpu generic, default subcommand" "${args##*"$tools_ref "}" "swift build --scratch-path $package/.build-linux/$version-resolute "
has "swift: --dns" "$args" "--dns 192.0.2.1"
has "swift: --cpus and --memory" "$args" "--cpus 3 --memory 5G"
lacks "swift: one --dns only" "${args#*--dns 192.0.2.1}" "--dns"
"$tools/linux" swift "$work/package" test --traits Portable --scratch-path "$package/.build-linux/portable" > /dev/null 2>&1
args="$(tr '\n' ' ' < "$work/args")"
check "swift: their --scratch-path replaces the tool's" "${args##*"$tools_ref "}" \
    "swift test -Xswiftc -target-cpu -Xswiftc apple-m1 -Xcc -mcpu=apple-m1 --traits Portable --scratch-path $package/.build-linux/portable "

FAKE_BUSY_VOLUMES="swift-linux-cache swift-linux-cache-2" FAKE_CREATED="$work/created" \
    "$tools/linux" swift "$work/package" > /dev/null 2> "$work/err"
args="$(tr '\n' ' ' < "$work/args")"
has "swift: another cache volume while one is held" "$args" "--volume swift-linux-cache-3:/root/.cache"
check "swift: the volume created" "$(cat "$work/created")" "volume create swift-linux-cache-3"
has "swift: a note says so" "$(cat "$work/err")" "using swift-linux-cache-3"

# Runs starting together, before any container is listed as holding a volume: one volume each, free again after them.
mkfifo "$work/hold"
runs=()
for _ in 1 2 3 4; do
    FAKE_HOLD="$work/hold" "$tools/linux" swift "$work/package" > /dev/null 2>&1 &
    runs+=("$!")
done
for (( tries = 0; tries < 300; tries++ )); do # (30 s at most: a hang detector)
    [[ -f "$work/hold.volumes" && "$(wc -l < "$work/hold.volumes")" -ge 4 ]] && break
    sleep 0.1
done
exec 8<> "$work/hold"
printf '\n\n\n\n' >&8
wait "${runs[@]}"
exec 8>&-
check "swift: started together, a volume each" "$(sort "$work/hold.volumes" | tr '\n' ' ')" \
    "swift-linux-cache swift-linux-cache-2 swift-linux-cache-3 swift-linux-cache-4 "
"$tools/linux" swift "$work/package" > /dev/null 2>&1
has "swift: the first volume again once they've ended" "$(tr '\n' ' ' < "$work/args")" "--volume swift-linux-cache:/root/.cache"

"$tools/linux" exec "$work/programs/hello" one two > /dev/null 2>&1
check "exec" "$?" 0
args="$(tr '\n' ' ' < "$work/args")"
programs="$(cd "$work/programs" && pwd)"
has "exec: slim image, the program and its arguments" "$args" "swift:$version-resolute-slim $programs/hello one two"
has "exec: the program's directory mounted" "$args" "--volume $programs:$programs"

# list and prune, in directories of the test's own (never the repository's or ~/Scratch's builds, nor real SDKs).
forget
export EXPERIMENTS_LINUX_TOOLCHAINS='' EXPERIMENTS_LINUX_SEARCH="$work/scratch" EXPERIMENTS_SWIFT_SDKS="$work/sdks" \
    FAKE_DELETED="$work/deleted" FAKE_VOLUME="$work/volume.img"
export FAKE_IMAGES="swift:$version-resolute swift:$version-resolute-slim swift:$version-noble swiftlang/swift:nightly-main-noble ubuntu:24.04 $tools_ref experiments-swift:$version-resolute-tools-00000000" \
    FAKE_BUILDER=stopped
export FAKE_CONTAINERS="c1,docker.io/library/swift:$version-resolute,running c2,docker.io/library/swift:$version-noble,stopped c3,docker.io/library/ubuntu:24.04,stopped"
builds="$work/scratch/probe.noindex/pkg/.build-linux"
mkdir -p "$builds/$version-resolute" "$builds/$version-noble" "$builds/static-$version" "$builds/static-5.10.1" \
    "$builds/portable" "$work/elsewhere" "$work/sdks/swift-$version-RELEASE_static-linux-0.1.0.artifactbundle" \
    "$work/sdks/swift-5.10.1-RELEASE_static-linux-0.0.1.artifactbundle" "$work/sdks/swift-$version-RELEASE_wasm.artifactbundle"
touch "$work/volume.img"
echo "$work/elsewhere" >> "$work/cache/linux-builds.txt"
row() { awk -F'\t' -v k="$2" -v i="$3" '$1 == k && $2 == i { print $4 "\t" $5 }' <<< "$1"; }
listed="$("$tools/linux" list 2> /dev/null)"
check "list: current image" "$(row "$listed" image "swift:$version-resolute" | cut -f1)" current
check "list: current slim image" "$(row "$listed" image "swift:$version-resolute-slim" | cut -f1)" current
check "list: an older base's image" "$(row "$listed" image "swift:$version-noble")" "stale	container image delete swift:$version-noble"
check "list: a nightly no toolchain uses" "$(row "$listed" image swiftlang/swift:nightly-main-noble | cut -f1)" stale
lacks "list: other images left out" "$listed" ubuntu
check "list: current tools image" "$(row "$listed" image "$tools_ref" | cut -f1)" current
check "list: a tools image from an older Containerfile" "$(row "$listed" image "experiments-swift:$version-resolute-tools-00000000" | cut -f1)" stale
check "list: a stopped image builder" "$(row "$listed" builder buildkit)" "stopped	container builder delete"
check "list: a running container" "$(row "$listed" container c1 | cut -f1)" running
check "list: a stopped container" "$(row "$listed" container c2)" "stopped	container delete c2"
lacks "list: other images' containers left out" "$listed" $'container\tc3'
check "list: the cache volume" "$(row "$listed" volume swift-linux-cache | cut -f1)" cache
check "list: current build" "$(row "$listed" build "$builds/$version-resolute" | cut -f1)" current
check "list: an older base's build" "$(row "$listed" build "$builds/$version-noble" | cut -f1)" stale
check "list: current static build" "$(row "$listed" build "$builds/static-$version" | cut -f1)" current
check "list: an older version's static build" "$(row "$listed" build "$builds/static-5.10.1" | cut -f1)" stale
check "list: a custom build" "$(row "$listed" build "$builds/portable" | cut -f1)" custom
check "list: a build outside .build-linux" "$(row "$listed" build "$work/elsewhere" | cut -f1)" custom
check "list: current SDK" "$(row "$listed" sdk "swift-$version-RELEASE_static-linux-0.1.0" | cut -f1)" current
check "list: an older SDK" "$(row "$listed" sdk swift-5.10.1-RELEASE_static-linux-0.0.1 | cut -f1)" stale
lacks "list: other SDKs left out" "$listed" wasm
pruned="$("$tools/linux" prune --dry-run 2> /dev/null)"
check "prune --dry-run: the stale items" "$(grep -c '^would remove' <<< "$pruned")" 8
[[ ! -e "$work/deleted" && -d "$builds/$version-noble" ]]; rc=$?
check "prune --dry-run: nothing removed" "$rc" 0
"$tools/linux" prune > /dev/null 2>&1
check "prune" "$?" 0
check "prune: stale images and stopped containers" "$(sort "$work/deleted" | tr '\n' ' ')" \
    "builder delete delete c2 image delete experiments-swift:$version-resolute-tools-00000000 image delete swift:$version-noble image delete swiftlang/swift:nightly-main-noble "
[[ ! -e "$builds/$version-noble" && ! -e "$builds/static-5.10.1" && ! -e "$work/sdks/swift-5.10.1-RELEASE_static-linux-0.0.1.artifactbundle" ]]; rc=$?
check "prune: stale builds and SDKs" "$rc" 0
[[ -d "$builds/$version-resolute" && -d "$builds/static-$version" && -d "$builds/portable" && -d "$work/sdks/swift-$version-RELEASE_static-linux-0.1.0.artifactbundle" ]]; rc=$?
check "prune: current and custom ones kept" "$rc" 0
rm -f "$work/deleted"
"$tools/linux" prune --all > /dev/null 2>&1
check "prune --all" "$?" 0
deleted="$(sort "$work/deleted" | tr '\n' ' ')"
has "prune --all: current images" "$deleted" "image delete swift:$version-resolute image delete swift:$version-resolute-slim"
has "prune --all: the volume" "$deleted" "volume delete swift-linux-cache"
lacks "prune --all: never a running container" "$deleted" c1
[[ ! -e "$builds/$version-resolute" && ! -e "$builds/portable" && ! -e "$work/sdks/swift-$version-RELEASE_static-linux-0.1.0.artifactbundle" && ! -e "$work/cache/linux-images.tsv" ]]; rc=$?
check "prune --all: builds, SDKs, caches" "$rc" 0
[[ -d "$work/elsewhere" && -d "$work/sdks/swift-$version-RELEASE_wasm.artifactbundle" ]]; rc=$?
check "prune --all: never outside a .build-linux, nor other SDKs" "$rc" 0
check "prune --all: gone builds forgotten" "$(cat "$work/cache/linux-builds.txt")" "$work/elsewhere"
