#!/usr/bin/perl
# baseline-fixture.pl NAME < ROWS: a baseline as package-benchmark saves it, for the checks of bench-table and
# slim-baselines. Written to .benchmarkBaselines/TARGET/NAME/results.json in the current folder. Not a check itself.
#
# ROWS, |-separated: target, benchmark, metric (`wallClock`, or `custom:NAME:larger:plain`: `larger` or `smaller` is
# better, `scaled` or `plain`), scaling factor, units, chosen units (0: chosen by the tool), larger or smaller, samples
# (`5000x10 7`: value x count), and optionally `max=N`, a largest value that isn't the samples' (a damaged histogram).
use strict;
use warnings;
my $name = shift;
my %results;
while (<STDIN>) {
    chomp;
    next unless length;
    my ($target, $benchmark, $metric, $scaling, $units, $chosen, $polarity, $samples, $damage) = split /\|/;
    my (%count, $total, $smallest, $largest);
    for my $sample (split " ", $samples) {
        my ($value, $count) = split /x/, $sample;
        $count //= 1;
        $total += $count;
        $largest = $value if !defined $largest || $value > $largest;
        $smallest = $value if $value > 0 && (!defined $smallest || $value < $smallest);
        my $bucket = 0;
        $bucket++ while $value >= 2048 << $bucket;
        $count{($bucket << 10) + ($value >> $bucket)} += $count;
    }
    # As a new histogram: 20 buckets, up to about 10^9, and more when a value needs them.
    my $buckets = 20;
    $buckets++ while $largest >= 2048 << ($buckets - 1);
    $largest = $1 if ($damage // "") =~ /^max=(\d+)$/;
    my $counts = join ",", map { $count{$_} // 0 } 0 .. ($buckets + 1) * 1024 - 1;
    my $metricText = "{\"$metric\":{}}";
    if ($metric =~ /^custom:([^:]+):(larger|smaller):(scaled|plain)$/) {
        $metricText = sprintf '{"custom":{"_0":"%s","polarity":{"%s":{}},"useScalingFactor":%s}}', $1,
            $2 eq "larger" ? "prefersLarger" : "prefersSmaller", $3 eq "scaled" ? "true" : "false";
    }
    push @{$results{$target}{$benchmark}}, sprintf '{"metric":%s,"timeUnits":"%s","scalingFactor":%d,"warmupIterations":0,"tags":{},'
        . '"statistics":{"prefersLarger":%s,"timeUnits":%d,"_cacheUnits":0,"_cachedPercentiles":[],"_cachedPercentilesHistogramCount":0,'
        . '"histogram":{"autoResize":true,"counts":[%s],"_totalCount":%d,"minNonZeroValue":%s,"maxValue":%d,"unitMagnitude":0,'
        . '"subBucketHalfCountMagnitude":10,"numberOfSignificantValueDigits":3,"lowestDiscernibleValue":1,"subBucketMask":2047,'
        . '"leadingZeroCountBase":53,"bucketCount":%d,"highestTrackableValue":%d}}}',
        $metricText, $units, $scaling, $polarity eq "larger" ? "true" : "false", $chosen, $counts, $total,
        $smallest // "18446744073709551615", $largest, $buckets, (2048 << ($buckets - 1)) - 1;
}
for my $target (keys %results) {
    my $folder = ".benchmarkBaselines";
    for my $part ("", $target, $name) {
        $folder .= "/$part" if length $part;
        mkdir $folder;
    }
    open my $file, ">", "$folder/results.json" or die "$folder/results.json: $!\n";
    print $file "{\"baselineName\":\"$name\",\"machine\":{\"hostname\":\"test\",\"processors\":1,\"processorType\":\"arm64\",\"memory\":1,\"kernelVersion\":\"test\"},\"results\":[",
        join(",", map { "{\"target\":\"$target\",\"name\":\"$_\"},[" . join(",", @{$results{$target}{$_}}) . "]" } sort keys %{$results{$target}}), "]}";
}
