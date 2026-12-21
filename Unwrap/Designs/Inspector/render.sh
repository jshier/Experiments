#!/bin/zsh
# Renders the inspector designs to Images/ from real listings.
#   ./render.sh [DESIGN…]     map, layers, stream, browser (default: all)
# Listings come from `unwrap list -j` (NativeArchives' release build) over Xcode's .aea in ~/Scratch (the user's,
# read only) and archive-coverage's tree-ditto.zip, kept in ~/Scratch/inspector-designs.noindex (not the repository).
set -euo pipefail

here=${0:A:h}
root=${here:h:h:h}
data=$HOME/Scratch/inspector-designs.noindex
unwrap=$root/NativeArchives/.build/release/unwrap
mkdir -p "$data" "$here/Images"

listing() { # ARCHIVE NAME
    if [[ ! -s $data/$2.tsv ]]; then
        [[ -x $unwrap ]] || { print -u2 "build unwrap first: (cd $root/NativeArchives && swift build -c release -j 8 --product unwrap)"; exit 2; }
        "$unwrap" list -j "$1" > "$data/$2.jsonl"
        jq -r '[.path, .kind, (.size // -1), (.storedSize // -1), (.mode // "")] | @tsv' "$data/$2.jsonl" > "$data/$2.tsv"
    fi
}
listing "$HOME/Scratch/Xcode_27.3_Release_Candidate.aea" xcode
listing "$root/TestData/archive-coverage/tree-ditto.zip" tree-zip

binary=$data/render
xcrun swiftc -parse-as-library -O -swift-version 6 \
    -o "$binary" \
    "$here"/Prototypes/*.swift "$here"/Prototypes/Render/main.swift "$root"/Unwrap/Unwrap/Design/*.swift
"$binary" "$data" "$here/Images" "$@"
