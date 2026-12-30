# Runs pdl_web_crawler.pl several times against prepared answers, changing them in between.
use strict;
use warnings;
use utf8;
use Encode qw(decode);
use File::Temp;
use FindBin;
use JSON::PP;
use POSIX qw(strftime);
use Test::More;

binmode $_, ':encoding(UTF-8)' for Test::More->builder->output, Test::More->builder->failure_output;
my $script = "$FindBin::Bin/../pdl_web_crawler.pl";
my $tmp = File::Temp->newdir;
my $api = 'https://api.github.com';
$ENV{PDL_CRAWLER_CURL} = "$FindBin::Bin/fake_curl.pl";
$ENV{FAKE_CURL_DB}  = "$tmp/db.json";
$ENV{FAKE_CURL_LOG} = "$tmp/log";
delete $ENV{GITHUB_TOKEN};

sub ago { return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime(time - $_[0] * 3600)) }    # hours
sub spew { my ($f, $s) = @_; open my $fh, '>:raw', $f or die "$f: $!"; print $fh $s; close $fh }
sub slurp { my ($f) = @_; open my $fh, '<:raw', $f or die "$f: $!"; local $/; return decode('UTF-8', scalar <$fh>) }
sub user { return { login => $_[0] } }
my $id = 100;
sub comment { my ($who, $hours, $body, %more) = @_;
  return { id => ++$id, user => user($who), body => $body, created_at => ago($hours), updated_at => ago($hours), html_url => 'https://example.org/c', %more } }
sub reply { my ($who, $hours, $body, @replies) = @_;
  return { id => 'D' . ++$id, author => user($who), body => $body, createdAt => ago($hours), updatedAt => ago($hours), url => 'https://example.org/d',
    replies => { totalCount => scalar @replies, nodes => \@replies } } }
sub issue { my ($repo, $n, $who, $created, $updated, %more) = @_;
  return { repository_url => "$api/repos/$repo", number => $n, title => "Title $n", user => user($who), body => "Body $n", state => 'open', comments => 0,
    created_at => ago($created), updated_at => ago($updated), html_url => "https://github.com/$repo/issues/$n", %more } }

