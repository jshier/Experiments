#!/usr/bin/perl
# vary.pl CORPUS OUTPUT_DIR: make-varied.sh's texts, always the same.
use strict;
use warnings;
use integer;

my ($corpus, $out) = @ARGV;
my $state;

# xorshift64*, not rand(): the same on every system.
sub next_random {
    $state ^= ($state >> 12) & 0xFFFFFFFFFFFFF;
    $state ^= $state << 25;
    $state ^= ($state >> 27) & 0x1FFFFFFFFF;
    return (($state * 0x2545F4914F6CDD1D) >> 24) & 0xFFFFFFFFFF;
}
sub below { return next_random() % $_[0] }

sub shuffled {
    my @items = @_;
    for (my $i = $#items; $i > 0; $i--) { my $j = below($i + 1); @items[$i, $j] = @items[$j, $i] }
    return @items;
}

sub digits { my $text = 1 + below(9); $text .= below(10) for 2 .. 1 + below($_[0]); return $text }
sub decimal { my $text = below($_[0]) . "." . join("", map { below(10) } 2 .. 1 + below($_[1])); return $text . (1 + below(9)) }
sub text {
    my @letters = (("a" .. "j"), " ", " ");
    return '"' . join("", map { below(50) == 0 ? ("\\n", "\\\"", "\\/", "\x{C3}\x{A9}")[below(4)] : $letters[below(12)] } 0 .. below(40)) . '"';
}

sub message {
    return map { "\"$$_[0]\":$$_[1]" } (["cpu_util_total", decimal(100, 7)], ["user", text()], ["id", digits(12)], ["bytes", digits(14)], ["name", text()], ["retransmits", digits(5)],
        ["jitter", decimal(1, 12)], ["errors", digits(3)], ["text", text()], ["end_time", decimal(1000, 7)]);
}

# A value from a text, as written, with its objects' members in another order.
sub value {
    my ($text) = @_;
    $$text =~ /\G\s+/gc;
    if ($$text =~ /\G\{/gc) {
        my @members;
        until ($$text =~ /\G[\s,]*\}/gc) {
            $$text =~ /\G[\s,]*("(?:[^"\\]|\\.)*")\s*:/gc or die "no name at " . pos($$text);
            my $name = $1;
            push @members, "$name:" . value($text);
        }
        return "{" . join(",", shuffled(@members)) . "}";
    }
    if ($$text =~ /\G\[/gc) {
        my @elements;
        until ($$text =~ /\G[\s,]*\]/gc) { $$text =~ /\G[\s,]+/gc; push @elements, value($text) }
        return "[" . join(",", @elements) . "]";
    }
    $$text =~ /\G("(?:[^"\\]|\\.)*"|[^\s,\]\}]+)/gc or die "no value at " . (pos($$text) // 0);
    return $1;
}

sub contents { my ($name) = @_; open(my $file, "<:raw", "$corpus/$name.json") or die "$name: $!"; local $/; return scalar <$file> }
sub save { my ($name, $text) = @_; open(my $file, ">:raw", "$out/$name.json") or die "$name: $!"; print $file $text; close($file) or die "$name: $!" }

$state = 5;
save("varied", "[" . join(",", map { "{" . join(",", message()) . "}" } 1 .. 5000) . "]");
$state = 5;
save("shuffled", "[" . join(",", map { "{" . join(",", shuffled(grep { below(8) } message())) . "}" } 1 .. 5000) . "]");
$state = 7;
{
    my $text = contents("twitter");
    my (@statuses, $rest);
    for (1 .. 8) {
        pos($text) = 0;
        $text =~ /\G\s*\{\s*"statuses"\s*:\s*\[/gc or die "twitter.json doesn't start with its statuses";
        until ($text =~ /\G[\s,]*\]/gc) { $text =~ /\G[\s,]+/gc; push @statuses, value(\$text) }
        $text =~ /\G\s*,\s*"search_metadata"\s*:/gc or die "twitter.json has no search_metadata";
        $rest = value(\$text);
    }
    save("twitter-shuffled", "{\"search_metadata\":$rest,\"statuses\":[" . join(",", @statuses) . "]}");
}
my $catalog = contents("citm_catalog");
pos($catalog) = 0;
save("citm_catalog-shuffled", value(\$catalog));
