#!/usr/bin/perl
# summary.pl DIR... — the headline figures of one or more `Tools/probe all` result sets, side by side: what a core
# starts per cycle, what it keeps in flight, what a mispredict costs, what each memory level takes to answer, and the
# bandwidth one core and all cores read, and what macOS' system calls cost. Every figure is read or derived from the set's own tables (the rules are in
# Tools/probes/README.md, "`summary`"), so sets from different machines compare figure by figure. A figure a set
# lacks (an older set has no core tables) prints "-".
#
# Output: TSV, `figure  unit  DIR_A  DIR_B…` (directories by their base name), on stdout.
use strict;
use warnings;
use File::Basename qw(basename);
use List::Util qw(max min first);

die "usage: summary.pl DIR...\n" unless @ARGV;

# A table as an array of hashes keyed by its header; empty if the file is missing.
sub table {
    my ($dir, $name) = @_;
    my $file = "$dir/$name.tsv";
    open(my $fh, '<', $file) or return [];
    my @rows;
    my @head;
    while (my $line = <$fh>) {
        chomp $line;
        next if $line eq '';
        my @f = split /\t/, $line, -1;
        if (!@head) { @head = @f; next; }
        my %r;
        @r{@head} = @f;
        push @rows, \%r;
    }
    return \@rows;
}

# The machine table has no header row; read it as key/value pairs.
sub machine {
    my ($dir) = @_;
    my %m;
    open(my $fh, '<', "$dir/machine.tsv") or return \%m;
    while (my $line = <$fh>) {
        chomp $line;
        my ($k, $v) = split /\t/, $line, 2;
        $m{$k} = $v if defined $v;
    }
    return \%m;
}

