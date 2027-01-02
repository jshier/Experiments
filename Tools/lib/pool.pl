# pool.pl CORES COUNT WEIGHTS: runs `run_bundle LINE` (an exported Bash function) for each line `ROOT|PACKAGE|BUNDLE|SANITIZER` of stdin: the longest first, at most
# COUNT at once, and together at most CORES cores' worth, one alone whatever it takes. WEIGHTS has what they took the last time, a line each: package,
# bundle's name (and its sanitizer), cores kept busy, seconds. One that hasn't run yet counts as half the cores, and goes first.
use strict; use warnings;
my ($cores, $count, $weights) = @ARGV;
my %known;
if (open my $file, '<', $weights) { while (<$file>) { chomp; my @part = split /\t/; $known{"$part[0]\t$part[1]"} = [@part[2, 3]] if @part == 4 } }
my @waiting = sort { $b->[1] <=> $a->[1] } map {
    chomp;
    my (undef, $package, $bundle, $sanitizer) = split /\|/;
    my ($name) = $bundle =~ m{([^/]*)\.xctest$};
    $name .= "-$sanitizer" if $sanitizer;
    my ($busy, $seconds) = @{$known{"$package\t$name"} // [$cores / 2, 9999]};
    [$busy > $cores ? $cores : $busy, $seconds, $_]
} <STDIN>;
my (%running, $busy);
$busy = 0;
$SIG{INT} = $SIG{TERM} = $SIG{HUP} = sub { kill 'TERM', keys %running; exit 130 };
while (@waiting || %running) {
    my ($next) = grep { !%running || keys %running < $count && $busy + $waiting[$_][0] <= $cores } 0..$#waiting;
    if (defined $next) {
        my ($job) = splice @waiting, $next, 1;
        my $child = fork // die "error: fork: $!\n";
        if ($child == 0) { exec '/bin/bash', '-c', 'run_bundle "$1"', '_', $job->[2] or die "error: bash: $!\n" }
        $running{$child} = $job->[0];
        $busy += $job->[0];
        next;
    }
    my $ended = wait;
    last if $ended < 0;
    $busy -= delete $running{$ended} // 0;
}
