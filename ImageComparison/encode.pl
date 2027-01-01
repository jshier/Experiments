# encode.pl LINES: `./compare encode`'s lines as a table (Markdown), an encoder a row, the largest files last. A line has, by tabs: encoder, path (its kind up to `@`), width, height, bytes of pixels, the
# best time in ns, instructions and cycles an encoding, the file's size, and `ok` if it has the same pixels.
use strict; use warnings;
my (%of, %kinds, %sums, $isBad);
while (<>) {
    chomp; my ($name, $path, undef, undef, $count, $ns, $instructions, $cycles, $size, $is) = split /\t/;
    my ($kind) = $path =~ m{([^/@]+)@[^/]+$};
    if ($is ne 'ok') { print "$name: $path has other pixels\n"; $isBad = 1 }
    my $t = $of{$name} //= [0, 0, 0, 0, 0];
    $t->[0] += $count; $t->[1] += $size; $t->[2] += $ns; $t->[3] += $cycles; $t->[4] += $instructions;
    my $group = $kind =~ /photo/ ? 'photos' : $kind =~ /screenshot/ ? 'screenshots' : $kind =~ /icon|pngimg/ ? 'drawings' : 'textures';
    $sums{$name}{$group}[0] += $count; $sums{$name}{$group}[1] += $size; $sums{$name}{$group}[2] += $ns;
}
# Everybody's sums are of the same images, or they say nothing.
my ($most) = sort { $b <=> $a } map { $_->[0] } values %of;
for my $name (sort keys %of) { if ($of{$name}[0] != $most) { print "$name didn't encode every image\n"; $isBad = 1 } }
my @groups = qw(photos screenshots drawings textures);
for my $threads (0, 1) {
    my @names = sort { $of{$a}[1] / $of{$a}[0] <=> $of{$b}[1] / $of{$b}[0] } grep { (/threads/ ? 1 : 0) == $threads } keys %of; next unless @names;
    print $threads ? "\nEight threads:\n\n" : "One thread:\n\n";
    print "| | size, % of the pixels' bytes | MB/s | cycles a byte | instructions a byte | ", join(' | ', map { "$_: size, MB/s" } @groups), " |\n|---|---:|---:|---:|---:|", '---:|' x @groups, "\n";
    my $fastest = 0;
    for my $name (@names) {
        my $t = $of{$name}; my $speed = $t->[0] * 1e3 / $t->[2];
        # Bold: nobody makes files as small any faster.
        my $is = $speed > $fastest; $fastest = $speed if $is;
        printf "| %s | %.2f | %.0f | %.2f | %.2f | %s |\n", $is ? "**$name**" : $name, 100 * $t->[1] / $t->[0], $speed, $t->[3] / $t->[0], $t->[4] / $t->[0],
            join(' | ', map { my $g = $sums{$name}{$_}; $g ? sprintf('%.1f, %.0f', 100 * $g->[1] / $g->[0], $g->[0] * 1e3 / $g->[2]) : '–' } @groups);
    }
}
print "\nBold: nobody makes files as small any faster.\n";
exit($isBad ? 1 : 0);
