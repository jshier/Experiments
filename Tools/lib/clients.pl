# clients.pl ROOT CACHE NO_CLIENTS CHANGED...: which packages the changed files (paths under ROOT, on stdin) touch, and which use those.
# Output, tab-separated: package, tests|thresholds|none, why. Packages are the repository's top folders; the ones inside them (PKG/Benchmarks,
# a comparison's parts) are theirs. What a package inside another one uses changes only its measurements, so it's checked by its thresholds.
use strict; use warnings;
use Digest::SHA 'sha256_hex';
my ($root, $cache, $noClients) = @ARGV;
my %changed;
while (my $path = <STDIN>) {
    chomp $path;
    my ($top) = $path =~ m{^([^/]+)/} or next;
    $changed{$top}++ if $path !~ /\.md$/ || $path =~ m{\.docc/};
}
# Every manifest, and what it names by path: as SwiftPM reads it (0.3 s each, so kept by what the manifest says).
chdir $root or die "error: $root: $!\n";
my (%uses, %measures, %known);
for my $manifest (split /\0/, `git ls-files -coz --exclude-standard -- 'Package.swift' '*/Package.swift' '*.xcodeproj/project.xcproj'`) {
    next unless -f $manifest && $manifest =~ m{^([^/]+)/} && $1 !~ /^(?:Tools|TestData|Writeups)$/;
    my $top = $1;
    (my $folder = $manifest) =~ s{/[^/]+$}{};
    $known{$top} = 1;
    open my $file, '<', $manifest or next;
    my $text = do { local $/; <$file> };
    my @paths;
    if ($manifest =~ /\.xcproj$/) {
        @paths = map { "$top/$_" } $text =~ m{"path"\s*:\s*"(\.\./[^"]+)"}g;
        $folder = $top;
    } else {
        my $kept = "$cache/" . sha256_hex("$folder\0$text");
        if (open my $list, '<', $kept) { chomp(@paths = <$list>) } else {
            # (With its toolchain missing a manifest can still be read by Xcode's, unless it's too new for it.)
            my $json = do { local $ENV{FOLDER} = $folder; `cd "\$FOLDER" && swift package dump-package 2> /dev/null` };
            if ($? != 0) { warn "$folder: its manifest can't be read: what it uses isn't known\n"; next }
            my $real = `pwd -P`; chomp $real;
            @paths = map { my $path = $_; $path =~ s{^(?:\Q$root\E|\Q$real\E)/}{}; $path } $json =~ m{"path"\s*:\s*"(/[^"]+)"}g;
            if (open my $list, '>', "$kept.$$") { print $list map { "$_\n" } @paths; close $list; rename "$kept.$$", $kept }
        }
    }
    for my $path (@paths) {
        $path =~ s{/\./}{/}g;
        1 while $path =~ s{(^|/)(?!\.\./)[^/]+/\.\.(/|$)}{$1};
        next if $path !~ m{^([^/]+)} || $1 eq $top || $1 eq '..';
        ($folder eq $top ? \%uses : \%measures)->{$top}{$1} = 1;
    }
}
my %why;
for my $package (sort keys %changed) {
    $why{$package} = ['tests', "$changed{$package} " . ($changed{$package} == 1 ? 'file' : 'files')] if $known{$package};
}
if ($noClients ne 'yes') {
    my @queue = sort keys %why;
    while (defined(my $package = shift @queue)) {
        for my $client (grep { $uses{$_}{$package} && !$why{$_} } sort keys %uses) {
            $why{$client} = ['tests', "uses $package"];
            push @queue, $client;
        }
    }
    my %tested = %why;
    for my $client (sort keys %measures) {
        my ($used) = grep { $measures{$client}{$_} } sort keys %tested;
        $why{$client} = ['thresholds', "measured with $used"] if $used && !$why{$client};
    }
}
print join("\t", $_, @{$why{$_}}), "\n" for sort { $why{$a}[0] cmp $why{$b}[0] || $a cmp $b } keys %why;
