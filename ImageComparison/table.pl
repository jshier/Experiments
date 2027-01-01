# table.pl LINES: ./compare's lines as tables, a decoder a row and a kind of image a column (as Markdown). A line has, by tabs: decoder, path, width, height,
# bytes made, the best time in ns, instructions and cycles a decoding, and the pixels' checksum.
use strict; use warnings;
my (%time, %pixels, %count, %images, @decoders, @kinds, %libpng, %total, @lines);
our $ARGV_NAME = $ARGV[0];
while (<>) {
    chomp; my @f = split /\t/; push @lines, \@f;
    my ($decoder, $path, $width, $height, undef, $ns, $instructions, $cycles, $sum) = @f;
    my ($kind) = $path =~ m{([^/]+)/[^/]+$};
    push @decoders, $decoder unless exists $count{$decoder};
    push @kinds, $kind unless grep { $_ eq $kind } @kinds;
    $time{$decoder}{$kind} += $ns; $pixels{$decoder}{$kind} += $width * $height; $count{$decoder}++; $images{$decoder}{$kind}++;
    # (The images that were made here aren't in the totals.)
    if ($kind !~ /^made_/) { my $t = $total{$decoder} //= [0, 0, 0, 0]; $t->[0] += $width * $height; $t->[1] += $ns; $t->[2] += $cycles; $t->[3] += $instructions }
    $libpng{$path} = $sum if $decoder eq 'libpng';
}
die "no lines of libpng's, which the others are compared with\n" unless %libpng;
# A decoder that can't do some images of a kind has no speed for it: that of the ones it can isn't of the same images as the others'.
my @skipped;
for my $decoder (@decoders) {
    for my $kind (@kinds) {
        my ($did, $all) = ($images{$decoder}{$kind} // 0, $images{libpng}{$kind}); next if $did == $all;
        push @skipped, "$decoder: $did of the $all images of $kind\n" if $did > 0; delete $time{$decoder}{$kind};
    }
}
# Decoders in kinds they can't do aren't in the totals' comparison: those are of the suite's kinds, and "made" ones by themselves.
my @suite = grep { !/^made_/ } @kinds;
sub speed { my ($decoder, @of) = @_; my ($p, $t) = (0, 0); for (@of) { return undef unless $time{$decoder}{$_}; $p += $pixels{$decoder}{$_}; $t += $time{$decoder}{$_} } $t ? $p * 1e3 / $t : undef }
sub mean { my $decoder = shift; my $log = 0; for (@suite) { my $s = speed($decoder, $_) // return undef; $log += log $s } @suite ? exp($log / @suite) : undef }
sub cell { my $v = shift; defined $v ? sprintf('%.0f', $v) : '–' }
my %all = map { $_ => speed($_, @suite) // 0 } @decoders;
@decoders = sort { $all{$b} <=> $all{$a} } @decoders;
print "Millions of pixels a second:\n\n| | ", join(' | ', @decoders), " |\n|---|", '---:|' x @decoders, "\n";
for my $kind (@kinds) { print "| $kind | ", join(' | ', map { cell(speed($_, $kind)) } @decoders), " |\n" }
print "| **all of the suite** | ", join(' | ', map { cell(speed($_, @suite)) } @decoders), " |\n";
print "| geometric mean of its kinds | ", join(' | ', map { cell(mean($_)) } @decoders), " |\n";
sub each_pixel { my ($decoder, $which) = @_; defined speed($decoder, @suite) ? sprintf '%.1f', $total{$decoder}[$which] / $total{$decoder}[0] : '–' }
print "| cycles a pixel, all of the suite | ", join(' | ', map { each_pixel($_, 2) } @decoders), " |\n";
print "| instructions a pixel, all of the suite | ", join(' | ', map { each_pixel($_, 3) } @decoders), " |\n\n";
print "Decoded only ", $_ for @skipped;
# As the file has them, pixels may differ by the decoders' choices: the bytes of 16-bit samples swapped, palettes looked up. As RGBA only ImageIO's may, which
# converts colors.
my $strict = $ARGV_NAME !~ /native/;
my (%differ, $is);
for my $f (@lines) { push @{$differ{$f->[0]}}, $f->[1] if defined $libpng{$f->[1]} && $f->[8] ne $libpng{$f->[1]} }
for my $decoder (@decoders) {
    my @bad = @{$differ{$decoder} // []}; next unless @bad;
    printf "%s: %d of %d images differ from libpng's, such as %s\n", $decoder, scalar @bad, $count{$decoder}, $bad[0];
    $is = 1 if $decoder =~ /BytesImage/ || $strict && $decoder !~ /ImageIO/;
}
print "The pixels are libpng's in every image", (%differ ? ' for the others' : ''), ".\n" unless $is;
exit($is ? 1 : 0);