sub row { my ($rows, $key, $name) = @_; return first { ($_->{$key} // '') eq $name } @$rows; }
sub num { my ($v) = @_; return (defined $v && $v =~ /^-?[\d.]+$/) ? $v + 0 : undef; }
sub fmt { my ($v, $places) = @_; return '-' unless defined $v; return sprintf("%.${places}f", $v); }
sub range { my ($lo, $hi, $places) = @_; return '-' unless defined $lo; return fmt($lo, $places) if fmt($lo, $places) eq fmt($hi, $places); return fmt($lo, $places) . '-' . fmt($hi, $places); }

my @figures;    # [figure, unit, [values per dir]]
my %index;
sub put {
    my ($column, $figure, $unit, $value) = @_;
    my $key = "$figure\t$unit";
    if (!exists $index{$key}) { push @figures, [$figure, $unit, []]; $index{$key} = $#figures; }
    $figures[$index{$key}][2][$column] = $value;
}

my $column = 0;
for my $dir (@ARGV) {
    die "summary.pl: no such directory: $dir\n" unless -d $dir;
    my $m = machine($dir);
    my $mb = sub { my ($k) = @_; my $v = num($m->{$k}); return defined $v ? $v / 1048576 : undef; };

    # The machine.
    put($column, 'chip', 'name', $m->{chip} // '-');
    put($column, 'performance cores', 'cores', $m->{'hw.perflevel0.physicalcpu'} // '-');
    put($column, 'efficiency cores', 'cores', $m->{'hw.perflevel1.physicalcpu'} // '-');
    put($column, 'memory', 'GB', defined $mb->('hw.memsize') ? fmt($mb->('hw.memsize') / 1024, 0) : '-');
    my $l1 = $mb->('hw.perflevel0.l1dcachesize');
    my $l2 = $mb->('hw.perflevel0.l2cachesize');
    put($column, 'P-core L1 data cache', 'KB', defined $l1 ? fmt($l1 * 1024, 0) : '-');
    put($column, 'P-core L2 (shared by a cluster)', 'MB', defined $l2 ? fmt($l2, 0) . (defined $m->{'hw.perflevel0.cpusperl2'} ? " (/$m->{'hw.perflevel0.cpusperl2'})" : '') : '-');
    my $clock = row(table($dir, 'insn-clock'), 'run', 'median');
    my $ghz = $clock ? num($clock->{before_GHz}) : undef;
    put($column, 'clock', 'GHz', fmt($ghz, 2));

    # Widths: instructions started per cycle on one P core.
    my $units = table($dir, 'core-units');
    my $pc = sub { my $r = row($units, 'row', $_[0]); return $r ? num($r->{per_cycle}) : undef; };
    my @dispatch = grep { defined } map { num($_->{per_cycle}) } grep { $_->{row} =~ /^(mix |nop$|mov x)/ } @$units;
    put($column, 'instructions started (dispatch)', 'per cycle', @dispatch ? fmt(max(@dispatch), 1) : '-');
    put($column, 'integer adds', 'per cycle', fmt($pc->('add x (no chain)'), 1));
    put($column, 'vector ops (add.16b)', 'per cycle', fmt($pc->('add.16b'), 1));
    my @loads = grep { defined } ($pc->('ldr x (L1)'), $pc->('ldr q (L1)'));
    put($column, 'L1 loads', 'per cycle', @loads ? fmt(max(@loads), 1) : '-');
    put($column, 'L1 stores', 'per cycle', fmt($pc->('str x (L1)'), 1));
    put($column, 'loads + stores', 'per cycle', fmt($pc->('ldr x + str x'), 1));

    # What stays in flight: the window (register movs and the 1:1 mix need no rename register of the kinds that
    # run out first), the rename registers, the load and store queues.
    my $window = table($dir, 'core-window');
    my $size = sub { my $r = row($window, 'filler', $_[0]); return $r ? $r->{size} : undef; };
    my @win = grep { defined && /^\d+$/ } ($size->('mov x (register)'), $size->('add x + add.16b 1:1'));
    put($column, 'instructions in flight (window)', 'instructions', @win ? max(@win) : ($size->('mov x (register)') // '-'));
    put($column, 'integer rename registers (adds in flight)', 'instructions', $size->('add x') // '-');
    put($column, 'vector rename registers (add.16b in flight)', 'instructions', $size->('add.16b') // '-');
    put($column, 'loads in flight', 'loads', $size->('ldr x (L1)') // '-');
    put($column, 'stores in flight', 'stores', $size->('str x (L1)') // '-');
    my $mis = row(table($dir, 'core-mispredict'), 'row', 'random (half zero)');
    put($column, 'branch mispredict', 'cycles', $mis ? fmt(num($mis->{penalty_cycles}), 1) : '-');

    # Latencies: the instruction table, then memory by working set. L1: the sets within 10% of the smallest; L2: the
    # sets past the L1 up to three quarters of the L2's size (beyond that the chase meets other clusters' lines, the
    # system cache, and TLB misses); memory: the sets of 128 MB and more.
    my $insn = table($dir, 'insn');
    my $lat = sub { my $r = row($insn, 'instruction', $_[0]); return $r ? num($r->{latency_cycles}) : undef; };
    put($column, 'scalar add', 'cycles', '1 (the calibration)') if @$insn;
    put($column, 'scalar add', 'cycles', '-') unless @$insn;
    put($column, 'scalar mul', 'cycles', fmt($lat->('mul x (scalar)'), 1));
    put($column, 'vector add (add.16b)', 'cycles', fmt($lat->('add.16b'), 1));
    put($column, 'udot.4s', 'cycles', fmt($lat->('udot.4s'), 1));
    my @chase = sort { $a->{kb} <=> $b->{kb} } grep { defined $_->{kb} && defined $_->{ns} && defined $_->{cy} }
        map { { kb => num($_->{working_set_KB}), ns => num($_->{latency_ns}), cy => num($_->{latency_cycles}) } } @{ table($dir, 'mem-latency') };
    if (@chase) {
        my $base = $chase[0]{cy};
        my @l1 = grep { $_->{cy} <= $base * 1.1 } @chase;
        my $l1kb = max(map { $_->{kb} } @l1);
        my @l2 = grep { $_->{kb} > $l1kb && (!defined $l2 || $_->{kb} <= $l2 * 1024 * 0.75) } @chase;
        my @mem = grep { $_->{kb} >= 131072 } @chase;
        put($column, 'L1 load', 'cycles', range(min(map { $_->{cy} } @l1), max(map { $_->{cy} } @l1), 1));
        put($column, 'L1 load', 'ns', range(min(map { $_->{ns} } @l1), max(map { $_->{ns} } @l1), 2));
        put($column, 'L1 load', 'working sets', "to ${l1kb} KB");
        put($column, 'L2 load', 'cycles', @l2 ? range(min(map { $_->{cy} } @l2), max(map { $_->{cy} } @l2), 1) : '-');
        put($column, 'L2 load', 'ns', @l2 ? range(min(map { $_->{ns} } @l2), max(map { $_->{ns} } @l2), 2) : '-');
        put($column, 'L2 load', 'working sets', @l2 ? sprintf('%d KB to %d KB', $l2[0]{kb}, $l2[-1]{kb}) : '-');
        put($column, 'memory load', 'cycles', @mem ? range(min(map { $_->{cy} } @mem), max(map { $_->{cy} } @mem), 0) : '-');
        put($column, 'memory load', 'ns', @mem ? range(min(map { $_->{ns} } @mem), max(map { $_->{ns} } @mem), 0) : '-');
    }

    # Bandwidth: one core by working set (the smallest, the largest within three quarters of the L2, the largest),
    # all cores reading at once (the best thread count).
    my @bw = sort { $a->{kb} <=> $b->{kb} } map { { kb => num($_->{working_set_KB}), r => num($_->{read_GBs}), w => num($_->{write_GBs}) } } @{ table($dir, 'mem-bandwidth') };
    if (@bw) {
        my @inl2 = grep { defined $l2 && $_->{kb} > 256 && $_->{kb} <= $l2 * 1024 * 0.75 } @bw;
        put($column, 'one core reads, L1', 'GB/s', fmt($bw[0]{r}, 1));
        put($column, 'one core reads, L2', 'GB/s', @inl2 ? fmt($inl2[-1]{r}, 1) : '-');
        put($column, 'one core reads, memory', 'GB/s', fmt($bw[-1]{r}, 1));
    }
    my @threads = map { { t => num($_->{threads}), r => num($_->{read_GBs_total}) } } @{ table($dir, 'mem-threads') };
    if (@threads) {
        my $best = (sort { $b->{r} <=> $a->{r} } @threads)[0];
        put($column, 'all cores read, memory', 'GB/s', fmt($best->{r}, 0) . " ($best->{t} threads)");
    }

    # The system: what a call costs, and what goes over loopback.
    put($column, 'macOS', 'version', $m->{macos} // '-');
    my $calls = table($dir, 'sys-calls');
    my $ns = sub { my $sum = 0; for (@_) { my $r = row($calls, 'call', $_); my $v = $r ? num($r->{ns}) : undef; return undef unless defined $v; $sum += $v; } return $sum; };
    my $us = sub { my $v = $ns->(@_); return fmt(defined $v ? $v / 1000 : undef, 1); };
    put($column, 'enter the kernel (getppid)', 'ns', fmt($ns->('getppid'), 0));
    put($column, 'open + close a file', 'µs', $us->('open + close'));
    put($column, 'read 4 KB, cached', 'ns', fmt($ns->('pread 4 KB, cached'), 0));
    put($column, 'create, close, and unlink a file', 'µs', $us->('create a file + close', 'unlink'));
    put($column, 'first write to a page', 'ns', fmt($ns->('first write to a page'), 0));
    put($column, 'a UDP socket: make, connect, close', 'µs', $us->('udp: socket', 'udp: connect', 'udp: close, connected'));
    put($column, 'send 1,200 B by UDP', 'ns', fmt($ns->('udp: send 1,200 B, connected'), 0));
    put($column, 'the same, each of 32 at once', 'ns', fmt($ns->('udp: sendmsg_x, each of 32 × 1,200 B'), 0));
    put($column, 'TCP connect + accept, loopback', 'µs', $us->('tcp: connect + accept'));
    put($column, 'wake a thread and be woken', 'µs', $us->('thread: wake another, be woken'));
    put($column, 'start a process and wait', 'µs', fmt(defined $ns->('process: posix_spawn + wait') ? $ns->('process: posix_spawn + wait') / 1000 : undef, 0));
    my $loopback = table($dir, 'sys-loopback');
    for (['UDP trips, connected', 'udp, connected'], ['UDP trips, unconnected', 'udp, unconnected'], ['TCP trips', 'tcp']) {
        my $r = row($loopback, 'kind', $_->[1]);
        put($column, "$_->[0], loopback", 'per s', $r ? $r->{trips_per_s} : '-');
    }
    my $tcp = row($loopback, 'kind', 'tcp');
    put($column, 'one TCP connection, loopback', 'GB/s', $tcp ? fmt(num($tcp->{GB_per_s}), 1) : '-');
    $column++;
}

print join("\t", 'figure', 'unit', map { basename($_) } @ARGV), "\n";
for my $f (@figures) {
    print join("\t", $f->[0], $f->[1], map { $f->[2][$_] // '-' } 0 .. $#ARGV), "\n";
}
