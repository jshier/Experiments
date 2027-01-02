#!/usr/bin/perl
# binary-size.pl — Tools/binary-size's work: a Mach-O file's parts (`sections FILE`), a piece of its code symbolized and added up
# (`piece SYMBOLIZER DWARF DIRECTORY FROM TO`), and the views of all pieces (`views DIRECTORY DEMANGLER NAMES`; TOP, VIEW, and
# COPIES in the environment).
use strict;
use warnings;
no warnings 'portable';
use List::Util qw(sum0 max);

my $mode = shift // die "usage: binary-size.pl sections|piece|views …\n";
if ($mode eq 'sections') { sections(@ARGV) } elsif ($mode eq 'piece') { piece(@ARGV) } elsif ($mode eq 'views') { exit views(@ARGV) } else { die "no mode $mode\n" }

# How many bytes of an export trie dyld can reach from its root.
sub trie_reach {
    my ($trie) = @_;
    my ($reach, %seen) = (0);
    my @nodes = (0);
    my $number = sub { # a ULEB128 at $_[0], which moves past it
        my ($value, $shift) = (0, 0);
        while ($_[0] < length $trie) { my $byte = ord substr $trie, $_[0]++, 1; $value |= ($byte & 0x7f) << $shift; $shift += 7; last unless $byte & 0x80 && $shift < 63 }
        return $value;
    };
    while (@nodes) {
        my $at = pop @nodes;
        next if $at >= length $trie || $seen{$at}++;
        my $start = $at;
        my $size = $number->($at);
        $at += $size;
        last if $at >= length $trie;
        my $children = ord substr $trie, $at++, 1;
        for (1 .. $children) {
            my $end = index $trie, "\0", $at;
            last if $end < 0;
            $at = $end + 1;
            push @nodes, $number->($at);
        }
        $reach += $at - $start;
    }
    return $reach;
}

sub sections {
    my ($path) = @_;
    open my $f, '<:raw', $path or exit 2;
    my $file = do { local $/; <$f> };
    my $total = length $file;
    my ($commands) = unpack 'x16 V', $file;
    my ($at, %part, %name, $code, $sections) = (32);
    my $add = sub { my ($group, $size) = @_; $part{$group} += $size if $size };
    my $linkedit = 0;
    for (1 .. $commands) {
        my ($command, $length) = unpack 'V2', substr $file, $at, 8;
        $command &= 0x7fffffff;
        if ($command == 0x19) {
            my ($segment, undef, undef, undef, $size, undef, undef, $count) = unpack 'Z16 Q4 V2 V', substr $file, $at + 8, 64;
            $linkedit = $size if $segment eq '__LINKEDIT';
            for my $i (0 .. $count - 1) {
                my ($section, $of, undef, $bytes, undef, undef, undef, undef, $flags) = unpack 'Z16 Z16 Q2 V5', substr $file, $at + 72 + 80 * $i, 80;
                next if ($flags & 0xff) == 1 || ($flags & 0xff) == 0xc || ($flags & 0xff) == 0x12; # not in the file
                $sections += $bytes;
                my $group = $section eq '__text' ? 'code' : $section =~ /stubs$|^__got$|^__auth_got$/ ? 'calls to libraries (stubs, pointers)' : $section =~ /^__swift5_(reflstr|fieldmd|builtin|assocty|capture|mpenum)/ ? 'Swift reflection (names and types of fields)'
                    : $section =~ /^__swift|^__constg_swiftt|^__s_async/ ? 'Swift types, protocols, and conformances' : $section =~ /^__(unwind_info|eh_frame)/ ? 'unwinding (backtraces)' : $section =~ /^__(cstring|ustring|oslogstring)/ ? 'strings'
                    : $section =~ /^__objc/ ? 'Objective-C' : $section eq '__const' ? "constants ($of)" : 'data';
                $add->($group, $bytes);
            }
        } elsif ($command == 0x2) {
            my (undef, $symbols, undef, $strings) = unpack 'V4', substr $file, $at + 8, 16;
            $add->('symbol tables and names', 16 * $symbols + $strings); $sections += 16 * $symbols + $strings;
        } elsif ($command == 0xb) {
            my $indirect = (unpack 'V18', substr $file, $at + 8, 72)[13];
            $add->('symbol tables and names', 4 * $indirect); $sections += 4 * $indirect;
        } elsif (my $what = { 0x1d => 'code signature', 0x26 => 'function starts', 0x33 => 'exports', 0x34 => 'fixups and imported names', 0x29 => 'data in code' }->{$command}) {
            my ($offset, $size) = unpack 'V2', substr $file, $at + 8, 8;
            $sections += $size;
            if ($what eq 'exports') {
                my $reach = trie_reach(substr $file, $offset, $size);
                $reach = $size if $size - $reach < 64; # (its alignment)
                $add->('exports', $reach);
                $add->('exports, unreadable', $size - $reach);
            } else { $add->($what, $size) }
        }
        $at += $length;
    }
    $add->('header and padding', $total - $sections);
    print "# sections\n";
    printf "%d\t%.1f%%\t\t%s\n", $part{$_}, 100 * $part{$_} / $total, $_ for sort { $part{$b} <=> $part{$a} } keys %part;
    printf "%d\t100%%\t\tthe file\n", $total;
}

