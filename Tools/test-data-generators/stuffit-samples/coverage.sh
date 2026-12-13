#!/bin/bash
# coverage.sh [SAMPLES [EXTRACT]]: prints coverage.tsv for every file of the stuffit-samples set (default: `Tools/test-data
# path stuffit-samples`; except txt/tsv/md) with lsar and unar 1.10.8: format, methods, entries, encryption, unar's
# verdict. EXTRACT (default: a new temporary directory) receives unar's trees.
S=${1:-$(cd "$(dirname "$0")/../../.." && Tools/test-data path stuffit-samples)}
X=${2:-$(mktemp -d)}
cd "$S" || exit 2
pw_for() {
  case "$1" in
    ssokolow-stuffit-test-files/*password*) echo password ;;
    StuffIt-Go/*password123*) echo password123 ;;
    XADMaster/123456789012*) echo 123456789012 ;;
    XADMaster/1234567.*) echo 1234567 ;;
    kasper5/holy*) echo holy ;;
    kasper5/ii\$Qcq*) echo 'ii$Qcq' ;;
    *) [ -f "$S/passwords.tsv" ] && awk -F'\t' -v p="$1" '$1==p{print $2}' "$S/passwords.tsv" ;;
  esac
}
classify() {
  local f="$1" outer="$2" head
  head=$(head -c 128 "$f" | LC_ALL=C tr -c '[:print:]' '.')
  local hex; hex=$(xxd -p -l 4 "$f")
  case "$head" in
    MZ*) echo sea-win; return ;;
    esac
  head -c 4096 "$f" | LC_ALL=C grep -aq "(This file must be converted" && { echo wrapped-hqx; return; }
  [ "$hex" = "00051600" ] && { echo wrapped-as; return; }
  [ "$hex" = "00051607" ] && { echo wrapped-ad; return; }
  [ "$outer" = "MacBinary" ] && { echo wrapped-bin; return; }
  local h128; h128=$(tail -c +129 "$f" 2>/dev/null | head -c 14 | LC_ALL=C tr -c "[:print:]" ".")
  [ -z "$outer" ] && [ "${h128:10:4}" = "rLau" ] && { echo "wrapped-bin(header-lsar-rejects)"; return; }
  [ -z "$outer" ] && [ "${h128:0:15}" = "StuffIt (c)1997" ] && { echo "wrapped-bin(header-lsar-rejects)"; return; }
  local kind=other
  case "$head" in
    "StuffIt (c)1997"*) kind=sit5 ;;
    StuffIt\!*|StuffIt\?*) kind=sitx ;;
    *) [ "${head:10:4}" = "rLau" ] && kind=classic ;;
  esac
  case "$f" in *.sea) [ "$kind" != other ] && kind="sea-mac($kind)";; esac
  case "$f" in *.part*|*.[0-9][0-9][0-9]|*.s[0-9]) kind="segmented($kind)";; esac
  echo "$kind"
}
printf 'path\tformat\tlsar_format\tdata_methods\trsrc_methods\tentries\tdirs\tencrypted\tunar\n'
find . -type f ! -name '*.txt' ! -name '*.tsv' ! -name '*.md' ! -name '.*' | sed 's|^\./||' | sort | while IFS= read -r f; do
  pw=$(pw_for "$f")
  pargs=(); [ -n "$pw" ] && pargs=(-p "$pw")
  j=$(lsar -j "${pargs[@]}" "$f" 2>/dev/null)
  if [ -z "$j" ] || ! printf %s "$j" | jq -e .lsarContents >/dev/null 2>&1; then
    printf '%s\t%s\tlsar-failed\t\t\t\t\t%s\t%s\n' "$f" "$(classify "$f" "")" "${pw:+yes:$pw}" "lsar:$(lsar "${pargs[@]}" "$f" 2>&1 | tail -1 | cut -c1-70)"; continue
  fi
  outer=$(printf %s "$j" | jq -r '.lsarFormatName // ""')
  inner=$(printf %s "$j" | jq -r '.lsarInnerFormatName // ""')
  fmt=$(classify "$f" "$outer")
  lf="$outer"; [ -n "$inner" ] && lf="$outer>$inner"
  m() { printf %s "$j" | jq -r --argjson r "$1" '[(.lsarContents // [])[]|select((.XADIsDirectory//false)|not)|select((.XADIsResourceFork//false)==$r)|(.XADCompressionName//"?")+(if .StuffItCompressionMethod then "(\(.StuffItCompressionMethod))" else "" end)]|unique|join(",")'; }
  out="$X/$(printf %s "$f" | tr '/ $' '___')"
  log=$(unar -o "$out" -f -D "${pargs[@]}" "$f" 2>&1); rc=$?
  if [ $rc -eq 0 ] && ! printf %s "$log" | grep -qiE 'fail|error|wrong|unsupported|not supported'; then u=ok; else u="FAIL($rc):$(printf %s "$log" | grep -iE 'fail|error|wrong|unsupported' | head -1 | tr '\t' ' ' | cut -c1-80)"; fi
  # A wrapper lsar doesn't look into (AppleSingle, or MacBinary/BinHex around StuffIt X): analyze the unwrapped data fork
  case "$fmt" in wrapped-*)
    if [ -z "$inner" ] && [ "$(find "$out" -type f | wc -l | tr -d ' ')" = 1 ]; then
      ifile=$(find "$out" -type f)
      j2=$(lsar -j "${pargs[@]}" "$ifile" 2>/dev/null)
      if printf %s "$j2" | jq -e .lsarContents >/dev/null 2>&1; then
        j="$j2"; lf="$outer>(unwrapped)$(printf %s "$j2" | jq -r .lsarFormatName)"
        log=$(unar -o "$out.inner" -f -D "${pargs[@]}" "$ifile" 2>&1); rc=$?
        if [ $rc -eq 0 ] && ! printf %s "$log" | grep -qiE 'fail|error|wrong|unsupported|not supported'; then u="ok(unwrapped)"; else u="FAIL-unwrapped($rc):$(printf %s "$log" | grep -iE 'fail|error|wrong|unsupported' | head -1 | tr '\t' ' ' | cut -c1-80)"; fi
      else
        lf="$outer>(unwrapped)lsar-failed"; j='{"lsarContents":[]}'
        u="unwrap-ok;inner:$(lsar "${pargs[@]}" "$ifile" 2>&1 | grep -iE 'fail|error' | head -1 | cut -c1-70)"
      fi
    fi;;
  esac
  dm=$(m false); rm_=$(m true)
  n=$(printf %s "$j" | jq '[(.lsarContents // [])[]|select((.XADIsDirectory//false)|not)]|length')
  d=$(printf %s "$j" | jq '[(.lsarContents // [])[]|select(.XADIsDirectory//false)]|length')
  enc=$(printf %s "$j" | jq -r 'if any((.lsarContents // [])[]; .XADIsEncrypted//false) then "yes" else "no" end')
  if [ "$enc" = yes ]; then enc="yes:${pw:-unknown}"; elif [ -n "$pw" ]; then enc="yes:$pw(lsar-unflagged)"; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$f" "$fmt" "$lf" "$dm" "$rm_" "$n" "$d" "$enc" "$u"
done
