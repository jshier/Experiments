#!/bin/bash
# make-varied.sh OUTPUT_DIR: JSON texts whose parts can't be foreseen, for JSONComparison: a parser is read the same text many times, and a CPU learns a small one's
# jumps by heart, which no program that reads messages once has.
#
#   varied.json            5,000 messages of ten members, always in the same order: numbers of 1 to 14 digits, strings of up to 40 characters, a few escapes
#   shuffled.json          the same with each message's members in an order of its own, and one in eight left out
#   twitter-shuffled.json, citm_catalog-shuffled.json
#                          json-corpus' texts, each object's members in an order of its own, twitter's statuses eight times (another order each time), without blanks:
#                          the same values for the types that JSONComparison/Typed reads
#
# Writes only inside TestData/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../lib/testdata.sh"
out="${1:?usage: make-varied.sh OUTPUT_DIR}"
in_testdata "$out"
mkdir -p "$out"
perl "$here/vary.pl" "$here/../../../TestData/json-corpus/jsonexamples" "$out"
