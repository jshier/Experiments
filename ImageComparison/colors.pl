# colors.pl LINES: `./compare color`'s lines as a table, a converter a row and a pair of spaces with an image a column (as Markdown). A line has, by tabs: spaces, converter, path, 0, 0, pixels, the best
# time in ns, instructions, cycles, and for all but BytesImage's timing the largest difference from the exact colors and the share that differs, in percent. Exit 1 if BytesImage is more than a step off.
use strict; use warnings;
my (%cell, @columns, @names, %off);
while (<>) {
    chomp; my ($spaces, $name, $path, undef, undef, $pixels, $ns, $instructions, $cycles, $most, $share) = split /\t/;
    my ($file) = $path =~ m{([^/]+)$};
    my $column = "$spaces, $file";
    push @columns, $column unless grep { $_ eq $column } @columns;
    push @names, $name unless grep { $_ eq $name } @names;
    @{$cell{$name}{$column}}{qw(speed instructions cycles)} = ($ns ? $pixels * 1e3 / $ns : 0, $instructions / $pixels, $cycles / $pixels) if $instructions;
    @{$cell{$name}{$column}}{qw(most share)} = ($most, $share) if defined $most;
}
print "Millions of pixels a second, cycles a pixel, the largest difference in steps of 8 bits, and the share of samples that differ:\n\n| | ", join(' | ', @names), " |\n|---|", '---:|' x @names, "\n";
for my $column (@columns) {
    print "| $column | ", join(' | ', map { my $c = $cell{$_}{$column}; $c && defined $c->{speed} ? sprintf('%.0f, %.1f, %d, %.1f%%', $c->{speed}, $c->{cycles}, $c->{most} // -1, $c->{share} // 0) : '–' } @names), " |\n";
}
my @bad = grep { ($cell{BytesImage}{$_}{most} // 99) > 1 } @columns;
print "\nBytesImage is more than a step off: @bad\n" if @bad;
exit(@bad ? 1 : 0);
