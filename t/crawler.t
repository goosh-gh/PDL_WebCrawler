# Runs pdl_web_crawler.pl several times against prepared answers, changing them in between.
use strict;
use warnings;
use utf8;
use Encode qw(decode);
use File::Temp;
use FindBin;
use JSON::PP;
use MIME::Base64 qw(encode_base64);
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

# Own open PRs
my $line = sub { my ($report, $n) = @_; return $report =~ /^(- \[\w+ PR $n\].*)$/m ? $1 : '' };
my $pr = sub { my ($n, $hours, %d) = @_;    # details, comments on the code, reviews, runs
  push @{ $db{items} }, issue('Far/away', $n, 'me', $hours, 100, pull_request => { merged_at => undef }, comments => $d{comments} ? 1 : 0);
  my $at = "$api/repos/Far/away";
  $db{paths}{"$at/issues/$n/comments"} = $d{comments} // [];
  $db{paths}{"$at/pulls/$n"} = { head => { sha => "sha$n" }, draft => JSON::PP::false, mergeable_state => $d{mergeable} // 'clean' };
  $db{paths}{"$at/pulls/$n/comments"} = [];
  $db{paths}{"$at/pulls/$n/reviews"} = $d{reviews} // [];
  $db{runs}{"sha$n"} = [ map { +{ name => 'ci', status => $_ ? 'completed' : 'in_progress', conclusion => $_, html_url => "https://example.org/run$n" } } @{ $d{runs} // [] } ];
};
my $review = sub { my ($who, $state, $hours) = @_; return { id => ++$id, user => user($who), state => $state, body => '', submitted_at => ago($hours), html_url => 'u' } };
unlike $r, qr/## Your open PRs/, 'no section without open PRs';
$pr->(21, 210, runs => ['success']);
$pr->(22, 220, runs => [ 'failure', 'success' ]);
$pr->(23, 230, runs => ['action_required'], comments => [ comment('ed', 150, 'Why?'), comment('me', 140, 'Because'), comment('coveralls', 130, 'up') ]);
$pr->(24, 240, comments => [ comment('me', 150, 'Ping'), comment('ed', 140, 'Rebase it') ], mergeable => 'dirty');
$pr->(25, 250, runs => [undef], reviews => [ $review->('ed', 'CHANGES_REQUESTED', 160), $review->('ed', 'APPROVED', 150) ]);
$pr->(26, 260, runs => [ 'success', 'failure' ]);
$pr->(27, 270, runs => ['success'], comments => [ comment('me', 150, 'Ping'), comment('ed', 140, 'Which version?') ]);
$r = run('own open PRs');
like $r, qr/^- Your open PRs: 7, perhaps your turn: 3$/m, 'counted, though nothing has happened to them';
like $line->($r, 21), qr/ \(opened [^)]*\) — no answer yet, CI passed$/, 'waiting';
like $line->($r, 22), qr/\*\*CI failed:\*\* \[ci\]\(https:\/\/example\.org\/run22\)$/, 'CI failed';
like $line->($r, 23), qr/last answer: ed [^,]*, You answered at [^,]*, CI waits for the approval of a maintainer$/, 'own answer after it, and a bot, are not a turn';
like $line->($r, 24), qr/\*\*conflicts with .*\*\*, last answer: ed .*, no CI run$/, 'conflict';
like $line->($r, 25), qr/approved by ed, CI has not ended$/, 'the last verdict of a reviewer counts';
like $line->($r, 26), qr/CI passed$/, 'and the latest run';
is join(' ', part($r, 'Your open PRs') =~ /PR (\d+)\]/g), '27 24 22 26 25 23 21', 'what may wait for the user first, then the oldest';
$db{fail} = { "$api/repos/Far/away/pulls/21" => { status => 500, message => 'boom' } };
@{ $db{items} } = grep { $_->{number} != 26 } @{ $db{items} };
$r = run('an open PR that cannot be read');
like $line->($r, 21), qr/details could not be read$/, 'is still listed';
like $line->($r, 22), qr/CI failed/, 'and so are the others';
like part($r, 'Not read'), qr/Open PRs by me: HTTP 500 boom/, 'and it is named';
unlike $r, qr/PR 26\]/, 'one that is no longer open is gone';
delete $db{fail};

