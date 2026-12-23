#!/usr/bin/perl
# hostile.pl DIR: tar archives whose sparse maps are wrong, in the four encodings (GNU type S, pax 0.0, 0.1, 1.0), and
# DIR/manifest.tsv: archive, encoding, case. `ok` in each encoding is right, so a reader can tell the writer's layout
# from the fault. Each archive has one sparse member, `sparse`, then a plain member, `after` (`intact\n`).
use strict;
use warnings;

my ($dir) = @ARGV;
die "usage: hostile.pl DIR\n" unless defined $dir;
mkdir $dir or die "hostile: $dir: $!\n";
open my $rows, '>', "$dir/manifest.tsv" or die "hostile: $!\n";

sub octal { my ($value, $width) = @_; return sprintf('%0*o', $width - 1, $value) . "\0" }

# GNU's base-256 form, for numbers octal can't hold.
sub number {
    my ($value, $width) = @_;
    return octal($value, $width) if $value >= 0 && $value < 8**($width - 1);
    my $bytes = $value < 0 ? "\xff" x ($width - 8) . pack('q>', $value) : "\x80" . "\0" x ($width - 9) . pack('Q>', $value);
    return $bytes;
}

sub header {
    my (%h) = @_;
    my $block = "\0" x 512;
    my $put = sub { substr($block, $_[0], length $_[1]) = $_[1] };
    $put->(0, $h{name});
    $put->(100, octal(0644, 8));
    $put->(108, octal(0, 8));
    $put->(116, octal(0, 8));
    $put->(124, number($h{size}, 12));
    $put->(136, octal(1577934245, 12));
    $put->(148, ' ' x 8);
    $put->(156, $h{type} // '0');
    $put->(257, $h{gnu} ? "ustar  \0" : "ustar\0" . '00');
    if ($h{gnu}) {
        my @map = @{ $h{map} };
        for my $i (0 .. 3) {
            last unless $i < @map;
            $put->(386 + 24 * $i, number($map[$i][0], 12) . number($map[$i][1], 12));
        }
        $put->(482, $h{extended} ? "\1" : "\0");
        $put->(483, number($h{real}, 12));
    }
    my $sum = 0;
    $sum += $_ for unpack 'C*', $block;
    $put->(148, sprintf("%06o\0 ", $sum));
    return $block;
}

sub padded { my ($data) = @_; return $data . "\0" x ((512 - length($data) % 512) % 512) }

sub record {
    my ($key, $value) = @_;
    my $body = " $key=$value\n";
    my $length = length($body) + 1;
    $length = length($body) + length($length) while length($body) + length($length) != $length;
    return "$length$body";
}

sub pax {
    my (@pairs) = @_;
    my $data = '';
    while (my ($key, $value) = splice @pairs, 0, 2) { $data .= record($key, $value) }
    return header(name => 'PaxHeaders/sparse', size => length $data, type => 'x') . padded($data);
}

my $after = header(name => 'after', size => 7) . padded("intact\n");

# Data for a map's pieces, or STORED bytes when the case says the archive holds another amount.
sub stored {
    my ($map, $stored) = @_;
    my $total = 0;
    if (defined $stored) { $total = $stored }
    else { $total += $_->[1] > 0 && $_->[1] < 100_000 ? $_->[1] : 0 for @$map }
    my $data = '';
    $data .= chr(65 + length($data) / 512 % 26) x 512 while length $data < $total;
    return substr $data, 0, $total;
}

sub archive {
    my ($encoding, $case, %c) = @_;
    my $map = $c{map} // [[512, 512], [2048, 512]];
    my $real = $c{real} // 4096;
    my $count = $c{count} // scalar @$map;
    my $data = stored($map, $c{stored});
    my $out = '';
    if ($encoding eq 'gnu') {
        my @rest = @$map > 4 ? @$map[4 .. $#$map] : ();
        my $extended = @rest || $c{extended};
        $out .= header(name => 'sparse', size => length $data, type => 'S', gnu => 1, map => $map, real => $real,
            extended => $extended);
        while (@rest) {
            my @here = splice @rest, 0, 21;
            my $block = join '', map { number($_->[0], 12) . number($_->[1], 12) } @here;
            $block .= "\0" x (504 - length $block);
            $block .= (@rest ? "\1" : "\0");
            $out .= padded($block);
        }
        $out .= padded($data);
    } elsif ($encoding eq 'pax00') {
        my @pairs = ('GNU.sparse.size', $real, 'GNU.sparse.numblocks', $count);
        push @pairs, ('GNU.sparse.offset', $_->[0], 'GNU.sparse.numbytes', $_->[1]) for @$map;
        push @pairs, @{ $c{more} // [] };
        $out .= pax(@pairs) . header(name => 'sparse', size => length $data) . padded($data);
    } elsif ($encoding eq 'pax01') {
        my $text = $c{text} // join ',', map { @$_ } @$map;
        $out .= pax('GNU.sparse.size', $real, 'GNU.sparse.numblocks', $count, 'GNU.sparse.map', $text,
            'GNU.sparse.name', 'sparse') . header(name => 'GNUSparseFile.0/sparse', size => length $data) . padded($data);
    } else {
        my $text = $c{text} // join '', map { "$_\n" } $count, map { @$_ } @$map;
        my $body = padded($text) . $data;
        $out .= pax('GNU.sparse.major', 1, 'GNU.sparse.minor', 0, 'GNU.sparse.name', 'sparse', 'GNU.sparse.realsize', $real)
            . header(name => 'GNUSparseFile.0/sparse', size => length $body) . padded($body);
    }
    my $name = "$encoding-$case.tar";
    open my $file, '>:raw', "$dir/$name" or die "hostile: $name: $!\n";
    print {$file} $out, $after, "\0" x 1024 or die "hostile: $name: $!\n";
    close $file or die "hostile: $name: $!\n";
    print {$rows} "$name\t$encoding\t$case\n";
}

my $exabytes = 9_223_372_036_854_775_807;
for my $encoding (qw(gnu pax00 pax01 pax10)) {
    archive($encoding, 'ok', map => [[512, 512], [2048, 512]]);
    archive($encoding, 'overlapping', map => [[512, 1024], [1024, 512]]);
    archive($encoding, 'descending', map => [[2048, 512], [512, 512]]);
    archive($encoding, 'past-the-size', map => [[512, 512], [3900, 512]]);
    archive($encoding, 'offset-past-the-size', map => [[512, 512], [1 << 40, 512]]);
    archive($encoding, 'overflowing', map => [[512, 512], [$exabytes - 100, 512]], real => $exabytes);
    archive($encoding, 'size-8-exabytes', map => [[512, 512], [$exabytes - 511, 512]], real => $exabytes);
    archive($encoding, 'all-hole-8-exabytes', map => [[$exabytes, 0]], real => $exabytes);
    archive($encoding, 'more-bytes-than-stored', map => [[512, 512], [2048, 512]], stored => 512);
    archive($encoding, 'fewer-bytes-than-stored', map => [[512, 512], [2048, 512]], stored => 2048);
    archive($encoding, 'many-pieces', map => [map { [$_ * 2, 1] } 0 .. 99_999], real => 200_000);
}
for my $encoding (qw(pax00 pax01 pax10)) {
    archive($encoding, 'count-too-large', count => 1000);
    archive($encoding, 'count-enormous', count => 1_000_000_000_000);
    archive($encoding, 'count-too-small', count => 1);
}
archive('pax00', 'offset-without-length', more => ['GNU.sparse.offset', 3000]);
archive('pax01', 'odd-number-of-values', text => '512,512,2048');
archive('pax01', 'not-a-number', text => '512,five');
archive('pax01', 'negative', text => '-512,512,2048,512');
archive('pax10', 'not-a-number', text => "2\n512\nfive\n");
archive('pax10', 'negative', text => "1\n-512\n512\n");
archive('pax10', 'map-past-the-data', text => "100\n" . join('', map { "$_\n" } 1 .. 40), stored => 0);
archive('pax10', 'number-unending', text => '9' x 2000);
archive('gnu', 'extension-missing', extended => 1, stored => 0, map => [[512, 0]]);
close $rows or die "hostile: $!\n";