my %config = (
  names => [ 'me', 'my-irc' ], keywords => ['fast fourier'],
  github => { self => ['me'], ignore => ['coveralls'], orgs => ['Org'], users => ['me'], repos => ['Else/where'], pushes => ['Org'] },
  cpan => { prefixes => ['PDL'], show_current => [ 'PDL', 'PDL-None' ] },
  pages => [ { label => 'List', url => 'https://list.example/x/' }, { label => 'Later', url => 'https://later.example/', missing_ok => JSON::PP::true } ],
);
my %db = (
  items => [
    issue('Org/A', 1, 'me',    200, 10, comments => 2, body => "- [x] a\n- [ ] b", x_involves => ['me']),
    issue('Org/A', 2, 'ed',    300, 5,  comments => 1, pull_request => { merged_at => undef }),
    issue('me/own', 3, 'ed',   200, 200, title => 'A question'),
    issue('Org/A', 4, 'ed',    9,   9,  body => 'About the Fast  Fourier transform'),
  ],
  discussions => [ { id => 'X', number => 7, title => 'RFC', url => 'https://example.org/7', body => 'first line', createdAt => ago(300), updatedAt => ago(290),
    closed => JSON::PP::false, author => user('cj'), category => { name => 'Ideas' }, repository => { nameWithOwner => 'Org/B' } } ],
  discussion_comments => { X => [ reply('me', 280, 'my measurements') ] },
  cpan => [ { name => 'PDL-X-1.0', distribution => 'PDL-X', version => '1.0', author => 'ETJ', date => ago(3) } ],
  paths => {
    "$api/repos/Org/A/issues/1/comments" => [ comment('ed', 200, 'OLD COMMENT'), comment('me', 10, 'mine') ],
    "$api/repos/Org/A/issues/2/comments" => [ comment('coveralls', 5, 'COVERAGE') ],
    "$api/repos/Org/A/pulls/2/comments" => [], "$api/repos/Org/A/pulls/2/reviews" => [],
    "$api/repos/Else/where/issues" => [],
    "$api/orgs/Org/repos" => [ { full_name => 'Org/A', html_url => 'https://github.com/Org/A', pushed_at => ago(5), created_at => ago(9000) } ],
    "$api/repos/Org/A/commits" => [ { sha => 'a' x 40, html_url => 'u', author => user('ed'), commit => { message => "First commit\n\nmore", author => { name => 'Ed' } } } ],
    "$api/repos/Org/A/tags" => [ { name => 'v1', commit => { sha => 'z' } } ],
    "$api/repos/Org/A/actions/runs" => { workflow_runs => [ { id => 2, name => 'ci', head_branch => 'main', conclusion => 'success', display_title => 't', html_url => 'u' },
      { id => 1, name => 'ci', head_branch => 'main', conclusion => 'failure', display_title => 'SINCE REPAIRED', html_url => 'u' } ] },
    'https://fastapi.metacpan.org/v1/release/PDL' => { distribution => 'PDL', version => '2.106', date => ago(2000) },
    'https://list.example/x/' => '<html><head><title>no</title></head><body><script>var t=1</script><a href="/m/1">First mail</a><br>From: Ed &amp; co<p>(12)</body></html>',
  },
);
sub run {
  my ($what, @args) = @_;
  spew("$tmp/db.json", JSON::PP->new->utf8->encode(\%db));
  spew("$tmp/config.json", JSON::PP->new->utf8->encode(\%config));
  spew("$tmp/log", '');
  my %before = map { $_ => 1 } glob "$tmp/dir/reports/*";
  my $out = decode('UTF-8', scalar `$^X \Q$script\E --config $tmp/config.json --dir $tmp/dir @args 2>$tmp/err`);
  is $?, 0, "$what: runs" or diag slurp("$tmp/err");
  unlike slurp("$tmp/err"), qr/ at \S+ line \d+/, "$what: no Perl warning";
  my ($file) = grep { !$before{$_} } glob "$tmp/dir/reports/*";
  sleep 1 if $file;    # the name of a report has seconds in it
  return $file ? slurp($file) : $out;
}
sub part { my ($report, $heading) = @_; return $report =~ /^(#+) \Q$heading\E.*?\n(.*?)(?=^#{2,3} |\z)/ms ? $2 : '' }

mkdir "$tmp/dir";
spew("$tmp/dir/token", "secret-token\n");

my $r = run('first run');
like $r, qr/^First run: the last 3 days$/m, 'first run says so';
like $r, qr/^- Not read: 0,/m, 'everything was read';
unlike $r, qr/OLD COMMENT|COVERAGE|SINCE REPAIRED/, 'nothing from before the first run, from a bot, or repaired since';
like $r, qr/A question \(ed, /, 'an unanswered issue in an own repository is listed, however old';
like $r, qr/^## 3\. News with one of your keywords \(1\)/m, 'keyword found';
like $r, qr/A\/?\S* issue 1\].* only your own writing/, 'own comments are only a small update';
unlike $r, qr/RFC/, 'an old discussion is recorded silently';
like $r, qr/First commit \(ed\)/, 'commit';
unlike $r, qr/Tags:/, 'tags from before are not new';
like $r, qr/\[PDL-X-1\.0\]/, 'CPAN release';
like $r, qr/Current: PDL 2\.106 \([-\d]+\), PDL-None is not on CPAN/, 'current releases';
like slurp("$tmp/log"), qr/api\.github\.com\S* .*token=secret-token|token=secret-token/, 'GitHub gets the token';
unlike join('', grep { !/api\.github\.com/ } split /^/, slurp("$tmp/log")), qr/secret-token/, 'nobody else does';

$r = run('nothing new');
like $r, qr/^- Your name is mentioned: 0\n- News where you take part: 0\n.*: 0, other news: 0, small updates: 0$/m, 'nothing is reported twice';
like $r, qr/Changed pages: 0, new CPAN releases: 0, repositories pushed to: 0/, 'nor pages, CPAN and pushes';
like $r, qr/A question \(ed, /, 'the unanswered issue is still listed';

# Changes, while the comments of issue 1 cannot be read
my $long = join "\n\n", map { "Filler $_ about nothing in particular, only to use up the room that an excerpt has, word after word." } 1 .. 30;
$db{items}[0] = { %{ $db{items}[0] }, updated_at => ago(1), body => "- [x] a\n- [x] b", comments => 3 };
push @{ $db{paths}{"$api/repos/Org/A/issues/1/comments"} }, comment('ed', 1, "First.\n\n---\n\nCould you test it on your machine\n\n```sh\nmake test\n```");
$db{items}[1] = { %{ $db{items}[1] }, updated_at => ago(1), state => 'closed', pull_request => { merged_at => ago(1) } };
$db{paths}{"$api/repos/Org/A/pulls/2/reviews"} = [ { id => 5, user => user('ed'), state => 'APPROVED', body => '', submitted_at => ago(1), html_url => 'u' } ];
$db{discussion_comments}{X}[0]{replies} = { totalCount => 1, nodes => [ reply('cj', 1,
  "Thank you my-irc.\n\n$long\n\nAnd yes, please send the script as a PR.\n\n> quoted: me") ] };
$db{paths}{'https://list.example/x/'} =~ s{<a }{<a href="/m/2">Re: speed</a><br>Hello me, nice numbers<p><a };
$db{paths}{'https://list.example/x/'} =~ s/\(12\)/(13)/;
$db{paths}{'https://later.example/'} = '<html><body>Here I am</body></html>';
$db{paths}{"$api/orgs/Org/repos"}[0]{pushed_at} = ago(1);
unshift @{ $db{paths}{"$api/repos/Org/A/tags"} }, { name => 'v2', commit => { sha => 'y' } };
unshift @{ $db{paths}{"$api/repos/Org/A/actions/runs"}{workflow_runs} }, { id => 3, name => 'ci', head_branch => 'main', conclusion => 'failure', display_title => 'broken', html_url => 'u' };
$db{fail} = { "$api/repos/Org/A/issues/1/comments" => { status => 500, message => 'boom' } };
$r = run('with a failure');
like part($r, 'Not read'), qr/Issues and PRs of Org: HTTP 500 boom/, 'the failure is named';
unlike $r, qr/issue 1\]/, 'and the item is not reported half';
my $d = part($r, '[B Discussions 7]');
like $d, qr/please send the script as a PR/, 'a request at the end of a long text is kept';
like $d, qr/^> Thank you my-irc\.$/m, 'and so is a name without @';
unlike $d, qr/quoted/, 'quotations are left out';
like $d, qr/No answer from you after this/, 'not answered yet';
like $r, qr/^\| cj \| RFC \(B Discussions 7\)/m, 'so it is in the table';
like part($r, '[A PR 2]'), qr/merged, comments: 1.*review \(approved\)/s, 'merge and review';
like $r, qr/\[List\].* ★your name\n\nlines added: 2\n\n- \[Re: speed\]\(https:\/\/list\.example\/m\/2\)\n- Hello me, nice numbers\n/, 'new lines of a page';
like $r, qr/The page exists now/, 'a page that did not exist before';
like $r, qr/Tags: v2$/m, 'new tag';
like $r, qr/CI failed: \[ci: broken\]/, 'failed CI';

delete $db{fail};
$r = run('after the failure');
like $r, qr/^- Not read: 0,/m, 'everything was read';
like part($r, '[A issue 1]'), qr{checkboxes 1/2 → 2/2, comments: 1.*Could you test it on your machine}s, 'what was missed comes now';
like part($r, '[A issue 1]'), qr/`` make test ``/, 'short code is shown';
unlike $r, qr/Discussions 7/, 'and the rest does not come again';

# An answer, and an edited comment
push @{ $db{discussion_comments}{X} }, reply('me', 0.2, 'I will');
$db{discussion_comments}{X}[0]{replies}{nodes}[0]{updatedAt} = ago(0.5);
$r = run('answered');
like part($r, '[B Discussions 7]'), qr/You answered at .*\[edited comment\].*\(written /s, 'edited, and answered since';
unlike $r, qr/Perhaps waiting/, 'nothing waits for an answer';

$r = run('--since', '--since 3 --dry-run');
like $r, qr/^From .* on \(--since\)$/m, 'range';
like part($r, '[A PR 2]'), qr/merged/, '--since tells what was merged in that time';
like part($r, '[A issue 1]'), qr/\[comment\]/, 'and does not take a comment for an edited one';
$r = run('dry run leaves no trace');
like $r, qr/: 0, other news: 0, small updates: 0$/m, 'nothing new after a dry run';

# Paging
$db{page_size} = 2;
$db{items}[0]{updated_at} = ago(0);
push @{ $db{paths}{"$api/repos/Org/A/issues/1/comments"} }, map { comment('ed', 0.01, "Number $_") } 1 .. 5;
$r = run('paging');
like part($r, '[A issue 1]'), qr/comments: 5.*Number 5/s, 'all pages are read';
delete $db{page_size};

# GitHub's limit
$db{items}[0]{updated_at} = ago(-0.1);
$db{fail} = { "$api/repos/Org/A/issues/1/comments" => { status => 403, message => 'API rate limit exceeded',
  headers => [ 'X-RateLimit-Remaining: 0', 'X-RateLimit-Reset: ' . (time + 3000) ] } };
$r = run('limit');
like part($r, 'Not read'), qr/GitHub's request limit is reached \(until \d\d:\d\d\)/, 'says when it ends';
delete $db{fail};

unlink "$tmp/dir/token";
$r = run('no token', '--since 3 --dry-run');
like $r, qr/Discussions were not read, because there is no GitHub token/, 'says so';
like $r, qr/Pushed to, not looked at further, 1: \[Org\/A\]/, 'and only names pushes';
unlike slurp("$tmp/log"), qr/graphql|token=\S/, 'and does not ask in vain';

$r = run('Japanese', '--since 3 --dry-run --lang ja');
like $r, qr/^# PDL まわりの巡回 /m, 'Japanese report';
like $r, qr/^## 1\. 自分の名前が出ている\(\d+\)$/m, 'with Japanese headings';
$config{language} = 'ja';
like run('language in the configuration', '--list'), qr/^設定: /m, 'Japanese from the configuration';
is slurp("$tmp/log"), '', '--list does not use the network';

done_testing;
