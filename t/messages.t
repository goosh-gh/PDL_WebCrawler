# Every message has a Japanese translation with the same number of places to fill in, and the
# example configuration is valid.
use strict;
use warnings;
use utf8;
use FindBin;
use JSON::PP;
use Test::More;

binmode $_, ':encoding(UTF-8)' for Test::More->builder->output, Test::More->builder->failure_output;
sub slurp { my ($f, $layer) = @_; open my $fh, "<$layer", $f or die "$f: $!"; local $/; return scalar <$fh> }
my $code = slurp("$FindBin::Bin/../pdl_web_crawler.pl", ':encoding(UTF-8)');
my ($main, $table) = $code =~ /\A(.*?)^BEGIN \{\n(  %JA = \(.*?^  \);)\n\}/ms or die 'no table';
our %JA;
eval "$table; 1" or die $@;

$main =~ s/^#.*//gm;
my %used = map { $_ => 1 } $main =~ /\bT\('([^']*)'/g;
$used{ eval "\"$_\"" } = 1 for map { s/([\$\@])/\\$1/gr } $main =~ /\bT\("((?:[^"\\]|\\.)*)"/g;
$used{$_} = 1 for $main =~ /\blabel(?: =>| =|\}) .*?'([a-z ]+)'/g;
$used{$_} = 1 for 'comment', 'comment on the code', 'edited comment';
$used{$1} = 1 if $main =~ /T\(<<'END'\);\n(.*?)^END$/ms;
cmp_ok scalar keys %used, '>', 90, 'messages found in the code';
is_deeply [ sort grep { !exists $JA{$_} } keys %used ], [], 'all are translated';
is_deeply [ sort grep { !$used{$_} } keys %JA ], [], 'no translation is left over';
is_deeply [ grep { (() = /%s/g) != (() = $JA{$_} =~ /%s/g) } sort keys %JA ], [], 'same number of %s';

my $example = eval { JSON::PP->new->utf8->relaxed->decode(slurp("$FindBin::Bin/../pdl_web_crawler.example.json", ':raw')) };
ok $example, 'the example configuration is valid' or diag $@;
done_testing;
