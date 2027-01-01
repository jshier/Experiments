#!/bin/bash
# Tools/bench-rivals with a `swift` and a BenchmarkTool made here: which rows run and in which order, the verdicts, and that a row that fails or gives nothing stops it.
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-bench-rivals.XXXXXX")"
trap 'rm -rf "$work"' EXIT
failed=0
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; failed=1; fi; }

mkdir -p "$work/bin" "$work/products" "$work/package/Benchmarks"
touch "$work/package/Benchmarks/Package.swift"
printf '#!/bin/bash\nif [[ "$*" == *--show-bin-path* ]]; then echo "%s/products"; fi\n' "$work" > "$work/bin/swift"
# Its rows' cycles by round are in the file `values`: "name<tab>first round<tab>second…"; the time is a fourth of them.
cat > "$work/products/BenchmarkTool" <<'EOF2'
#!/usr/bin/perl
use strict; use warnings;
my %option; while (@ARGV) { my $name = shift; $option{$name} = $name eq "--no-progress" ? 1 : shift }
my $folder = $0 =~ s{/[^/]*$}{}r; my %values;
open my $values, "<", "$folder/values"; while (<$values>) { chomp; my ($name, @of) = split /\t/; $values{$name} = \@of }
if ($option{"--command"} eq "list") { print "\nTarget 'Suite' available benchmarks:\n"; print "$_\n" for sort keys %values; exit 0 }
my ($name) = grep { /^(?:$option{"--filter"})$/ } sort keys %values;
open my $log, ">>", "$folder/log"; print $log "$name\n"; my $round = 0; seek $log, 0, 0; close $log;
open $log, "<", "$folder/log"; chomp(my @ran = <$log>); $round = grep { $_ eq $name } @ran;
my $value = $values{$name}[$round - 1]; exit 1 if $value eq "fails"; exit 0 if $value eq "nothing";
open my $csv, ">", $option{"--path"} . "/Current_run.influx.csv"; my $quoted = $name =~ /,/ ? "\"$name\"" : $name;
print $csv "Suite,host,arm64,32,256,Darwin,$_->[0],K,$quoted,50.0,$_->[1],1,200,2,2026\n" for ["Cycles", $value], ["Time (wall clock)", $value / 4], ["Instructions", 10 * $value];
EOF2
chmod +x "$work/bin/swift" "$work/products/BenchmarkTool"
# The tool looks for packages in the repository: a path that leaves it finds this one.
package="$(perl -MFile::Spec -MCwd=realpath -e 'print File::Spec->abs2rel(realpath($ARGV[0]), realpath($ARGV[1]))' "$work/package" "$here/../..")"
run() { rm -f "$work/products/log"; PATH="$work/bin:$PATH" "$here/../bench-rivals" "$@" 2> "$work/errors"; }

printf '%s\t%s\t%s\t%s\n' 'Sum 1,000 B (+): Bytes' 100 101 100 'Sum 1,000 B (+): Bytes, unrolled' 300 300 300 'Sum 1,000 B (+): Rival' 200 200 202 'Sum 1,000 B (+): Slow' 400 400 400 \
    'Hash: Bytes' 100 104 100 'Hash: Rival' 99 99 99 'Alone: Bytes' 1 1 1 'Allocations: Hash: Bytes' 0 0 0 'Allocations: Hash: Rival' 0 0 0 > "$work/products/values"
out="$(run "$package" Suite)"
check "a win, a loss, and a tie, by cycles" "$(cut -f1,2,8 <<< "$out" | grep Bytes | tr '\t' '|' | tr '\n' ';')" \
    "Hash|Bytes|tie 1.010 Rival;Sum 1,000 B (+)|Bytes|won 0.500 Rival;Sum 1,000 B (+)|Bytes, unrolled|lost 1.500 Rival;"
check "by time too, a fourth of the cycles" "$(grep -F 'Sum 1,000 B (+)'$'\t''Bytes'$'\t' <<< "$out" | cut -f3-9 | tr '\t' '|')" "100|1.0|25|1.0|1000|won 0.500 Rival|won 0.500 Rival"
check "rows without a rival and allocations don't run" "$(grep -cE '^(Alone|Allocations)' "$work/products/log")" 0
check "each row runs once a round" "$(sort "$work/products/log" | uniq -c | awk '{ print $1 }' | sort -u)" 3
check "another one is first each round" "$(grep '^Hash' "$work/products/log" | awk 'NR % 2' | tr '\n' ';')" "Hash: Bytes;Hash: Rival;Hash: Bytes;"
check "a filter is all of what's compared" "$(run --list "$package" Suite 'Has.' | tr '\t' '|' | tr '\n' ';')" "Hash|Bytes;Hash|Rival;"
run "$package" Suite 'Has' > /dev/null
check "a filter that matches nothing exits 1" "$?" 1
printf 'Hash: Bytes\t1\t1\t1\nHash: Rival\t1\tfails\t1\n' > "$work/products/values"
run "$package" Suite > /dev/null
check "a row that fails stops it" "$? $(grep -c 'Hash: Rival failed' "$work/errors")" "2 1"
printf 'Hash: Bytes\t1\t1\t1\nHash: Rival\t1\tnothing\t1\n' > "$work/products/values"
run "$package" Suite > /dev/null
check "a row that gives nothing stops it" "$? $(grep -c 'Hash: Rival gave nothing' "$work/errors")" "2 1"
exit $failed