# Branches left over from closed PRs
unlike $r, qr/Branches you can delete/, 'no section without left over branches';
my %tips;
my $closed = sub { my ($n, $branch, $merged, %d) = @_;    # the branch has the state of the PR, unless told otherwise
  push @{ $db{items} }, issue('Far/away', $n, 'me', 400, 100 + $n / 100, state => $d{open} ? 'open' : 'closed', closed_at => $d{open} ? undef : ago(100),
    pull_request => { merged_at => $merged ? ago(100) : undef });
  my $at = "$api/repos/Far/away/pulls/$n";
  my $fork = $d{fork} // 'me/away';
  $db{paths}{$at} = { head => { sha => "sha$n", ref => $branch, repo => $d{no_fork} ? undef : { full_name => $fork, default_branch => 'main' } }, draft => JSON::PP::false };
  $db{paths}{"$at/comments"} = $db{paths}{"$at/reviews"} = [];
  $tips{$fork}{$branch} = $d{tip} // "sha$n" unless $d{deleted} or $d{no_fork};
  $db{paths}{"$api/repos/$fork/branches"} = [ map { +{ name => $_, commit => { sha => $tips{$fork}{$_} } } } sort keys %{ $tips{$fork} } ];
};
$closed->(40, 'never-used', 0, deleted => 1);
$closed->(41, 'changed', 1, tip => 'later');
$closed->(42, 'given-up', 0);
$closed->(43, 'fix/merged', 1);
$closed->(44, 'deleted', 1, deleted => 1);
$closed->(45, 'main', 1);
$closed->(46, 'again', 1); $closed->(47, 'again', 0, open => 1, tip => 'sha47');
$closed->(48, 'in-their-repo', 1, fork => 'Far/away');
$closed->(49, 'fork-deleted', 1, no_fork => 1);
$closed->(50, 'twice', 0); $closed->(51, 'twice', 1, tip => 'sha51');
$closed->(52, q{it's;odd#1}, 1);
$closed->(53, 'fork-gone-later', 1, fork => 'me/gone'); delete $db{paths}{"$api/repos/me/gone/branches"};
push @{ $db{paths}{"$api/repos/me/away/branches"} }, { name => 'without-pr', commit => { sha => 'x' } };
$r = run('left over branches');
like $r, qr/^- Not read: 0,/m, 'everything was read';
like $r, qr/^- Branches you can delete: 5$/m, 'counted';
my $left = part($r, 'Branches you can delete');
is join(' ', $left =~ /^- \[away PR (\d+)\]/mg), '43 52 51 42 41', 'merged, closed, changed; no default, reused, foreign, deleted or other branch';
like $left, qr{PR 43\]\(https://github.com/Far/away/issues/43\) Title 43 — merged\n  - `git push https://github.com/me/away.git --delete fix/merged`\n}, 'page and command';
like $left, qr/PR 42\].* — closed without a merge; delete it if it is no longer needed\n/, 'closed without a merge';
like $left, qr{PR 41\].* — merged, \*\*check first: .*\*\* \(\[difference\]\(https://github.com/me/away/compare/sha41\.\.\.changed\)\)\n}, 'changed since';
like $left, qr/--delete 'it'\\''s;odd#1'`/, 'an odd name is quoted for the shell';
@{ $db{paths}{"$api/repos/me/away/branches"} } = grep { $_->{name} ne 'fix/merged' } @{ $db{paths}{"$api/repos/me/away/branches"} };
$r = run('one branch deleted');
is join(' ', part($r, 'Branches you can delete') =~ /^- \[away PR (\d+)\]/mg), '52 51 42 41', 'the others are still listed';
unlike slurp("$tmp/log"), qr{/pulls/4[1-6] }, 'a closed PR is asked for only once';
$db{fail} = { "$api/repos/Far/away/pulls/47" => { status => 500, message => 'boom' } };
$r = run('an open PR that cannot be read, and branches');
unlike $r, qr/Branches you can delete/, 'no branch is offered';
like part($r, 'Not read'), qr/Branches left over from PRs by me: HTTP 500 boom/, 'and it is named';
delete $db{fail};
@{ $db{items} } = grep { $_->{number} < 40 } @{ $db{items} };

# Merged PRs that are not on CPAN yet
unlike $r, qr/not on CPAN yet/, 'no section for repositories that are not on CPAN';
my $merged = sub { my ($repo, $n, $hours, %compare) = @_;    # the state of the merge, seen from a tag
  push @{ $db{items} }, issue($repo, $n, 'me', 900, 200, state => 'closed', closed_at => ago($hours), pull_request => { merged_at => ago($hours) });
  $db{paths}{"$api/repos/$repo/pulls/$n"} = { head => { sha => "sha$n", ref => 'b', repo => undef }, merge_commit_sha => "merge$n" };
  $db{paths}{"$api/repos/$repo/compare/$_...merge$n"} = { status => $compare{$_} } for keys %compare;
};
my $latest = sub { my ($dist, $version, $hours, $url) = @_;
  return { name => "$dist-$version", distribution => $dist, version => $version, author => 'ED', date => ago($hours), resources => { repository => { url => $url } } } };
$db{latest} = [ $latest->('PDL', '2.106', 300, 'git://github.com/Far/pdl.git'), $latest->('PDL-Old', '9', 1, 'git://github.com/Far/pdl.git'),
  $latest->('Alien-X', 'v0.2', 300, 'https://github.com/Far/perl-Alien-X'), $latest->('Own', '1', 300, 'https://github.com/me/own') ];
$merged->('Far/pdl', 61, 250);
$merged->('Far/pdl', 62, 310, 'v2.106' => 'diverged');
$merged->('Far/pdl', 63, 320, 'v2.106' => 'behind');
$merged->('Far/perl-Alien-X', 64, 315);
$merged->('Far/perl-Alien-X', 65, 310, '0.2' => 'identical');
$merged->('Far/perl-Alien-X', 66, 24 * 400);
$merged->('Far/not-perl', 67, 310);
$merged->('me/own', 68, 200);
$r = run('merged PRs');
like $r, qr/^- Not read: 0,/m, 'everything was read';
like $r, qr/^- Merged, not on CPAN yet: 3$/m, 'counted';
my $wait = part($r, 'Merged, not on CPAN yet');
like $wait, qr{^- \[pdl PR 61\]\S* Title 61 \(merged [-\d: ]+\) — not in the latest release, \[PDL 2\.106\]\(https://metacpan\.org/release/ED/PDL-2\.106\)}m, 'merged after the release';
like $wait, qr/PR 62\].*not in the latest release/, 'merged before it, but the release is from another branch';
like $wait, qr/PR 64\].*unknown whether it is in \[Alien-X v0\.2\]/, 'no tag';
is scalar(() = $wait =~ /^- /mg), 3, 'not listed: in the release already, unknown for more than a year, not on CPAN, own repository';
unlike slurp("$tmp/log"), qr{compare/\S*merge61}, 'a release before the merge needs no comparison';
$db{latest}[0] = $latest->('PDL', '2.107', 1, 'git://github.com/Far/pdl.git');
$db{paths}{"$api/repos/Far/pdl/compare/v2.107...merge61"} = { status => 'behind' };
$db{fail} = { "$api/repos/Far/pdl/compare/v2.107...merge62" => { status => 500, message => 'boom' } };
$r = run('a new release');
like $r, qr/^- Merged, not on CPAN yet: 1, now on CPAN: 1$/m, 'counted';
like part($r, 'Merged, not on CPAN yet'), qr/\A\n- \[pdl PR 61\].*\*\*is now on CPAN, in \[PDL 2\.107\]/, 'told first';
like part($r, 'Not read'), qr/Merged PRs by me and CPAN: HTTP 500 boom/, 'one that could not be compared is named';
delete $db{fail};
$db{paths}{"$api/repos/Far/pdl/compare/v2.107...merge62"} = { status => 'diverged' };
$r = run('after the new release');
is join(' ', part($r, 'Merged, not on CPAN yet') =~ /^- \[\S+ PR (\d+)\]/mg), '64 62', 'told once, the other still waits';
unlike slurp("$tmp/log"), qr{/pulls/6}, 'a merged PR is asked for only once';
@{ $db{items} } = grep { $_->{number} < 40 } @{ $db{items} };
delete $db{latest};

# CI that ends after the push was reported, and failures that were repaired
my $runs = $db{paths}{"$api/repos/Org/A/actions/runs"}{workflow_runs};
my $ci = sub { unshift @$runs, { id => $_[0], name => 'ci', head_branch => 'main', status => $_[1] ? 'completed' : 'in_progress', conclusion => $_[1], display_title => "Run $_[0]", html_url => "u$_[0]" } };
$db{paths}{"$api/orgs/Org/repos"}[0]{pushed_at} = ago(0.5);
$ci->(4, undef);
$r = run('CI is running');
unlike $r, qr/CI failed: |CI failures/, 'no failure yet';
@{ $runs->[0] }{qw(status conclusion)} = qw(completed failure);
$r = run('CI failed after the push was reported');
like part($r, '[Org/A]'), qr/\A\n- CI failed: \[ci: Run 4\]\(u4\) \(main\)\n\z/, 'is reported though there was no other push';
$r = run('CI failure once');
like $r, qr/repositories pushed to: 0$/m, 'and only once';
$db{paths}{"$api/orgs/Org/repos"}[0]{pushed_at} = ago(0.4);
$ci->(5, 'failure'); $ci->(6, 'success'); $ci->(7, undef);
$r = run('CI repaired');
like $r, qr/^- CI failures before a later run: ci \[1\]\(u5\) \(main, passed since\)$/m, 'a failure that was repaired is named';
unlike $r, qr/CI failed: /, 'but not as the state';
$db{paths}{"$api/orgs/Org/repos"}[0]{pushed_at} = ago(0.3);
$runs->[0]{conclusion} = 'failure'; $runs->[0]{status} = 'completed'; $ci->(8, undef);
$r = run('a newer run is going');
like $r, qr/CI failed: \[ci: Run 7\]/, 'does not hide the failure before it';
$db{paths}{"$api/orgs/Org/repos"}[0]{pushed_at} = ago(0.2);
$runs->[0]{conclusion} = 'success'; $runs->[0]{status} = 'completed'; $ci->(9, 'failure'); $ci->(10, 'failure');
$ci->(@$_[0, 1]), $runs->[0]{name} = 'Windows' for [ 11, 'failure' ], [ 12, 'failure' ], [ 13, 'success' ];
$r = run('two workflows');
like $r, qr/^- CI failures before a later run: Windows \[1\]\(u12\), \[2\]\(u11\) \(main, passed since\)\n- CI failures before a later run: ci \[1\]\(u9\) \(main\)$/m,
  'each workflow by itself: one passed since, one still fails';
like $r, qr/CI failed: \[ci: Run 10\]/, 'and its latest run is the state';
$db{paths}{"$api/orgs/Org/repos"}[0]{pushed_at} = ago(0.1);
$ci->($_, $_ == 14 ? 'failure' : 'success') for 14 .. 20;
$db{runs_per_page} = 3;
$r = run('more CI runs than one page');
like $r, qr/^- CI failures before a later run: ci \[1\]\(u14\) \(main, passed since\)$/m, 'all pages are read';
delete $db{runs_per_page};

# What chosen authors released lately
unlike $r, qr/CPAN releases by/, 'no section without "pickup"';
$config{cpan}{pickup} = [ 'CJ', 'QUIET' ];
my $release = sub { my ($dist, $version, $hours, $cpan, $github, $url) = @_;    # hours ago, Changes on CPAN and at GitHub
  push @{ $db{cpan} }, { name => "$dist-$version", distribution => $dist, version => $version, author => 'CJ', date => ago($hours),
    resources => { repository => { type => 'git', url => $url // "https://github.com/Org/$dist.git" } } };
  $db{changes}{"CJ/$dist-$version"} = $cpan;
  $db{paths}{"$api/repos/Org/$dist/contents/Changes"} = { encoding => 'base64', content => encode_base64($github) } if defined $github;
};
my $next = "Revision history\n\n{{\$NEXT}}\n    - Not released yet\n\n";
my $old = "0.1  2026-12-24\n    - Old item\n";
my $both = "0.2  2027-01-01\n    - Document  public functions.\n\n$old";
$release->('PDL-A', '0.2', 30, $both, "$next$both");
$release->('PDL-B', '0.2', 29, "0.2  2027-01-01\n    - Document public functions\n    - Fix a_b in\n      two lines\n    * Star\n\n    Plain words\n$old", "$next$old");
$release->('PDL-C', 'v1.2.0', 28, "## [1.2.0] - 2027-01-01\n\n### Added\n- Markdown\n\n## [1.1.0]\n- Older\n", "v1.2.0\n- Markdown\n", 'git@github.com:Org/PDL-C.git');
$release->('PDL-D', '0.20', 27, "0.2\n - Other version\n", $both);
$release->('PDL-E', '0.2', 26, $both, undef);
$release->('PDL-F', '0.2', 25, undef, undef);
$release->('PDL-G', '0.2', 24, $both, undef, 'https://example.org/g.git');
$release->('PDL-H', '0.2', 24 * 5, $both, $both);
$r = run('pickup');
like $r, qr/^- Not read: 0,/m, 'everything was read';
like $r, qr/^- CPAN releases by CJ since [-\d: ]+: 7, not reported before: 7\n- CPAN releases by QUIET since [-\d: ]+: 0, /m, 'counted; five days ago is too old';
my $cj = part($r, '[CJ]');
like $cj, qr/\A\nPDL-A 0\.2, PDL-B 0\.2, PDL-C v1\.2\.0, PDL-D 0\.20, PDL-E 0\.2, PDL-F 0\.2, PDL-G 0\.2\n/, 'names and versions in one line';
like $cj, qr/^- \*\*Not in the Changes file on the default branch at GitHub:\*\* PDL-B 0\.2$/m, 'not at GitHub';
like $cj, qr/^- Could not be compared with GitHub: PDL-D 0\.20, PDL-E 0\.2, PDL-F 0\.2, PDL-G 0\.2$/m, 'no entry on CPAN, no file at GitHub, no Changes, not at GitHub';
like $cj, qr/^- Nothing in Changes about this version: PDL-D 0\.20, PDL-F 0\.2$/m, '0.2 is not 0.20';
like $cj, qr/^- Document  ?public functions\.? \(4: PDL-A 0\.2, PDL-B 0\.2, PDL-E 0\.2, PDL-G 0\.2\)$/m, 'the same words are given once';
like $cj, qr/^- \*\*PDL-B 0\.2\*\*\n  - Fix a\\_b in two lines\n  - Star\n  - Plain words\n- \*\*PDL-C v1\.2\.0\*\*\n  - Markdown\n\n\z/m, 'the rest by release';
unlike $cj, qr/Not released yet|Old/, 'only the version itself';
like part($r, '[QUIET]'), qr/\A\nNone\n/, 'an author without releases';
$r = run('pickup again');
like $r, qr/new CPAN releases: 0,/, 'nothing new';
like $r, qr/^- CPAN releases by CJ since [-\d: ]+: 7, not reported before: 0$/m, 'but still listed';
$db{fail} = { "$api/repos/Org/PDL-A/contents/Changes" => { status => 500, message => 'boom' } };
$r = run('pickup, one repository cannot be read');
like part($r, 'Not read'), qr/Latest releases by CJ, QUIET: HTTP 500 boom/, 'it is named';
like part($r, '[CJ]'), qr/at GitHub:\*\* PDL-B 0\.2\n- Could not be compared with GitHub: PDL-A 0\.2, PDL-D/, 'and the others are compared';
$db{fail} = { 'https://fastapi.metacpan.org/v1/changes/by_releases' => { status => 503, message => 'busy' } };
$r = run('pickup without Changes');
like part($r, '[CJ]'), qr/\A\nPDL-A 0\.2, [^\n]*\n\n\z/, 'the names are there all the same';
delete $db{fail};
like run('pickup with --since', '--since 7 --dry-run'), qr/^- CPAN releases by CJ since [-\d: ]+: 8$/m, '--since goes back further';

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
like $r, qr/Branches left over from closed PRs were not looked for/, 'nor looks for branches';
like $r, qr/The releases by CJ, QUIET were not compared with GitHub/, 'nor compares releases';
unlike slurp("$tmp/log"), qr/graphql|contents|token=\S/, 'and does not ask in vain';

$r = run('Japanese', '--since 3 --dry-run --lang ja');
like $r, qr/^# PDL まわりの巡回 /m, 'Japanese report';
like $r, qr/^## 1\. 自分の名前が出ている\(\d+\)$/m, 'with Japanese headings';
$config{language} = 'ja';
like run('language in the configuration', '--list'), qr/^設定: /m, 'Japanese from the configuration';
is slurp("$tmp/log"), '', '--list does not use the network';

done_testing;