sub piece {
    my ($symbolizer, $dwarf, $directory, $from, $to) = @_;
    my $addresses = "$directory/$from.in";
    open my $a, '>', $addresses or die "$addresses: $!\n";
    for (my $x = $from; $x < $to; $x += 4) { printf $a "0x%x\n", $x }
    close $a;
    open my $in, '-|', 'sh', '-c', 'exec "$0" --obj="$1" --inlines --no-demangle --functions=linkage < "$2"', $symbolizer, $dwarf, $addresses or die "symbolizer: $!\n";
    my (%outer, %inside, %file, @functions, $line);
    while (<$in>) {
        chomp;
        if ($_ ne '') { push @functions, $_; my $place = <$in>; $line //= $place; next }
        next unless @functions;
        my $outer = $functions[-1];
        $outer{$outer} += 4;
        my %once;
        $inside{"$_\t$outer"} += 4 for grep { !$once{$_}++ } @functions[0 .. $#functions - 1];
        $line =~ s/(:\d+)*\n?$//;
        $file{$line} += 4;
        (@functions, $line) = ();
    }
    close $in or exit 1;
    open my $out, '>', "$directory/$from.sum" or die;
    print $out "O\t$_\t$outer{$_}\n" for keys %outer;
    print $out "I\t$_\t$inside{$_}\n" for keys %inside;
    print $out "F\t$_\t$file{$_}\n" for keys %file;
    close $out or exit 1;
    unlink $addresses;
}

sub views {
    my ($directory, $demangler, $names) = @_;
    my ($top, $view, $copies) = ($ENV{TOP}, $ENV{VIEW}, $ENV{COPIES});
    my (%outer, %inside, %file, %mangled);
    for my $sum (glob "$directory/*.sum") {
        open my $h, '<', $sum or die "$sum: $!\n";
        while (<$h>) {
            chomp;
            my ($kind, @fields) = split /\t/;
            my $bytes = pop @fields;
            if ($kind eq 'O') { $outer{$fields[0]} += $bytes } elsif ($kind eq 'I') { $inside{$fields[0]}{$fields[1]} += $bytes } else { $file{$fields[0]} += $bytes }
        }
    }
    my @mangled = sort keys %{{ map { $_ => 1 } keys %outer, keys %inside }};
    open my $n, '>', $names or die "$names: $!\n";
    print $n "$_\n" for @mangled;
    close $n;
    my (%short, %full);
    for ([\%short, '--simplified'], [\%full]) {
        my ($to, @options) = @$_;
        open my $d, '-|', 'sh', '-c', 'f=$1; shift; exec "$0" "$@" < "$f"', $demangler, $names, @options or die;
        my $i = 0;
        while (<$d>) { chomp; $to->{$mangled[$i++]} = $_ }
    }
    # The source function: without what the compiler made of it.
    my %source;
    my $source = sub {
        my ($name) = @_;
        return $source{$name} //= do {
            my $x = $short{$name} // $name;
            1 while $x =~ s/^(?:specialized |merged |partial apply for |\(\d+\) (?:await|suspend) resume partial function for |generic not re-abstracted |function signature )//;
            $x;
        };
    };
    my $total = sum0 values %outer;
    my $wanted = sub { ($copies // '') eq '' && ($view eq '' || $view eq $_[0]) };
    my $show = sub { # show TITLE, [bytes, count, name]…
        my ($title, @rows) = @_;
        print "# $title\n";
        my $shown = 0;
        for (sort { $b->[0] <=> $a->[0] || $a->[2] cmp $b->[2] } @rows) { last if $top && $shown++ >= $top; printf "%d\t%.1f%%\t%s\t%s\n", $_->[0], 100 * $_->[0] / $total, $_->[1], $_->[2] }
    };
    my $tally = sub { my ($of) = @_; my %t; for (keys %outer) { my $k = $of->($_); $t{$k}[0] += $outer{$_}; $t{$k}[1]++; $t{$k}[2] = $k } values %t };

    if (($copies // '') ne '') {
        my %t;
        for my $name (keys %outer) {
            my $x = $source->($name);
            next unless $x =~ /$copies/;
            my $for = ($full{$name} // '') =~ /(?<!signature )specialization <(.*?)> of / ? $1 : 'no type in particular';
            my $key = "$x\tfor $for";
            $t{$key}[0] += $outer{$name}; $t{$key}[1]++; $t{$key}[2] = $key;
        }
        return 1 unless %t;
        $show->('copies: bytes, share, parts, function, types', values %t);
        return 0;
    }
    $show->('kinds of functions', $tally->(sub {
        my ($name) = @_;
        my $x = $short{$name} // $name;
        return 'copying and destroying values (outlined)' if $x =~ /^outlined /;
        return 'witnesses for values, metadata and conformance accessors' if $x =~ /value witness|metadata|lazy protocol witness|associated type|witness table accessor|^(?:destroy|initialize|assign|getEnum|storeEnum)/;
        return 'thunks and partial applications' if $x =~ /^partial apply|reabstraction|protocol witness for|thunk/;
        return $x =~ /specialized/ ? 'async parts, specialized' : 'async parts' if $name =~ /T[YQ]\d*_$/;
        return 'specialized functions' if $x =~ /specialized/;
        return 'closures' if $x =~ /closure/;
        return $name =~ /^_?\$s/ ? 'functions' : 'not Swift';
    })) if $wanted->('kinds');
    $show->('modules', $tally->(sub {
        my $x = $full{$_[0]} // '';
        $x =~ s/^\(\d+\) (?:await|suspend) resume partial function for //;
        $x = $1 while $x =~ /specialization .*? of (.*)/;
        return $1 if $x =~ /\(extension in (\w+)\)/;
        return $1 if $x =~ /^(?:outlined|lazy|reabstraction|type metadata|partial apply|merged|associated|protocol witness|base witness|destroy|initialize|assign|getEnum|storeEnum)/ && $x =~ /\b(?!Swift\b)([A-Za-z]\w+)\.\w/;
        return $x =~ /\b([A-Za-z]\w*)\.(?:\(|\w)/ ? $1 : '(none)';
    })) if $wanted->('modules');
    if ($wanted->('functions')) {
        my %t;
        for (keys %outer) { my $k = $source->($_); $t{$k}[0] += $outer{$_}; $t{$k}[1]++; $t{$k}[2] = $k; $t{$k}[3] = max($t{$k}[3] // 0, $outer{$_}) }
        my $repeated = sum0 map { $_->[1] > 1 ? $_->[0] - $_->[3] : 0 } values %t;
        $show->(sprintf('source functions by all their copies and parts: all but the largest of each, %d bytes (%.1f%%)', $repeated, 100 * $repeated / $total), map { [$_->[0], "$_->[1] (largest $_->[3])", $_->[2]] } values %t);
    }
    if ($wanted->('inlined')) {
        my (%bytes, %in);
        for my $name (keys %inside) { my $k = $source->($name); for my $outer (keys %{$inside{$name}}) { next if $source->($outer) eq $k; $bytes{$k} += $inside{$name}{$outer}; $in{$k}{$outer} = 1 } }
        $show->('source functions by what is inlined of them (rows overlap)', map { [$bytes{$_}, scalar keys %{$in{$_}}, $_] } keys %bytes);
    }
    if ($view eq 'files') {
        $show->('files, by the line an instruction is from', map { my $f = $_; $f =~ s{^.*?/([^/]+/Sources/)}{$1}; [$file{$_}, '', $f =~ m{compiler-generated|^\?\?} ? '(no line: what the compiler added)' : $f] } keys %file);
    }
    return 0;
}
