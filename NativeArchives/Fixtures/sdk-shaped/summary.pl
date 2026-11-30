#!/usr/bin/perl
# Counts in each manifest (manifest.py's JSON), one tab-separated line each after a header:
#     manifest  items  directories  files  symbolicLinks  other  bytes (files' sizes)  compressed (files with
#     UF_COMPRESSED)  flagged (items with other flags)  hardLinkGroups  hardLinkNames  depth (most path components)
#     mtimeNow (times the extraction set)  xattrs (NAME=ITEMS, comma-separated, or -)
#
#     summary.pl MANIFEST...
use strict;
use warnings;
use JSON::PP;
use File::Basename qw(basename);

my $UF_COMPRESSED = 0x20;
print join("\t", qw(manifest items directories files symbolicLinks other bytes compressed flagged hardLinkGroups
    hardLinkNames depth mtimeNow xattrs)), "\n";
for my $file (@ARGV) {
    open(my $in, '<:raw', $file) or die "open $file: $!\n";
    my $manifest = JSON::PP->new->utf8->decode(do { local $/; <$in> });
    close($in);
    my %count = map { $_ => 0 } qw(directory file symbolicLink other bytes compressed flagged names depth now);
    my (%groups, %attributes);
    for my $item (@{ $manifest->{items} }) {
        my $type = $item->{type};
        $count{ exists $count{$type} && $type ne 'other' ? $type : 'other' }++;
        $count{bytes} += $item->{size} // 0;
        $count{compressed}++ if $type eq 'file' && $item->{flags} & $UF_COMPRESSED;
        $count{flagged}++ if $item->{flags} & ~$UF_COMPRESSED;
        my $depth = ($item->{path} =~ tr{/}{}) + 1;
        $count{depth} = $depth if $depth > $count{depth};
        $count{now}++ if $item->{mtime} eq 'now';
        if (my $links = $item->{links}) {
            $groups{ join("\0", @$links) } = 1;
            $count{names}++;
        }
        $attributes{$_}++ for keys %{ $item->{xattrs} // {} };
    }
    my $xattrs = join(',', map { "$_=$attributes{$_}" } sort keys %attributes) || '-';
    print join("\t", basename($file), scalar @{ $manifest->{items} }, @count{qw(directory file symbolicLink other bytes
        compressed flagged)}, scalar(keys %groups), @count{qw(names depth now)}, $xattrs), "\n";
}
