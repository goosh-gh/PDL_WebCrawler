#!/usr/bin/env perl
# pdl_web_crawler.pl - visit a list of places about PDL and report, as Markdown, what is new
# since the last run.  Run it with --help for the options; README.md describes the configuration.
#
# Three rules shape the code:
#   - An item is recorded as seen only after everything about it was read, so that a failure in
#     the middle loses nothing.
#   - A place that could not be read is named at the top of the report, and is read again from
#     the same point the next time.
#   - Excerpts are copied from the text, not summarised.  Requests and paragraphs with a watched
#     name are kept first.
#
# Every message is written as T('English text'); the Japanese ones are in %JA at the end.
use v5.26;
use warnings;
use utf8;
use Encode qw(decode encode FB_CROAK LEAVE_SRC);
use Fcntl qw(:flock);
use File::Path qw(make_path);
use File::Temp ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use MIME::Base64 qw(decode_base64);
use POSIX qw(strftime);
use Time::Local qw(timegm);

our $VERSION = '0.06';
our (%JA, @item_errors);
my $API  = 'https://api.github.com';
my $CPAN = 'https://fastapi.metacpan.org/v1';

binmode $_, ':encoding(UTF-8)' for *STDOUT, *STDERR;
@ARGV = map { decode('UTF-8', $_) } @ARGV;
my %opt = (dir => "$ENV{HOME}/.pdl_web_crawler");
my $options_ok = GetOptions(\%opt, qw(config=s dir=s since=s lang=s dry-run list verbose help)) && !@ARGV;
my $lang = $opt{lang} // 'en';
$opt{config} //= "$opt{dir}/config.json";
my $cfg;
if (-e $opt{config}) {
  $cfg = eval { JSON::PP->new->utf8->relaxed->decode(slurp($opt{config})) } or my $why = $@;
  $lang = $opt{lang} // $cfg->{language} // 'en' if $cfg;
  $lang =~ /^(?:en|ja)$/ or die "language must be en or ja, not '$lang'\n";
  usage(0) if $opt{help};
  $cfg or die T('Cannot read the configuration %s: %s', $opt{config}, $why);
}
usage($options_ok ? 0 : 2) if $opt{help} or !$options_ok;
$cfg or die T("There is no configuration file %s.\nCopy pdl_web_crawler.example.json there and put your own names in it.\n", $opt{config});
slurp($opt{config}) !~ /"YOUR-GITHUB-NAME"/ or die T("Replace YOUR-GITHUB-NAME in %s by your own name first.\n", $opt{config});

my $gh = $cfg->{github} // {};
my %self   = map { lc $_ => 1 } @{ $gh->{self}   // [] };
my %ignore = map { lc $_ => 1 } @{ $gh->{ignore} // [] };
my $names_re    = words_re($cfg->{names});
my $keywords_re = words_re($cfg->{keywords});
if ($opt{list}) { list_places(); exit 0 }

my $token = $ENV{GITHUB_TOKEN} // (-s "$opt{dir}/token" ? slurp("$opt{dir}/token") : '');
$token =~ s/\s+//g;

make_path("$opt{dir}/reports");
chmod 0700, $opt{dir};
open my $lock, '>', "$opt{dir}/lock" or die "$opt{dir}/lock: $!\n";
flock $lock, LOCK_EX | LOCK_NB or die T("Another pdl_web_crawler.pl is running.\n");

my $state_file = "$opt{dir}/state.json";
my $state = -s $state_file ? JSON::PP->new->utf8->decode(slurp($state_file)) : {};
$state->{$_} //= {} for qw(last_ok items repos cpan pages gists pr_heads pr_cpan);
my $now = time;
my $first_days = $cfg->{first_run_days} // 3;
my $forced = defined $opt{since} ? since_arg($opt{since}) : undef;
my $tmp = File::Temp->newdir;
my ($requests, @problems, @notes, %done, %involved, %rate, %visited) = (0);
my (@events, @open_prs, @branches, @unanswered, @minor, @repo_events, @cpan_events, @cpan_now, @pickups, @cpan_waits, @page_events);

run_github();
run_cpan($cfg->{cpan}) if $cfg->{cpan};
if ($cfg->{cpan} and $token) { for my $login (@{ $gh->{self} // [] }) { source("cpan-wait:$login", T('Merged PRs by %s and CPAN', $login), sub { cpan_waits($login) }) } }
run_page($_) for @{ $cfg->{pages} // [] };

my $report = report();
if ($opt{'dry-run'}) { print $report; exit 0 }
my $file = "$opt{dir}/reports/pdl_crawl_" . strftime('%Y%m%d_%H%M%S', localtime $now) . '.md';
spew($file, encode('UTF-8', $report));
prune_state();
$state->{last_run} = iso($now);
spew("$state_file.new", JSON::PP->new->utf8->canonical->encode($state));
rename "$state_file.new", $state_file or die "$state_file: $!\n";
print summary(), T('Report: %s', $file), "\n";
exit 0;

# ---------------------------------------------------------------- GitHub

sub run_github {
  $token or push @notes, T('Discussions were not read, because there is no GitHub token.'), T('Branches left over from closed PRs were not looked for, because there is no GitHub token.');
  # What concerns the user comes first, so that it is read even if GitHub's limit is reached later.
  for my $login (@{ $gh->{self} // [] }) {
    source("involves:$login", T('GitHub issues and PRs that involve %s', $login), sub { search_items("involves:$login", $_[0], 1) });
    source("open-prs:$login", T('Open PRs by %s', $login), sub { open_prs($login) });
    source("branches:$login", T('Branches left over from PRs by %s', $login), sub { leftover_branches($login) }) if $token;
  }
  for my $name (@{ $gh->{search_names} // [] }) {
    source("text:$name", T('GitHub issues and PRs that contain "%s"', $name), sub { search_items(qq("$name"), $_[0]) });
  }
  for my $org (@{ $gh->{orgs} // [] }) {
    source("org:$org", T('Issues and PRs of %s', $org), sub { search_items("org:$org", $_[0]) });
    source("discussions:$org", T('Discussions of %s', $org), sub { discussions($org, $_[0]) }) if $token;
  }
  for my $user (@{ $gh->{users} // [] }) {
    source("user:$user", T('Issues and PRs in the repositories of %s', $user), sub { search_items("user:$user", $_[0]) });
    source("unanswered:$user", T('Unanswered issues and PRs in the repositories of %s', $user), sub { unanswered($user) });
  }
  for my $r (@{ $gh->{repos} // [] }) {
    my ($repo, $only) = ref $r ? @$r{qw(repo only)} : $r;
    source("repo:$repo", T('Issues and PRs of %s', $repo), sub { repo_items($repo, $only, $_[0]) });
  }
  for my $id (@{ $gh->{gists} // [] }) {
    source("gist:$id", T('Comments on gist %s', $id), sub { gist_comments($id, $_[0]) });
  }
  for my $o (@{ $gh->{pushes} // [] }) {
    my ($owner, $detail) = ref $o ? ($o->{owner}, $o->{detail} // 1) : ($o, 1);
    source("pushes:$owner", T('Pushes to the repositories of %s', $owner), sub { pushes($owner, $detail, $_[0]) });
  }
}

# Read one place.  Only a complete read moves its "last time" forward.
sub source {
  my ($id, $label, $code) = @_;
  $visited{$id} = 1;
  my $last = $state->{last_ok}{$id};
  # GitHub's search can be late, so read one day twice; what was reported already is left out by its number.
  my $from = $forced // ($last ? epoch($last) - 86400 : $now - $first_days * 86400);
  if (eval { $code->($from); 1 }) { $state->{last_ok}{$id} = iso($now); return }
  (my $why = "$@") =~ s/\s+\z//;
  push @problems, "$label: " . clip($why, 300);
  warn T('Not read: %s: %s', $label, $why), "\n";
}

sub search_items {
  my ($query, $from, $mine) = @_;
  local @item_errors = ();
  for my $kind (qw(issue pull-request)) {
    my $got = 0;
    for my $page (1 .. 10) {
      my $d = github("/search/issues?per_page=100&sort=updated&order=desc&page=$page&q="
          . uri("$query is:$kind updated:>=" . iso($from)));
      $got += @{ $d->{items} };
      for my $it (@{ $d->{items} }) {
        (my $repo = $it->{repository_url}) =~ s{.*/repos/}{};
        try_item($repo, $it, $from, $mine);
      }
      die T('the search result is incomplete (timeout at GitHub)'), "\n" if $d->{incomplete_results};
      last if $got >= $d->{total_count} or !@{ $d->{items} };
      die T('more than 1000 results, the rest cannot be read'), "\n" if $page == 10;
    }
  }
  die @item_errors, "\n" if @item_errors;
}

# If one item cannot be read, still read the others.  At GitHub's limit, stop.
sub try_item {
  my ($repo, $it, @rest) = @_;
  return if eval { item($repo, $it, @rest); 1 };
  die $@ if ref $@ or $rate{stop};
  push @item_errors, (@item_errors ? '; ' : ''), $@ =~ s/\s+\z//r;
}

# Open items in the user's own repositories that nobody has answered.  Listed at every run.
sub unanswered {
  my ($user) = @_;
  for my $kind (qw(issue pull-request)) {
    my $d = github('/search/issues?per_page=100&sort=created&order=desc&q=' . uri("user:$user is:$kind is:open comments:0"));
    push @unanswered, map { (my $repo = $_->{repository_url}) =~ s{.*/repos/}{};
      +{ repo => $repo, number => $_->{number}, kind => $kind eq 'issue' ? 'issue' : 'PR', title => $_->{title}, url => $_->{html_url},
        author => $_->{user}, created => $_->{created_at} } }
      grep { !is_self($_->{user}) && !is_ignored($_->{user}) } @{ $d->{items} };
  }
}

# The user's own open PRs, wherever they are.  Listed at every run, until they are merged or closed.
sub open_prs {
  my ($login) = @_;
  my $d = github('/search/issues?per_page=100&sort=created&order=asc&q=' . uri("author:$login is:pull-request is:open"));
  my @errors;
  for my $it (@{ $d->{items} }) {
    (my $repo = $it->{repository_url}) =~ s{.*/repos/}{};
    my $pr = { repo => $repo, number => $it->{number}, kind => 'PR', title => $it->{title}, url => $it->{html_url}, created => $it->{created_at} };
    push @open_prs, $pr;
    # Without a token GitHub answers 60 requests per hour, so only name the PR.
    next if !$token or eval { open_pr_details($pr, $it); 1 };
    die $@ if ref $@;
    $pr->{unread} = 1;    # it is still listed
    push @errors, $@ =~ s/\s+\z//r;
  }
  push @errors, T('the search result is incomplete (timeout at GitHub)') if $d->{incomplete_results};
  push @errors, T('only the first 100 of %s are listed', $d->{total_count}) if $d->{total_count} > @{ $d->{items} };
  die join('; ', uniq(@errors)), "\n" if @errors;
}

sub open_pr_details {
  my ($pr, $it) = @_;
  my $at = "/repos/$pr->{repo}";
  my $d = github("$at/pulls/$pr->{number}");
  $pr->{head} = pr_head($d);
  my @c = $it->{comments} ? github_all("$at/issues/$pr->{number}/comments?per_page=100") : ();
  push @c, github_all("$at/pulls/$pr->{number}/comments?per_page=100");
  my @reviews = grep { $_->{submitted_at} } github_all("$at/pulls/$pr->{number}/reviews?per_page=100");
  push @c, map { +{ user => $_->{user}, created_at => $_->{submitted_at}, approval => $_->{state} eq 'APPROVED' && !length($_->{body} // '') } } @reviews;
  @c = sort { $a->{created_at} cmp $b->{created_at} } grep { !is_ignored($_->{user}) } @c;
  my ($other) = grep { !is_self($_->{user}) } reverse @c;
  my %verdict = map { login($_->{user}) => $_->{state} } grep { $_->{state} =~ /^(?:APPROVED|CHANGES_REQUESTED|DISMISSED)$/ && !is_self($_->{user}) } @reviews;
  my $runs = github("$at/actions/runs?per_page=100&head_sha=$d->{head}{sha}")->{workflow_runs};
  my %seen;
  $pr->{ci}       = [ grep { !$seen{ join "\0", $_->{name}, $_->{event} // '' }++ } @$runs ];    # the latest run comes first
  $pr->{draft}    = $d->{draft};
  $pr->{conflict} = ($d->{mergeable_state} // '') eq 'dirty';
  $pr->{verdict}  = \%verdict;
  $pr->{other}    = $other;
  $pr->{answered} = $c[-1]{created_at} if $other && is_self($c[-1]{user});
  $pr->{my_turn}  = 1 if $pr->{conflict} or $other && !is_self($c[-1]{user}) && !$c[-1]{approval} or grep { ci_failed($_) } @{ $pr->{ci} };
}

# Branches in the user's own repositories whose PRs are all merged or closed.  Listed at every run,
# until they are deleted.  The search starts from the PRs, so a branch that never had one is not named.
sub leftover_branches {
  my ($login) = @_;
  my ($total, @prs) = own_prs($login);
  push @notes, T('Of %s PRs by %s only the latest %s were looked at for left over branches.', $total, $login, scalar @prs) if $total > @prs;
  my %open_head = map { lc "$_->{repo}/$_->{number}" => $_->{head} } @open_prs;
  my (%in_use, %closed, @errors);
  # Open PRs first: if one of them cannot be read, its branch could be taken for a left over one, so stop.
  for my $it (sort { ($b->{state} eq 'open') <=> ($a->{state} eq 'open') } @prs) {
    (my $repo = $it->{repository_url}) =~ s{.*/repos/}{};
    my $key = lc "$repo/$it->{number}";
    if ($it->{state} eq 'open') {
      my $h = $open_head{$key} // pr_head(github("/repos/$repo/pulls/$it->{number}"));
      $in_use{"$h->{repo}\0$h->{branch}"} = 1 if $h->{repo};
      next;
    }
    my $h = eval { closed_pr_head($repo, $it) };
    if (!$h) { die $@ if $rate{stop}; push @errors, $@ =~ s/\s+\z//r; next }
    next if !$h->{repo} or !$self{ lc((split m{/}, $h->{repo})[0]) } or $h->{branch} eq $h->{default};
    push @{ $closed{ $h->{repo} }{ $h->{branch} } }, { repo => $repo, number => $it->{number}, kind => 'PR', title => $it->{title}, url => $it->{html_url},
      sha => $h->{sha}, closed => $it->{closed_at}, merged => $it->{pull_request}{merged_at} ? 1 : 0 };
  }
  for my $repo (sort keys %closed) {
    my %tip;
    if (!eval { %tip = map { $_->{name} => $_->{commit}{sha} } github_all("/repos/$repo/branches?per_page=100"); 1 }) {
      die $@ if $rate{stop};
      push @errors, $@ =~ s/\s+\z//r unless $@ =~ /^HTTP 404/;    # 404: the fork itself was deleted
      next;
    }
    for my $branch (sort keys %{ $closed{$repo} }) {
      my $tip = $tip{$branch};
      next if !$tip or $in_use{"$repo\0$branch"};
      # Of several PRs from one branch, the one that has its present state; else the latest
      my ($pr) = sort { ($b->{sha} eq $tip) <=> ($a->{sha} eq $tip) || $b->{merged} <=> $a->{merged} || $b->{closed} cmp $a->{closed} } @{ $closed{$repo}{$branch} };
      push @branches, { pr => $pr, repo => $repo, branch => $branch, moved => $pr->{sha} ne $tip };
    }
  }
  die join('; ', uniq(@errors)), "\n" if @errors;
}

# All PRs by the user, the latest first: how many there are, and the first 1000 of them
sub own_prs {
  my ($login) = @_;
  state %found;
  return @{ $found{$login} } if $found{$login};
  my (@prs, $d);
  for my $page (1 .. 10) {
    $d = github("/search/issues?per_page=100&sort=created&order=desc&page=$page&q=" . uri("author:$login is:pull-request"));
    die T('the search result is incomplete (timeout at GitHub)'), "\n" if $d->{incomplete_results};
    push @prs, @{ $d->{items} };
    last if @prs >= $d->{total_count} or !@{ $d->{items} };
  }
  $found{$login} = [ $d->{total_count}, @prs ];
  return @{ $found{$login} };
}

# What a closed PR was made from, and the commit that merged it, do not change, so this is asked only once
sub closed_pr_head {
  my ($repo, $it) = @_;
  my $key = lc "$repo/$it->{number}";
  my $h = $state->{pr_heads}{$key};
  return $h if $h and $h->{closed} eq $it->{closed_at} and exists $h->{merge};    # version 0.05 did not keep "merge"
  my $d = github("/repos/$repo/pulls/$it->{number}");
  return $state->{pr_heads}{$key} = { %{ pr_head($d) }, closed => $it->{closed_at}, merge => $d->{merge_commit_sha} };
}

# Where a PR comes from.  GitHub gives no repository if the fork was deleted.
sub pr_head {
  my ($d) = @_;
  my $h = $d->{head};
  return { repo => $h->{repo} && $h->{repo}{full_name}, default => $h->{repo} && $h->{repo}{default_branch}, branch => $h->{ref}, sha => $h->{sha} };
}

sub repo_items {
  my ($repo, $only, $from) = @_;
  if (@{ $only // [] }) { item($repo, github("/repos/$repo/issues/$_"), $from) for sort { $a <=> $b } uniq(@$only); return }
  local @item_errors = ();
  try_item($repo, $_, $from) for github_all("/repos/$repo/issues?state=all&sort=updated&per_page=100&since=" . iso($from));
  die @item_errors, "\n" if @item_errors;
}

# One issue or PR
sub item {
  my ($repo, $it, $from, $mine) = @_;
  my $n = $it->{number};
  my $key = lc "$repo/$n";
  $involved{$key} = 1 if $mine or is_self($it->{user});
  return if $done{$key};
  my $old = $state->{items}{$key};
  return if epoch($it->{updated_at}) < $from;
  return if $old and $old->{updated} eq $it->{updated_at} and !defined $forced;
  my $is_pr = $it->{pull_request} ? 1 : 0;
  my $since = $old && !defined $forced ? min($from, epoch($old->{updated})) : $from;
  my @c;
  push @c, github_all("/repos/$repo/issues/$n/comments?per_page=100&since=" . iso($since)) if $it->{comments};
  if ($is_pr) {
    push @c, github_all("/repos/$repo/pulls/$n/comments?per_page=100&since=" . iso($since));
    push @c, map { +{ %$_, id => "review$_->{id}", created_at => $_->{submitted_at}, updated_at => $_->{submitted_at} } }
      grep { $_->{submitted_at} and epoch($_->{submitted_at}) >= $since and (length($_->{body} // '') or $_->{state} ne 'COMMENTED') }
      github_all("/repos/$repo/pulls/$n/reviews?per_page=100");
  }
  my $merged = $is_pr && $it->{pull_request}{merged_at};
  record($key, {
    repo => $repo, number => $n, kind => $is_pr ? 'PR' : 'issue', title => $it->{title}, url => $it->{html_url},
    author => $it->{user}, created => $it->{created_at}, updated => $it->{updated_at}, body => $it->{body} // '',
    status => $merged ? 'merged' : $it->{state}, closed => $merged || $it->{closed_at},
  }, \@c, $from);
}

sub discussions {
  my ($org, $from) = @_;
  # A reply may leave the date of its discussion unchanged, so recent ones are read down to the replies every time.
  my $wide = min($from, $now - ($gh->{discussion_days} // 45) * 86400);
  my $fields = 'id url body createdAt updatedAt author { login }';
  my $after;
  while (1) {
    my $s = graphql('query($q: String!, $after: String) { search(type: DISCUSSION, first: 25, query: $q, after: $after) {
      pageInfo { hasNextPage endCursor }
      nodes { ... on Discussion { id number title url body createdAt updatedAt closed author { login } category { name } repository { nameWithOwner } } } } }',
      { q => "org:$org updated:>=" . strftime('%Y-%m-%d', gmtime $wide), after => $after })->{search};
    for my $d (@{ $s->{nodes} }) {
      my $key = lc "$d->{repository}{nameWithOwner}/d$d->{number}";
      next if $done{$key};
      my (@c, $cursor);
      while (1) {
        my $page = graphql("query(\$id: ID!, \$after: String) { node(id: \$id) { ... on Discussion { comments(first: 50, after: \$after) {
          pageInfo { hasNextPage endCursor }
          nodes { $fields replies(first: 100) { totalCount nodes { $fields } } } } } } }", { id => $d->{id}, after => $cursor })->{node}{comments};
        for my $c (@{ $page->{nodes} }) {
          push @c, $c, @{ $c->{replies}{nodes} };
          push @notes, T('%s has a comment with more than 100 replies; only the first 100 were read.', $d->{url}) if $c->{replies}{totalCount} > 100;
        }
        last unless $page->{pageInfo}{hasNextPage};
        $cursor = $page->{pageInfo}{endCursor};
      }
      @c = map { +{ id => $_->{id}, html_url => $_->{url}, body => $_->{body}, user => $_->{author},
        created_at => $_->{createdAt}, updated_at => $_->{updatedAt} } } @c;
      $involved{$key} = 1 if grep { is_self($_) } $d->{author}, map { $_->{user} } @c;
      record($key, {
        repo => $d->{repository}{nameWithOwner}, number => $d->{number}, kind => 'Discussions', title => $d->{title}, url => $d->{url},
        author => $d->{author}, created => $d->{createdAt}, updated => $d->{updatedAt}, body => $d->{body},
        status => $d->{closed} ? 'closed' : 'open', category => $d->{category}{name},
      }, \@c, $from);
    }
    last unless $s->{pageInfo}{hasNextPage};
    $after = $s->{pageInfo}{endCursor};
  }
}

sub gist_comments {
  my ($id, $from) = @_;
  my $known = $state->{gists}{$id} //= {};
  my @c = github_all("/gists/$id/comments?per_page=100");
  my @new = grep { is_fresh($_, $known, $from) } @c;
  $known->{ $_->{id} } = $_->{updated_at} for @c;
  @new = grep { !is_self($_->{user}) } @new;
  return unless @new;
  $_->{label} = 'comment' for @new;
  add_event({ repo => 'gist', number => substr($id, 0, 8), kind => 'gist', title => T('Comments on a gist'), updated => $new[-1]{updated_at},
    url => "https://gist.github.com/$id" }, [ T('comments: %s', scalar @new) ], \@new, 1);
}

# Compare an item with what was recorded, make an event of the difference, and record the new state.
sub record {
  my ($key, $it, $comments, $from) = @_;
  $done{$key} = 1;
  my $old = $state->{items}{$key};
  my $known = $old ? $old->{comments} : {};
  my $afresh = !$old || defined $forced;    # report by date, not by difference
  my (@what, @show);
  my $is_new = $afresh && epoch($it->{created}) >= $from;
  if ($is_new) {
    push @what, T('new');
    push @show, { user => $it->{author}, body => $it->{body}, html_url => $it->{url}, created_at => $it->{created}, label => 'text' };
  }
  elsif ($old and $old->{body} ne $it->{body}) {
    my @added = added_lines([ split /\r?\n/, $old->{body} ], [ split /\r?\n/, $it->{body} ]);
    my ($was, $is) = map { checkboxes($_) } $old->{body}, $it->{body};
    push @what, $was ne $is ? T('checkboxes %s → %s', $was, $is) : T('text edited');
    @added = grep { !/^\s*[-*]\s*\[[ xX]\]/ } @added if $was ne $is;
    push @show, { body => join("\n\n", @added), html_url => $it->{url}, created_at => $it->{updated}, label => 'lines added to the text' } if @added;
  }
  my %status = (open => T('reopened'), closed => T('closed'), merged => T('merged'));
  my $closed_now = $afresh && $it->{closed} && epoch($it->{closed}) >= $from;
  push @what, $status{ $it->{status} } if $closed_now or $old && $old->{status} ne $it->{status};
  push @what, T('title changed (was: %s)', $old->{title}) if $old && $old->{title} ne $it->{title};

  my @new = sort { $a->{created_at} cmp $b->{created_at} } grep { is_fresh($_, $known, $from) } @$comments;
  for my $c (@new) {
    my $k = $known->{ $c->{id} };
    $c->{label} = $c->{id} =~ /^review/ ? 'review'
      : epoch($c->{created_at}) < $from || $k && $k ne $c->{updated_at} ? 'edited comment' : $c->{path} ? 'comment on the code' : 'comment';
  }
  my %ids = (%$known, map { $_->{id} => $_->{updated_at} } @$comments);
  $state->{items}{$key} = { updated => $it->{updated}, title => $it->{title}, status => $it->{status}, body => $it->{body}, comments => \%ids };

  my @others = grep { !is_self($_->{user}) && !is_ignored($_->{user}) } @new;
  push @what, T('comments: %s', scalar @others) if @others;
  @show = grep { !is_self($_->{user}) } @show;
  my ($last_mine)  = sort { $b cmp $a } map { $_->{created_at} } grep { is_self($_->{user}) } @$comments;
  my ($last_other) = sort { $b cmp $a } map { $_->{updated_at} // $_->{created_at} } @others, @show;
  $it->{answered} = $last_mine if $last_mine and $last_other and $last_mine gt $last_other;

  my $own_new = $is_new && is_self($it->{author});
  if (@what > ($own_new ? 1 : 0) or @show) {
    push @what, T('now %s', $status{ $it->{status} }) if !$old && !$is_new && !$closed_now && $it->{status} ne 'open';
    return add_event($it, \@what, [ @show, @others ], $involved{$key}, $is_new);
  }
  return if !@new && ($old ? $old->{updated} eq $it->{updated} : epoch($it->{updated}) < $from);
  push @minor, { %$it, why => (grep { is_self($_->{user}) } @new) || $own_new ? T('only your own writing')
    : @new ? T('only bots') : T('updated without a comment (commits, labels, ...)') };
}

sub is_fresh {
  my ($c, $known, $from) = @_;
  return epoch($c->{updated_at}) >= $from if defined $forced;
  my $k = $known->{ $c->{id} };
  return $k ne $c->{updated_at} if $k;
  return epoch($c->{updated_at}) >= (%$known ? $from - 7 * 86400 : $from);
}

sub add_event {
  my ($it, $what, $show, $mine, $is_new) = @_;
  my $text = join "\n", map { without_quotes($_->{body}) } @$show;
  $text = "$it->{title}\n$text" if $is_new;
  my $named = $names_re && $text =~ $names_re;
  my @kw = keywords("$it->{title}\n$text");
  # The date of a discussion may be older than its latest reply
  my ($latest) = sort { $b cmp $a } $it->{updated}, map { $_->{updated_at} // $_->{created_at} } @$show;
  push @events, { %$it, updated => $latest, what => $what, show => $show, kw => \@kw, section => $named ? 1 : $mine ? 2 : @kw ? 3 : 4 };
}

sub pushes {
  my ($owner, $detail, $from) = @_;
  my $list = eval { [ github_all("/orgs/$owner/repos?sort=pushed&per_page=100", 3) ] };
  if (!$list) { die $@ unless $@ =~ /HTTP 404/; $list = [ github_all("/users/$owner/repos?sort=pushed&per_page=100", 3) ] }
  for my $r (@$list) {
    my $name = $r->{full_name};
    my $old = $state->{repos}{$name};
    my $pushed = $r->{pushed_at} or next;
    # Look again at a push whose CI had not ended the last time, but not for ever
    my $ci_open = $old && $old->{ci_open} && !defined $forced && $now - epoch($pushed) < 7 * 86400;
    my $same = $old && $old->{pushed} eq $pushed && !defined $forced;
    next if !$ci_open and epoch($pushed) < $from || $same;
    my $was = $old // {};
    my $e = { repo => $name, url => $r->{html_url}, pushed => $pushed, new => epoch($r->{created_at}) >= $from && (!$old || defined $forced) };
    my %rec = (pushed => $pushed, shas => $was->{shas} // [], tags => $was->{tags}, runs => $was->{runs} // []);
    # Without a token GitHub answers 60 requests per hour, so only name the repository.
    if ($detail and $token) {
      my %sha = map { $_ => 1 } @{ $rec{shas} };
      my $since = $old && !defined $forced ? min($from, epoch($old->{pushed})) : $from;
      my @all = eval { github_all("/repos/$name/commits?per_page=100&since=" . iso($since), 3) };
      die $@ if $@ and $@ !~ /HTTP 409/;    # 409: a repository that is still empty
      my @c = grep { defined $forced || !$sha{ $_->{sha} } } @all;
      $e->{commits} = [ map { +{ sha => substr($_->{sha}, 0, 8), title => (split /\n/, $_->{commit}{message})[0] // '',
        author => $_->{author}{login} // $_->{commit}{author}{name}, url => $_->{html_url} } } @c ];
      my @tags = @{ github("/repos/$name/tags?per_page=30") };
      my %known = map { $_ => 1 } @{ $rec{tags} // [] };
      my %in = map { $_->{sha} => 1 } @c;
      $e->{tags} = [ map { $_->{name} } grep { $rec{tags} && !defined $forced ? !$known{ $_->{name} } : $in{ $_->{commit}{sha} } } @tags ];
      my %run = map { $_ => 1 } @{ $rec{runs} };
      my $runs = ci_runs($name, $since);
      my (%latest, @fail, @earlier);
      # Of each workflow and branch the latest run that has ended tells the state.  The latest comes first.
      for my $run (grep { ci_failed($_) || ($_->{conclusion} // '') eq 'success' } @$runs) {
        my $latest = $latest{"$run->{name}\0" . ($run->{head_branch} // '')} //= $run;
        $run->{repaired} = !ci_failed($latest);
        push @{ $latest == $run ? \@fail : \@earlier }, $run if ci_failed($run) and defined $forced || !$run{ $run->{id} };
      }
      $e->{ci} = [ map { +{ name => $_->{name}, branch => $_->{head_branch}, title => $_->{display_title}, url => $_->{html_url} } } @fail ];
      $e->{ci_earlier} = [ map { +{ name => $_->{name}, branch => $_->{head_branch}, url => $_->{html_url}, repaired => $_->{repaired} } } @earlier ];
      $rec{ci_open} = 1 if grep { ($_->{status} // 'completed') ne 'completed' } @$runs;
      $rec{shas} = [ head(300, uniq((map { $_->{sha} } @all), @{ $rec{shas} })) ];
      $rec{tags} = [ uniq((map { $_->{name} } @tags), @{ $rec{tags} // [] }) ];
      $rec{runs} = [ head(100, uniq((map { $_->{id} } @fail, @earlier), @{ $rec{runs} })) ];
      $e->{ci_only} = $same;
    }
    push @repo_events, $e unless $same and !$e->{commits} || !(map { @{ $e->{$_} } } qw(commits tags ci ci_earlier));
    $state->{repos}{$name} = \%rec;
  }
}

# The CI runs since a time, the latest first.  A busy day has more than one page of them.
sub ci_runs {
  my ($name, $since) = @_;
  my $path = "/repos/$name/actions/runs?per_page=100&created=" . uri('>=' . iso($since));
  my (@runs, %seen);
  for my $page (1 .. 10) {
    my $d = github("$path&page=$page");
    my @r = @{ $d->{workflow_runs} };
    push @runs, grep { !$seen{ $_->{id} }++ } @r;    # a run that began meanwhile moves the others to the next page
    return \@runs if !@r or @runs >= $d->{total_count};
  }
  push @notes, T('%s has more than 1000 CI runs in this time; only the latest were read.', $name);
  return \@runs;
}

sub ci_failed { my ($run) = @_; return ($run->{conclusion} // '') =~ /^(?:failure|timed_out|startup_failure)$/ }

sub github { return github_request($API . $_[0])->{data} }

sub github_all {
  my ($path, $max_pages) = @_;
  my ($url, @all) = ($API . $path);
  for (my $page = 1; $url; $page++) {
    my $r = github_request($url);
    push @all, @{ $r->{data} };
    ($url) = map { /<([^>]+)>;\s*rel="next"/ ? $1 : () } split /,\s*(?=<)/, $r->{headers}{link} // '';
    if ($url and $page >= ($max_pages // 20)) { push @notes, T('%s is long; only the first %s pages were read.', $path, $page); last }
    die T('the address of the next page is not at GitHub'), "\n" if $url and index($url, "$API/") != 0;
  }
  return @all;
}

sub graphql {
  my ($query, $vars) = @_;
  my $r = github_request("$API/graphql", JSON::PP->new->utf8->encode({ query => $query, variables => $vars }));
  die 'GraphQL: ', join('; ', map { $_->{message} } @{ $r->{data}{errors} }), "\n" if $r->{data}{errors};
  return $r->{data}{data};
}

sub github_request {
  my ($url, $post) = @_;
  my $kind = $url =~ m{/search/} ? 'search' : $post ? 'graphql' : 'core';
  $rate{stop} = 0;
  for my $try (1 .. 3) {
    my $lim = $rate{$kind};
    if ($lim and $lim->{left} <= 0 and $lim->{reset} > time) {
      my $wait = $lim->{reset} - time + 1;
      # The limit of the search ends within a minute: wait.  The hourly one is left to the next run.
      if ($wait > 90) { $rate{stop} = 1; die T("GitHub's request limit is reached (until %s)", strftime('%H:%M', localtime $lim->{reset})), "\n" }
      say STDERR T("Waiting %s seconds for GitHub's search limit (per minute)", $wait);
      sleep $wait;
    }
    my $r = http($url, post => $post, headers => [ 'Accept: application/vnd.github+json', 'X-GitHub-Api-Version: 2022-11-28',
      $post ? 'Content-Type: application/json' : (), $token ? "Authorization: Bearer $token" : () ]);
    my $h = $r->{headers};
    $rate{$kind} = { left => $h->{'x-ratelimit-remaining'}, reset => $h->{'x-ratelimit-reset'} } if defined $h->{'x-ratelimit-remaining'};
    my $data = eval { JSON::PP->new->utf8->decode($r->{content}) };
    if ($r->{status} == 200) { return { data => $data, headers => $h } if ref $data; die T("GitHub's answer is not JSON"), "\n" }
    my $msg = ref $data eq 'HASH' ? $data->{message} // '' : '';
    if ($r->{status} =~ /^(?:403|429)$/ and $msg =~ /rate limit/i || $h->{'retry-after'}) {
      $rate{$kind} = { left => 0, reset => $h->{'retry-after'} ? time + $h->{'retry-after'}
        : ($h->{'x-ratelimit-remaining'} // 1) == 0 ? $h->{'x-ratelimit-reset'} : time + 60 };
      next if $try < 3;
    }
    if ($r->{status} =~ /^50[0234]$/ and $try < 3) { sleep($ENV{PDL_CRAWLER_CURL} ? 0 : 2 * $try); next }
    $msg = T('the token is not valid or has expired') if $r->{status} == 401;
    die "HTTP $r->{status} $msg (" . short_url($url) . ")\n";
  }
}

# ---------------------------------------------------------------- CPAN

sub run_cpan {
  my ($c) = @_;
  my @pickup = @{ $c->{pickup} // [] };
  my %before = %{ $state->{cpan} };
  source('cpan', T('New releases on CPAN'), sub {
    my ($from) = @_;
    my @authors = uniq(@{ $c->{authors} // [] }, @pickup);
    my @should = ((map { +{ prefix => { distribution => $_ } } } @{ $c->{prefixes} // [] }), @authors ? { terms => { author => \@authors } } : ());
    for my $r (cpan_releases($from, { bool => { should => \@should } })) {
      my $key = "$r->{author}/$r->{name}";
      next if $state->{cpan}{$key} and !defined $forced;
      $state->{cpan}{$key} = $r->{date};
      push @cpan_events, $r;
    }
  });
  source('cpan-pickup', T('Latest releases by %s', join ', ', @pickup), sub { cpan_pickup($_[0], $c->{pickup_days} // 3, \%before, @pickup) }) if @pickup;
  source('cpan-now', T('Current releases on CPAN'), sub {
    for my $dist (@{ $c->{show_current} // [] }) {
      my $r = http("$CPAN/release/$dist");
      if ($r->{status} == 404) { push @cpan_now, { distribution => $dist }; next }
      die "HTTP $r->{status} ($dist)\n" if $r->{status} != 200;
      push @cpan_now, JSON::PP->new->utf8->decode($r->{content});
    }
  });
}

# The releases since a time that match a filter, the latest first
sub cpan_releases {
  my ($from, $filter) = @_;
  my $r = http("$CPAN/release/_search", headers => ['Content-Type: application/json'], post => JSON::PP->new->utf8->encode({
    size => 500, sort => [ { date => 'desc' } ], _source => [qw(name distribution version author date resources.repository)],
    query => { bool => { filter => [ { range => { date => { gte => strftime('%Y-%m-%dT%H:%M:%S', gmtime $from) } } }, $filter ] } } }));
  die "HTTP $r->{status} " . substr($r->{content}, 0, 200) . "\n" if $r->{status} != 200;
  my $hits = JSON::PP->new->utf8->decode($r->{content})->{hits}{hits};
  ref $hits eq 'ARRAY' or die T("the form of MetaCPAN's answer has changed"), "\n";
  return map { $_->{_source} } @$hits;
}

# What these authors released in the last days, also if it was reported before, with what Changes says
sub cpan_pickup {
  my ($from, $days, $before, @authors) = @_;
  $from = min($from, $now - $days * 86400) unless defined $forced;
  my @all = cpan_releases($from, { terms => { author => \@authors } });
  for my $author (@authors) {
    my @r = sort { $a->{distribution} cmp $b->{distribution} || $a->{date} cmp $b->{date} } grep { $_->{author} eq $author } @all;
    push @pickups, { author => $author, from => $from, releases => \@r, new => scalar grep { !$before->{"$author/$_->{name}"} } @r };
  }
  $state->{cpan}{"$_->{author}/$_->{name}"} //= $_->{date} for @all;
  # What follows may fail; the names are in the report all the same
  my %changes;
  for (my @rest = @all; my @some = splice @rest, 0, 50;) {
    my $r = http("$CPAN/changes/by_releases?" . join '&', map { 'release=' . uri("$_->{author}/$_->{name}") } @some);
    die "HTTP $r->{status} (Changes)\n" if $r->{status} != 200;
    my $list = JSON::PP->new->utf8->decode($r->{content})->{changes};
    ref $list eq 'ARRAY' or die T("the form of MetaCPAN's answer has changed"), "\n";
    $changes{"$_->{author}/$_->{release}"} = $_ for @$list;
  }
  for my $r (@all) {
    $r->{changes_read} = 1;
    my $c = $changes{"$r->{author}/$r->{name}"} or next;
    $r->{items} = changes_items($c->{changes_text}, $r->{version});
    $r->{changes_file} = $c->{changes_file};
  }
  if (!$token) { push @notes, T('The releases by %s were not compared with GitHub, because there is no GitHub token.', join ', ', @authors) if @all; return }
  my (%text, @errors);
  for my $r (@all) {
    $r->{on_github} = 'unknown';
    my $name = release_repo($r);
    next unless $name and $r->{items};    # without an entry on CPAN, its absence at GitHub means nothing
    my $path = "/repos/$name/contents/" . join '/', map { uri($_) } split m{/}, $r->{changes_file};
    if (!exists $text{$path}) {
      my $d = eval { github($path) };    # the file on the default branch
      if (!$d and $@ !~ /^HTTP 404/) { die $@ if $rate{stop}; push @errors, $@ =~ s/\s+\z//r }
      $text{$path} = ref $d eq 'HASH' ? decode_base64($d->{content} // '') : '';
    }
    $r->{on_github} = changes_items($text{$path}, $r->{version}) ? 'yes' : 'no' if length $text{$path};
  }
  die join('; ', uniq(@errors)), "\n" if @errors;
}

# Merged PRs in the repositories of others whose commit is not in the latest release on CPAN.  Listed at
# every run until it is there, which is told once.
sub cpan_waits {
  my ($login) = @_;
  my ($total, @prs) = own_prs($login);
  my (%repo, @errors);
  for my $it (grep { $_->{pull_request}{merged_at} } @prs) {
    (my $repo = $it->{repository_url}) =~ s{.*/repos/}{};
    my $key = lc "$repo/$it->{number}";
    push @{ $repo{$repo} }, { repo => $repo, number => $it->{number}, kind => 'PR', title => $it->{title}, url => $it->{html_url}, merged => $it->{pull_request}{merged_at}, key => $key, it => $it }
      if !$self{ lc((split m{/}, $repo)[0]) } and ($state->{pr_cpan}{$key} // '') ne 'released';
  }
  my $release = latest_releases(keys %repo);
  for my $repo (sort keys %repo) {
    my $rel = $release->{$repo} or next;    # not a distribution on CPAN
    for my $pr (@{ $repo{$repo} }) {
      my $there = eval { is_released($pr, $rel) };
      if (!defined $there) { die $@ if $rate{stop}; push @errors, $@ =~ s/\s+\z//r; next }
      # Without a tag it can never be told, so name it for a year only
      next if $there eq 'unknown' and $now - epoch($pr->{merged}) > 365 * 86400;
      my $was = $state->{pr_cpan}{ $pr->{key} };
      $state->{pr_cpan}{ $pr->{key} } = $there eq 'yes' ? 'released' : 'waiting';
      push @cpan_waits, { pr => $pr, release => $rel, there => $there } if $there ne 'yes' or $was;    # what was there from the start is no news
    }
  }
  die join('; ', uniq(@errors)), "\n" if @errors;
}

# The latest release on CPAN of what is in each of these repositories, by the address in its metadata
sub latest_releases {
  my @repos = @_ or return {};
  my %urls = map { my $n = $_; map { ("https://$_" => 1, "https://$_.git" => 1, "http://$_" => 1, "http://$_.git" => 1, "git://$_" => 1, "git://$_.git" => 1,
    "ssh://git\@$_.git" => 1, 'git@' . ($_ =~ s{/}{:}r) . '.git' => 1) } "github.com/$n", lc "github.com/$n" } @repos;
  my @urls = sort keys %urls;
  my $r = http("$CPAN/release/_search", headers => ['Content-Type: application/json'], post => JSON::PP->new->utf8->encode({
    size => 500, sort => [ { date => 'desc' } ], _source => [qw(name distribution version author date resources.repository)],
    query => { bool => { filter => [ { term => { status => 'latest' } }, { bool => { should => [ map { +{ terms => { "resources.repository.$_" => \@urls } } } qw(url web) ] } } ] } } }));
  die "HTTP $r->{status} " . substr($r->{content}, 0, 200) . "\n" if $r->{status} != 200;
  my $hits = JSON::PP->new->utf8->decode($r->{content})->{hits}{hits};
  ref $hits eq 'ARRAY' or die T("the form of MetaCPAN's answer has changed"), "\n";
  my %by;
  for my $rel (map { $_->{_source} } @$hits) { push @{ $by{ lc(release_repo($rel) // '') } }, $rel }
  # An old distribution may name the same repository: take the one with its name, else the latest
  my %latest;
  for my $repo (@repos) {
    my $name = lc $repo =~ s{.*/}{}r;
    ($latest{$repo}) = sort { (lc $b->{distribution} eq $name) <=> (lc $a->{distribution} eq $name) || $b->{date} cmp $a->{date} } @{ $by{ lc $repo } // [] };
  }
  return \%latest;
}

# The repository at GitHub that the metadata of a release names
sub release_repo {
  my ($rel) = @_;
  my ($name) = map { m{\bgithub\.com[/:]([\w.-]+/[\w.-]+?)(?:\.git)?/?$}i ? $1 : () } grep { defined } @{ $rel->{resources}{repository} // {} }{qw(web url)};
  return $name;
}

# Is the commit that merged this PR in the release?  The tag tells; a date would not, as a release can come from another branch.
sub is_released {
  my ($pr, $rel) = @_;
  return 'no' if epoch($rel->{date}) < epoch($pr->{merged});
  my $sha = closed_pr_head($pr->{repo}, $pr->{it})->{merge} or return 'unknown';
  my $v = $rel->{version} =~ s/^v//r;
  for my $tag ($v, "v$v", "$rel->{distribution}-$v") {
    my $d = eval { github("/repos/$pr->{repo}/compare/" . uri($tag) . "...$sha?per_page=1") };
    if (!$d) { die $@ unless $@ =~ /^HTTP 404/; next }
    return $d->{status} =~ /^(?:identical|behind)$/ ? 'yes' : 'no';
  }
  return 'unknown';
}

# The items under the heading of a version in a Changes file.  Nothing if there is no such heading.
sub changes_items {
  my ($text, $version) = @_;
  my $want = $version =~ s/^v|-TRIAL\d*$//gr;
  my ($here, $open, $found, @items);
  for my $line (split /\r?\n/, $text) {
    my ($v) = $line =~ /^(?:#+\s*)?(?:(?:version|release|revision)\b[\s:]*)?\[?v?(\d\w*(?:\.\w+)*|\{\{\$NEXT\}\})/i;
    if (defined $v and $v eq $want || $v =~ /[.\$]/) {
      $here = $v eq $want;
      $found ||= $here;
      $open = 0;
      next;
    }
    next if !$here or $line =~ /^\s*(?:[-=~*]{3,}|#+\s.*|\[[^\]]*\])\s*$/;    # lines and headings between the items
    (my $item = $line) =~ s/^\s+|\s+$//g;
    if (!length $item) { $open = 0 }
    elsif ($item =~ s/^[-*+]\s+// or !$open) { push @items, $item; $open = 1 }
    else { $items[-1] .= " $item" }
  }
  return $found ? \@items : undef;
}

# ---------------------------------------------------------------- Ordinary pages

sub run_page {
  my ($p) = @_;
  my $url = $p->{url};
  my $title = $p->{label} // $url;
  source("page:$url", T('Page %s', $url), sub {
    my $r = http($url, headers => ['Accept: text/html,text/plain;q=0.9,*/*;q=0.5']);
    my $old = $state->{pages}{$url};
    if ($r->{status} == 404 and $p->{missing_ok}) {
      push @page_events, { title => $title, url => $url, note => T('The page is gone (404).'), lines => [] } if $old && $old->{status} == 200;
      $state->{pages}{$url} = { status => 404, lines => [] };
      return;
    }
    die "HTTP $r->{status}\n" if $r->{status} != 200;
    my @lines = page_lines($r, $url);
    @lines = grep { /$p->{only}/i } @lines    if $p->{only};
    @lines = grep { !/$p->{ignore}/i } @lines if $p->{ignore};
    # Do not say "no change" when the content was not there
    die T('no text found (the page has changed, or it shows a browser check)'), "\n" if !@lines and !$p->{only};
    die T('the page had %s lines the last time and has only %s now', scalar @{ $old->{lines} }, scalar @lines), "\n"
      if $old and !$p->{only} and @{ $old->{lines} } > 20 and @lines < @{ $old->{lines} } / 10;
    if (!$old) { push @notes, T('"%s" was read for the first time; changes are shown from the next run on.', $title) }
    elsif ($old->{status} == 404) { push @page_events, { title => $title, url => $url, note => T('**The page exists now; it did not the last time.**'), lines => [ head(10, @lines) ] } }
    elsif (my @added = added_lines([ @{ $old->{lines} }, @{ $old->{gone} // [] } ], \@lines)) {
      push @page_events, { title => $title, url => $url, note => T('lines added: %s', scalar @added), lines => \@added };
    }
    # Keep some of the lines that have gone, so that they are not reported again when they come back
    my %in = map { $_ => 1 } @lines;
    my @gone = $old ? grep { !$in{$_} } @{ $old->{gone} // [] }, @{ $old->{lines} } : ();
    $state->{pages}{$url} = { status => 200, lines => \@lines, gone => [ @gone > 2000 ? @gone[ -2000 .. -1 ] : @gone ] };
  });
}

sub page_lines {
  my ($r, $url) = @_;
  my $html = eval { decode('UTF-8', $r->{content}, FB_CROAK | LEAVE_SRC) } // decode('ISO-8859-1', $r->{content});
  if (($r->{headers}{'content-type'} // '') =~ /html/i or $html =~ /<html/i) {
    $html =~ s/<!--.*?-->//gs;
    $html =~ s{<(script|style|noscript|svg|head)\b.*?</\1\s*>}{}gis;
    $html =~ s{<a\b[^>]*?\bhref\s*=\s*(["'])(.*?)\1[^>]*>(.*?)</a\s*>}{ link_text($3, $2, $url) }gise;
    $html =~ s{<(?:br|/?(?:p|div|li|ul|ol|tr|table|h[1-6]|pre|section|article|header|footer|blockquote|dt|dd|hr))\b[^>]*>}{\n}gi;
    $html =~ s/<[^>]*>/ /g;
    $html = entities($html);
  }
  my %seen;
  return grep { /\p{L}.*\p{L}.*\p{L}/ && !$seen{$_}++ } map { s/[\s\x{a0}]+/ /gr =~ s/^ | $//gr } split /\n/, $html;
}

sub link_text {
  my ($text, $href, $base) = @_;
  $text =~ s/<[^>]*>/ /g;
  $text =~ s/\s+/ /g;
  $text =~ s/^ | $//g;
  $href = entities($href);
  return $text if !length $text or $href =~ /^(?:#|\?|javascript:|mailto:)/i;
  my ($scheme, $host) = $base =~ m{^(https?:)(//[^/]+)}i;
  $href = $href =~ m{^https?://}i ? $href : $href =~ m{^//} ? $scheme . $href : $href =~ m{^/} ? $scheme . $host . $href : ($base =~ s{[^/]*$}{}r) . $href;
  return "[$text]($href)";
}

sub entities {
  my ($s) = @_;
  my %e = (amp => '&', lt => '<', gt => '>', quot => '"', apos => "'", nbsp => ' ', mdash => '—', ndash => '–', hellip => '…', copy => '©');
  $s =~ s{&(?:#x([0-9a-f]{1,6})|#([0-9]{1,7})|(\w+));}{ my $n = defined $1 ? hex $1 : $2;
    defined $n ? ($n > 31 && $n < 0x110000 && !($n >= 0xD800 && $n < 0xE000) ? chr $n : ' ') : $e{$3} // "&$3;" }gie;
  return $s;
}

# ---------------------------------------------------------------- The report

sub report {
  my $last = $state->{last_run};
  my $o = '# ' . T('News about PDL') . strftime(' %Y-%m-%d %H:%M', localtime $now) . "\n\n";
  $o .= (defined $forced ? T('From %s on (--since)', when_(iso($forced))) : $last ? T('Last run: %s', when_($last)) : T('First run: the last %s days', $first_days)) . "\n";
  $o .= T('Times are those of this machine. The quoted text is an excerpt, not a summary.') . "\n\n" . summary();
  $o .= "\n## " . T('Not read') . "\n\n" . T('These are read from the same point again the next time.') . "\n\n" . join('', map { "- $_\n" } @problems) if @problems;

  my @title = (undef, T('Your name is mentioned'), T('News where you take part'), T('News with one of your keywords'), T('Other news'));
  for my $s (1 .. 4) {
    my @e = sort { $b->{updated} cmp $a->{updated} } grep { $_->{section} == $s } @events;
    next unless @e or $s == 1;
    $o .= "\n## $s. $title[$s]" . paren(scalar @e) . "\n";
    $o .= "\n" . T('None') . "\n" unless @e;
    $o .= event_md($_, $s <= 2 ? 700 : 350) for @e;
  }
  $o .= "\n## " . T('Your open PRs') . paren(scalar @open_prs) . "\n\n" . join('', map { open_pr_md($_) }
    sort { ($b->{my_turn} // 0) <=> ($a->{my_turn} // 0) || $a->{created} cmp $b->{created} } @open_prs) if @open_prs;
  $o .= "\n## " . T('Branches you can delete') . paren(scalar @branches) . "\n\n" . T('Use "Delete branch" at the end of the page of the PR, or the command.') . "\n\n"
    . join('', map { branch_md($_) } sort { branch_rank($a) <=> branch_rank($b) } @branches) if @branches;
  $o .= "\n## " . T('Merged, not on CPAN yet') . paren(scalar grep { $_->{there} ne 'yes' } @cpan_waits) . "\n\n"
    . join('', map { cpan_wait_md($_) } sort { ($b->{there} eq 'yes') <=> ($a->{there} eq 'yes') || $a->{pr}{merged} cmp $b->{pr}{merged} } @cpan_waits) if @cpan_waits;
  $o .= "\n## " . T('Not answered yet in your repositories') . paren(scalar @unanswered) . "\n\n"
    . join('', map { '- ' . link_md($_) . paren(login($_->{author}) . comma() . when_($_->{created})) . "\n" } @unanswered) if @unanswered;

  $o .= "\n## " . T('Changed pages') . paren(scalar @page_events) . "\n" if @page_events;
  for my $p (@page_events) {
    $o .= "\n### [" . md($p->{title}) . "]($p->{url})" . (is_named_page($p) ? ' ★' . T('your name') : '') . "\n\n$p->{note}\n\n";
    my @l = @{ $p->{lines} };
    my @rank = sort { score($l[$b]) <=> score($l[$a]) or $a <=> $b } 0 .. $#l;
    $o .= join '', map { '- ' . clip($l[$_], 240) . "\n" } sort { $a <=> $b } head(15, @rank);
    $o .= '- ' . T('more lines: %s', @l - 15) . "\n" if @l > 15;
  }
  if (@cpan_events or @cpan_now or @pickups) {
    $o .= "\n## CPAN" . paren(T('new releases: %s', scalar @cpan_events)) . "\n\n";
    $o .= sprintf "- %s [%s](https://metacpan.org/release/%s/%s) %s\n", when_($_->{date}), $_->{name}, $_->{author}, $_->{name}, $_->{author} for @cpan_events;
    $o .= (@cpan_events ? "\n" : '') . T('Current:') . ' ' . join(comma(), map { $_->{version}
      ? "$_->{distribution} $_->{version}" . paren(when_($_->{date}) =~ s/ .*//r) : T('%s is not on CPAN', $_->{distribution}) } @cpan_now) . "\n" if @cpan_now;
  }
  $o .= pickup_md($_) for @pickups;
  $o .= pushes_md() if @repo_events;
  $o .= "\n## " . T('Small updates') . paren(scalar @minor) . "\n\n" . join('', map { '- ' . link_md($_) . " — $_->{why}\n" } @minor) if @minor;
  my @mine = grep { $_->{section} <= 2 && is_waiting($_) } @events;
  if (@mine) {
    $o .= "\n## " . T('Perhaps waiting for your answer') . "\n\n" . T('Open items where somebody else wrote last. Answers given elsewhere, such as on IRC, are not known here.') . "\n\n";
    $o .= '| ' . join(' | ', T('Who'), T('What'), T('State'), T('Next step'), T('Where')) . " |\n|---|---|---|---|---|\n";
    for my $e (@mine) {
      my $who = join ', ', uniq(map { login($_->{user}) } grep { $_->{user} } @{ $e->{show} });
      $o .= "| $who | " . md(clip($e->{title}, 90)) . paren(short($e)) . ' | ' . when_($e->{updated}) . ' ' . join(comma(), map { md($_) } @{ $e->{what} }) . " |  | $e->{url} |\n";
    }
  }
  $o .= "\n## " . T('Notes') . "\n\n" . join('', map { "- $_\n" } uniq(@notes)) if @notes;
  return $o;
}

sub open_pr_md {
  my ($pr) = @_;
  my @s;
  push @s, T('draft') if $pr->{draft};
  if ($pr->{ci}) {    # the details were read
    push @s, '**' . T('conflicts with the branch it is for') . '**' if $pr->{conflict};
    my $c = $pr->{other};
    push @s, $c ? T('last answer: %s', login($c->{user}) . ' ' . when_($c->{created_at})) : T('no answer yet');
    push @s, T('You answered at %s', when_($pr->{answered})) if $pr->{answered};
    my $v = $pr->{verdict};
    push @s, T('approved by %s', join ', ', @$_) for grep { @$_ } [ grep { $v->{$_} eq 'APPROVED' } sort keys %$v ];
    push @s, '**' . T('changes requested by %s', join ', ', @$_) . '**' for grep { @$_ } [ grep { $v->{$_} eq 'CHANGES_REQUESTED' } sort keys %$v ];
    my @ci = @{ $pr->{ci} };
    my @fail = grep { ci_failed($_) } @ci;
    push @s, '**' . T('CI failed:') . '** ' . join(', ', map { '[' . md($_->{name}) . "]($_->{html_url})" } @fail) if @fail;
    push @s, T('CI waits for the approval of a maintainer') if grep { ($_->{conclusion} // '') eq 'action_required' } @ci;
    push @s, T('CI has not ended') if grep { ($_->{status} // 'completed') ne 'completed' } @ci;
    push @s, !@ci ? T('no CI run') : (grep { ($_->{conclusion} // '') !~ /^(?:success|skipped|neutral)$/ } @ci) ? T('CI did not pass') : T('CI passed')
      if !@ci or !grep { ci_failed($_) || ($_->{conclusion} // '') eq 'action_required' || ($_->{status} // 'completed') ne 'completed' } @ci;
  }
  push @s, T('details could not be read') if $pr->{unread};
  return '- ' . link_md($pr) . paren(T('opened %s', when_($pr->{created}))) . (@s ? ' — ' . join(comma(), @s) : '') . "\n";
}

# Merged ones first, those to be checked last
sub branch_rank { my ($left) = @_; return $left->{moved} ? 2 : $left->{pr}{merged} ? 0 : 1 }

sub branch_md {
  my ($left) = @_;
  my $pr = $left->{pr};
  my $what = $pr->{merged} ? T('merged') : T('closed without a merge; delete it if it is no longer needed');
  # Branch names may contain characters that mean something in a URL or to the shell
  my $path = join '/', map { uri($_) } split m{/}, $left->{branch};
  $what .= comma() . '**' . T('check first: the branch has changed since the PR') . "** ([" . T('difference') . "](https://github.com/$left->{repo}/compare/$pr->{sha}...$path))" if $left->{moved};
  my $arg = $left->{branch} =~ m{^[\w./-]+$}a ? $left->{branch} : "'" . ($left->{branch} =~ s/'/'\\''/gr) . "'";
  return '- ' . link_md($pr) . " — $what\n  - `git push https://github.com/$left->{repo}.git --delete $arg`\n";
}

sub cpan_wait_md {
  my ($w) = @_;
  my $rel = $w->{release};
  my $name = "[$rel->{distribution} $rel->{version}](https://metacpan.org/release/$rel->{author}/$rel->{name})" . paren(when_($rel->{date}));
  my $what = $w->{there} eq 'yes' ? '**' . T('is now on CPAN, in %s', $name) . '**' : $w->{there} eq 'no' ? T('not in the latest release, %s', $name)
    : T('unknown whether it is in %s, because that version has no tag at GitHub', $name);
  return '- ' . link_md($w->{pr}) . paren(T('merged') . ' ' . when_($w->{pr}{merged})) . " — $what\n";
}

sub pickup_md {
  my ($p) = @_;
  my @r = @{ $p->{releases} };
  my $o = "\n### [$p->{author}](https://metacpan.org/author/$p->{author})" . paren(pickup_count($p)) . "\n\n";
  return $o . T('None') . "\n" unless @r;
  my $names = sub { join comma(), map { "$_->{distribution} $_->{version}" } @_ };
  $o .= $names->(@r) . "\n";
  $o .= "\n" if grep { $_->{on_github} || $_->{changes_read} } @r;
  if (my @no = grep { ($_->{on_github} // '') eq 'no' } @r) { $o .= '- **' . T('Not in the Changes file on the default branch at GitHub:') . '** ' . $names->(@no) . "\n" }
  if (my @un = grep { ($_->{on_github} // '') eq 'unknown' } @r) { $o .= '- ' . T('Could not be compared with GitHub:') . ' ' . $names->(@un) . "\n" }
  if (my @none = grep { $_->{changes_read} && !@{ $_->{items} // [] } } @r) { $o .= '- ' . T('Nothing in Changes about this version:') . ' ' . $names->(@none) . "\n" }
  # What several releases say in the same words is given once
  my (%in, @order);
  for my $r (@r) {
    for my $item (uniq(@{ $r->{items} // [] })) {
      my $k = lc $item =~ s/\s+/ /gr =~ s/\.$//r;
      push @order, [ $k, $item ] if !$in{$k};
      push @{ $in{$k} }, $r;
    }
  }
  return $o unless @order;
  $o .= "\n" . T('From Changes:') . "\n\n";
  $o .= '- ' . md(clip($_->[1], 240)) . paren(@{ $in{ $_->[0] } } == @r ? T('all %s', scalar @r) : @{ $in{ $_->[0] } } . ': ' . $names->(@{ $in{ $_->[0] } })) . "\n" for grep { @{ $in{ $_->[0] } } > 1 } @order;
  for my $r (@r) {
    my @own = map { $_->[1] } grep { my $of = $in{ $_->[0] }; @$of == 1 && $of->[0] == $r } @order or next;
    $o .= "- **$r->{distribution} $r->{version}**\n" . join '', map { '  - ' . md(clip($_, 240)) . "\n" } head(8, @own);
    $o .= '  - ' . T('more items: %s', @own - 8) . "\n" if @own > 8;
  }
  return $o;
}

sub pickup_count {
  my ($p) = @_;
  my $n = T('since %s: %s', when_(iso($p->{from})), scalar @{ $p->{releases} });
  return defined $forced ? $n : $n . comma() . T('not reported before: %s', $p->{new});
}

sub pushes_md {
  my $o = "\n## " . T('Pushes') . paren(T('repositories: %s', scalar @repo_events)) . "\n";
  my (@full, @side, @plain);
  push @{ !$_->{commits} ? \@plain : @{ $_->{commits} } || @{ $_->{tags} } || @{ $_->{ci} } || @{ $_->{ci_earlier} } || $_->{new} ? \@full : \@side }, $_ for @repo_events;
  for my $e (sort { $b->{pushed} cmp $a->{pushed} } @full) {
    my @c = @{ $e->{commits} };
    $o .= "\n### [$e->{repo}]($e->{url})" . ($e->{new} ? ' **' . T('new repository') . '**' : '') . "\n\n";
    $o .= '- ' . T('Tags:') . ' ' . join(', ', @{ $e->{tags} }) . "\n" if @{ $e->{tags} };
    $o .= '- ' . T('CI failed:') . ' [' . md("$_->{name}: $_->{title}") . "]($_->{url})" . paren($_->{branch} // '?') . "\n" for @{ $e->{ci} };
    my %earlier;
    push @{ $earlier{ "$_->{name}\0" . ($_->{branch} // '?') } }, $_ for @{ $e->{ci_earlier} };
    for my $k (sort keys %earlier) {
      my @f = @{ $earlier{$k} };
      $o .= '- ' . T('CI failures before a later run:') . ' ' . md($f[0]{name}) . ' ' . join(', ', map { "[$_]($f[$_ - 1]{url})" } 1 .. @f)
        . paren(($f[0]{branch} // '?') . ($f[0]{repaired} ? comma() . T('passed since') : '')) . "\n";
    }
    $o .= "- [$_->{sha}]($_->{url}) " . md(clip($_->{title}, 110)) . paren($_->{author}) . "\n" for head(8, @c);
    $o .= '- ' . T('more commits: %s', @c - 8) . "\n" if @c > 8;
    $o .= '- ' . T('no new commit on the default branch') . "\n" unless @c or $e->{ci_only};
  }
  my $line = sub { join comma(), map { "[$_->{repo}]($_->{url})" . paren(when_($_->{pushed})) . ($_->{new} ? '**' . T('new') . '**' : '') } @_ };
  $o .= "\n" . T('Pushes without a new commit on the default branch (a tag or another branch), %s:', scalar @side) . ' ' . $line->(@side) . "\n" if @side;
  $o .= "\n" . T('Pushed to, not looked at further, %s:', scalar @plain) . ' ' . $line->(@plain) . "\n" if @plain;
  return $o;
}

sub summary {
  my @n = map { my $s = $_; scalar grep { $_->{section} == $s } @events } 1 .. 4;
  my $pages = grep { is_named_page($_) } @page_events;
  my $turn = grep { $_->{my_turn} } @open_prs;
  my $wait = grep { $_->{there} ne 'yes' } @cpan_waits;
  return join '', map { "- $_\n" }
    T('Your name is mentioned') . ": $n[0]" . ($pages ? comma() . T('and on pages: %s', $pages) : ''),
    T('News where you take part') . ": $n[1]",
    T('News with one of your keywords') . ": $n[2]" . comma() . T('other news') . ": $n[3]" . comma() . T('small updates') . ': ' . @minor,
    T('Your open PRs') . ': ' . @open_prs . ($turn ? comma() . T('perhaps your turn: %s', $turn) : ''),
    (@branches ? T('Branches you can delete') . ': ' . @branches : ()),
    (@cpan_waits ? T('Merged, not on CPAN yet') . ': ' . $wait . ($wait < @cpan_waits ? comma() . T('now on CPAN: %s', @cpan_waits - $wait) : '') : ()),
    T('Not answered yet in your repositories') . ': ' . @unanswered,
    T('Changed pages') . ': ' . @page_events . comma() . T('new CPAN releases') . ': ' . @cpan_events . comma() . T('repositories pushed to') . ': ' . @repo_events,
    (map { T('CPAN releases by %s', $_->{author}) . ' ' . pickup_count($_) } @pickups),
    T('Not read') . ': ' . @problems . ($token ? '' : paren(T('and no Discussions, because there is no token'))) . comma() . T('requests') . ": $requests";
}

sub event_md {
  my ($e, $max) = @_;
  my $o = "\n### " . link_md($e) . "\n\n";
  $o .= '- ' . join(comma(), map { md($_) } @{ $e->{what} }) . paren(when_($e->{updated}) . ($e->{category} ? comma() . $e->{category} : '')) . "\n";
  $o .= '- ' . T('Opened by') . ' ' . login($e->{author}) . "\n" if $e->{author};
  $o .= $e->{answered} ? '- ' . T('You answered at %s', when_($e->{answered})) . "\n" : '- **' . T('No answer from you after this') . "**\n"
    if $e->{answered} || $e->{section} <= 2 && is_waiting($e);
  $o .= '- ' . T('Keywords:') . ' ' . join(', ', @{ $e->{kw} }) . "\n" if @{ $e->{kw} };
  my @show = @{ $e->{show} };
  if (@show > 6) { $o .= '- ' . T('older ones left out: %s', @show - 6) . "\n"; @show = @show[ -6 .. -1 ] }
  for my $c (@show) {
    my $is_body = $c->{label} =~ /text$/;
    my $label = T($c->{label});
    $label .= paren($c->{label} eq 'review' ? lc($c->{state}) =~ tr/_/ /r : $c->{path}) if $c->{label} eq 'review' or $c->{label} eq 'comment on the code';
    my $when = when_($c->{created_at});
    $when = when_($c->{updated_at}) . paren(T('written %s', $when)) if $c->{label} eq 'edited comment';
    my $text = excerpt($c->{body}, $is_body ? $max : 2 * $max);
    $text = T('(no text)') unless length $text or $c->{label} eq 'review';
    $o .= "\n" . ($c->{user} ? '**' . login($c->{user}) . '** ' : '') . '[' . md($label) . "]($c->{html_url}) $when\n\n";
    $o .= join('', map { length $_ ? "> $_\n" : ">\n" } split /\n/, $text) if length $text;
  }
  return $o;
}

# Take paragraphs and list items out of a text, in their order: requests, watched names, questions,
# keywords and the beginning first.
sub excerpt {
  my ($s, $max) = @_;
  $s = without_quotes($s // '');
  $s =~ s/<!--.*?-->//gs;
  # Short code is kept as it is, of longer code only the number of lines
  $s =~ s{^([ \t]*)(```+|~~~+)[^\n]*\n(.*?)^[ \t]*\2[ \t]*$}{ my $code = $3; my $n = () = $code =~ /\n/g;
    $n <= 4 ? "\n" . join("\n", map { /\S/ ? '`` ' . s/^\s+//r . ' ``' : () } split /\n/, $code) . "\n" : "\n" . T('[code, %s lines]', $n) . "\n" }gmse;
  $s =~ s/!\[[^\]]*\]\([^)]*\)|<img\b[^>]*>/T('[image]')/gie;
  $s =~ s/\[([^\[\]]+)\]\(https?:[^)\s]*\)/$1/g;
  $s =~ s{</?(?:details|summary|p|br|sub|sup|b|i|em|strong|a|div|span|kbd|table|tr|td|th)\b[^>]*>}{ }gi;
  $s =~ s/^[ \t]*(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$//gm;    # rules
  my @p = grep { /[\p{L}\p{N}]/ && !/\A\s*#+[^\n]*\z/ && !/\A[\s*_]*(?:Note: )?(?:This comment was )?Drafted with (?:the )?(?:AI )?assist/i }
    split /\n\s*\n|\n(?=[ \t]*(?:[-*+]|\d+[.)])[ \t])/, $s;
  s/^\s+|\s+$//g for @p;
  return '' unless @p;
  my @score = map { score($p[$_], $_) } 0 .. $#p;
  my ($len, %take) = (0);
  for my $i (sort { $score[$b] <=> $score[$a] or $a <=> $b } 0 .. $#p) {
    my $room = $max - $len;
    if ($score[$i] >= 5 and $len < 3 * $max) { $room = max($room, 300) }    # a request or a name may go beyond the limit
    elsif ($room < 80 and $len) { next }
    $take{$i} = clip($p[$i], $room);
    $len += length $take{$i};
  }
  my ($out, $prev) = ('', -1);
  for my $i (sort { $a <=> $b } keys %take) {
    $out .= $i > $prev + 1 ? $prev < 0 ? "…\n\n" : "\n…\n\n" : $prev < 0 ? '' : "\n";
    $out .= "$take{$i}\n";
    $prev = $i;
  }
  $out .= "\n…\n" if $prev < $#p;
  return $out;
}

sub score {
  my ($s, $i) = @_;
  my $n = 0;
  $n += 5 if $names_re && $s =~ $names_re;
  $n += 5 if $s =~ /\bplease\b|\b(?:could|can|would|will|are|do) you\b|\bfeel like\b|\bhaving a go\b|\blet (?:me|us) know\b|\bsend (?:a|the|me|us)\b|してください|お願い|もらえ/i;
  $n += 3 if $s =~ /\?(?:\s|$|["')])/;
  $n += 2 if defined $i && $i == 0;
  $n += 1 if $keywords_re && $s =~ $keywords_re;
  return $n;
}

# ---------------------------------------------------------------- Small tools

sub http {
  my ($url, %a) = @_;
  $requests++;
  say STDERR ($a{post} ? 'POST ' : 'GET ') . short_url($url) if $opt{verbose};
  # The headers go through a file, so that the token does not show in ps
  spew("$tmp/headers", join '', map { "$_\n" } @{ $a{headers} // [] });
  spew("$tmp/post", $a{post}) if $a{post};
  unlink "$tmp/body", "$tmp/reply";
  my @cmd = ($ENV{PDL_CRAWLER_CURL} // 'curl', qw(-q -sS -L --max-redirs 5 --compressed --connect-timeout 20 --max-time 90 --proto), '=https,http',
    '-A', "pdl_web_crawler.pl/$VERSION (personal use)", '-H', "\@$tmp/headers", '-D', "$tmp/reply", '-o', "$tmp/body",
    '-w', '%{http_code}', $a{post} ? ('--data-binary', "\@$tmp/post") : (), $url);
  open my $err, '>&', \*STDERR or die $!;
  open STDERR, '>', "$tmp/err" or die $!;
  my $ok = open my $fh, '-|', @cmd;
  my $status = $ok ? do { local $/; <$fh> } : '';
  close $fh if $ok;
  my $exit = $?;
  open STDERR, '>&', $err or die $!;
  binmode STDERR, ':encoding(UTF-8)';
  die T('curl does not start'), "\n" unless $ok;
  if ($exit) { (my $e = decode('UTF-8', slurp("$tmp/err"))) =~ s/\s+/ /g; die "$e\n" }
  my @blocks = split /\r?\n\r?\n/, -e "$tmp/reply" ? slurp("$tmp/reply") : '';    # one block for each redirect; the last one counts
  my %h = map { /^([^:\s]+):\s*(.*?)\s*$/ ? (lc $1 => $2) : () } split /\r?\n/, $blocks[-1] // '';
  return { status => $status, headers => \%h, content => -e "$tmp/body" ? slurp("$tmp/body") : '' };
}

# The message in the chosen language, filled in like sprintf
sub T { my ($s, @a) = @_; $s = $JA{$s} // $s if $lang eq 'ja'; return @a ? sprintf($s, @a) : $s }
sub comma { return $lang eq 'ja' ? '、' : ', ' }
sub paren { return $lang eq 'ja' ? "($_[0])" : " ($_[0])" }

sub words_re {
  my @w = grep { length } @{ $_[0] // [] } or return;
  my $alt = join '|', map { quotemeta =~ s/(?:\\ )+/\\s+/gr } sort { length $b <=> length $a } @w;
  return qr/(?<![\p{L}\p{N}_-])($alt)(?![\p{L}\p{N}-]|_\p{L})/i;
}
sub keywords { my ($s) = @_; return unless $keywords_re; my %k; $k{ lc $1 } //= $1 while $s =~ /$keywords_re/g; return head(6, sort values %k) }
sub without_quotes { return join "\n", grep { !/^\s*>/ } split /\r?\n/, $_[0] // '' }
sub added_lines { my ($old, $new) = @_; my %o = map { s/^\s+|\s+$//gr => 1 } @$old; return grep { /\S/ && !$o{ s/^\s+|\s+$//gr } } @$new }
sub checkboxes { my ($s) = @_; my $all = () = $s =~ /^\s*[-*]\s*\[[ xX]\]/gm; my $on = () = $s =~ /^\s*[-*]\s*\[[xX]\]/gm; return "$on/$all" }
sub is_named_page { my ($p) = @_; return $names_re && without_quotes(join "\n", @{ $p->{lines} }) =~ $names_re }
sub is_waiting { my ($e) = @_; return !$e->{answered} && ($e->{status} // 'open') eq 'open' && @{ $e->{show} } }    # somebody else wrote last
sub login { my ($u) = @_; return $u && $u->{login} ? $u->{login} : T('(deleted user)') }
sub is_self { my ($u) = @_; return $u && $self{ lc($u->{login} // '') } }
sub is_ignored { my ($u) = @_; return $u && ($ignore{ lc($u->{login} // '') } || ($u->{login} // '') =~ /\[bot\]$/) }
sub short { my ($e) = @_; return "$e->{kind} $e->{number}" if $e->{repo} eq 'gist'; return ($e->{repo} =~ s{.*/}{}r) . " $e->{kind} $e->{number}" }
sub link_md { my ($e) = @_; return '[' . short($e) . "]($e->{url}) " . md($e->{title}) }
sub md { my ($s) = @_; return $s =~ s{(`[^`]+`)|([\\*_\[\]<>|])}{$1 // "\\$2"}ger }
sub clip { my ($s, $n) = @_; return length $s > $n ? substr($s, 0, $n) . '…' : $s }
sub short_url { my ($u) = @_; $u =~ s{^\Q$API\E}{}; return clip($u, 160) }
sub head { my $n = shift; return @_ > $n ? @_[ 0 .. $n - 1 ] : @_ }
sub uniq { my %s; return grep { !$s{$_}++ } @_ }
sub max { return $_[0] > $_[1] ? $_[0] : $_[1] }
sub min { return $_[0] < $_[1] ? $_[0] : $_[1] }
sub iso { return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $_[0]) }
sub epoch { my ($s) = @_; $s =~ /^(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)/ or die "not a date: $s\n"; return timegm($6, $5, $4, $3, $2 - 1, $1) }
sub when_ { my $t = epoch($_[0]); return strftime($now - $t > 180 * 86400 ? '%Y-%m-%d %H:%M' : '%m-%d %H:%M', localtime $t) }
sub uri { my ($s) = @_; $s = encode('UTF-8', $s); $s =~ s/([^A-Za-z0-9_.~-])/sprintf '%%%02X', ord $1/ge; return $s }
sub slurp { my ($f) = @_; open my $fh, '<:raw', $f or die "$f: $!\n"; local $/; return scalar(<$fh>) // '' }
sub spew { my ($f, $s) = @_; open my $fh, '>:raw', $f or die "$f: $!\n"; print $fh $s; close $fh or die "$f: $!\n" }

sub since_arg {
  my ($s) = @_;
  return $now - $s * 86400 if $s =~ /^\d{1,3}$/;
  return POSIX::mktime(0, 0, 0, $3, $2 - 1, $1 - 1900) if $s =~ /^(\d{4})-(\d\d)-(\d\d)$/;
  die T("--since takes a number of days or YYYY-MM-DD\n");
}

# Forget places that are no longer in the configuration, and what has not moved for a long time
sub prune_state {
  my $limit = iso($now - 400 * 86400);
  for my $k (keys %{ $state->{last_ok} }) { delete $state->{last_ok}{$k} unless $visited{$k} or $k =~ /^discussions:/ }
  for my $k (keys %{ $state->{items} }) { delete $state->{items}{$k} if $state->{items}{$k}{updated} lt $limit }
  for my $k (keys %{ $state->{cpan} }) { delete $state->{cpan}{$k} if $state->{cpan}{$k} lt $limit }
}

sub list_places {
  my $p = sub { my ($t, @l) = @_; say "\n$t"; say "  $_" for @l ? @l : T('None') };
  say T('Configuration: %s', $opt{config});
  $p->(T('Issues and PRs anywhere on GitHub that involve (your open PRs and left over branches at every run)'), @{ $gh->{self} // [] });
  $p->(T('Issues and PRs anywhere on GitHub that contain, with or without @'), @{ $gh->{search_names} // [] });
  $p->(T('All issues, PRs and Discussions of these organisations'), map { "https://github.com/$_" } @{ $gh->{orgs} // [] });
  $p->(T('Issues and PRs in the repositories of (unanswered ones at every run)'), map { "https://github.com/$_" } @{ $gh->{users} // [] });
  $p->(T('Issues and PRs of these repositories'), map { ref $_ ? "https://github.com/$_->{repo}" . paren(T('only %s', join ', ', @{ $_->{only} // [] })) : "https://github.com/$_" } @{ $gh->{repos} // [] });
  $p->(T('Comments on these gists'), map { "https://gist.github.com/$_" } @{ $gh->{gists} // [] });
  $p->(T('Pushes to the repositories of these owners'), map { ref $_ ? $_->{owner} . ($_->{detail} // 1 ? '' : paren(T('only that there was one'))) : $_ } @{ $gh->{pushes} // [] });
  my $c = $cfg->{cpan} // {};
  $p->('CPAN', T('distributions beginning with: %s', join ' ', @{ $c->{prefixes} // [] }), T('authors: %s', join ' ', @{ $c->{authors} // [] }),
    T('current release at every run: %s', join ' ', @{ $c->{show_current} // [] }),
    T('the last %s days at every run, with Changes: %s', $c->{pickup_days} // 3, join ' ', @{ $c->{pickup} // [] }));
  $p->(T('Pages'), map { "$_->{url}  " . ($_->{label} // '') } @{ $cfg->{pages} // [] });
}

sub usage {
  my ($exit) = @_;
  print { $exit ? *STDERR : *STDOUT } T(<<'END');
pdl_web_crawler.pl - report what is new about PDL since the last run

  perl pdl_web_crawler.pl              visit all places, write a report to ~/.pdl_web_crawler/reports/
  perl pdl_web_crawler.pl --list       list the places, without using the network
  perl pdl_web_crawler.pl --since 7    this time, show the last 7 days (or since YYYY-MM-DD),
                                       including what was reported before
  perl pdl_web_crawler.pl --dry-run    print the report, and do not count this as a run
  perl pdl_web_crawler.pl --verbose    show every request
  --lang en|ja    language of the messages and the report (default: "language" in the configuration)
  --config FILE   configuration (default: ~/.pdl_web_crawler/config.json)
  --dir DIR       where the state, the reports and the token are (default: ~/.pdl_web_crawler)
END
  exit $exit;
}

# ---------------------------------------------------------------- Japanese

BEGIN {
  %JA = (
    'Cannot read the configuration %s: %s' => '設定ファイル %s を読めません: %s',
    "There is no configuration file %s.\nCopy pdl_web_crawler.example.json there and put your own names in it.\n" =>
      "設定ファイル %s がありません。\npdl_web_crawler.example.json をそこへ写し、自分の名前を書いてください。\n",
    "Replace YOUR-GITHUB-NAME in %s by your own name first.\n" => "先に %s の YOUR-GITHUB-NAME を自分の名前に書き換えてください。\n",
    "Another pdl_web_crawler.pl is running.\n" => "別の pdl_web_crawler.pl が動いています。\n",
    'Report: %s' => '報告書: %s',
    'Discussions were not read, because there is no GitHub token.' => 'GitHub のトークンが無いので、Discussions は見ていません。',
    'GitHub issues and PRs that involve %s' => 'GitHub で %s が関わった issue・PR',
    'GitHub issues and PRs that contain "%s"' => 'GitHub で「%s」と書かれた issue・PR',
    'Issues and PRs of %s' => '%s の issue・PR',
    'Discussions of %s' => '%s の Discussions',
    'Issues and PRs in the repositories of %s' => '%s のリポジトリの issue・PR',
    'Unanswered issues and PRs in the repositories of %s' => '%s のリポジトリの、返事の無い issue・PR',
    'Comments on gist %s' => 'gist %s のコメント',
    'Pushes to the repositories of %s' => '%s のリポジトリへの push',
    'Not read: %s: %s' => '読めません: %s: %s',
    'the search result is incomplete (timeout at GitHub)' => '検索の結果が欠けています(GitHub の時間切れ)',
    'more than 1000 results, the rest cannot be read' => '検索の結果が 1000 件を超えたので、残りを読めません',
    '%s has a comment with more than 100 replies; only the first 100 were read.' => '%s に返信が 100 を超えるコメントがあり、101 番目からは見ていません。',
    'Comments on a gist' => 'gist のコメント',
    'comments: %s' => 'コメント %s',
    'new' => '新規',
    'checkboxes %s → %s' => 'チェックボックス %s → %s',
    'text edited' => '本文の書き換え',
    'reopened' => '再び開いた',
    'closed' => '閉じた',
    'merged' => '取り込まれた',
    'title changed (was: %s)' => '題名の変更(前: %s)',
    'now %s' => '今は「%s」',
    'only your own writing' => '自分の書き込みだけ',
    'only bots' => 'ボットだけ',
    'updated without a comment (commits, labels, ...)' => 'コメント以外の更新(コミット・ラベルなど)',
    'text' => '本文',
    'lines added to the text' => '本文に増えた行',
    'review' => 'レビュー',
    'edited comment' => 'コメントの書き換え',
    'comment on the code' => 'コードへのコメント',
    'comment' => 'コメント',
    'written %s' => '元は %s',
    '%s has more than 1000 CI runs in this time; only the latest were read.' => '%s の CI は、この期間に 1000 回を超えるので、新しいものだけを見ました。',
    '%s is long; only the first %s pages were read.' => '%s は長すぎるので、%s ページ目までしか見ていません。',
    'the address of the next page is not at GitHub' => '続きのページの宛先が GitHub ではありません',
    "GitHub's request limit is reached (until %s)" => 'GitHub の問い合わせの上限に達しました(%s に戻る)',
    "Waiting %s seconds for GitHub's search limit (per minute)" => 'GitHub の検索の上限(1 分ごと)のため %s 秒待ちます',
    "GitHub's answer is not JSON" => 'GitHub の返事が JSON ではありません',
    'the token is not valid or has expired' => 'トークンが無効か、期限切れです',
    'New releases on CPAN' => 'CPAN の新しい版',
    'Current releases on CPAN' => 'CPAN の今の版',
    'Latest releases by %s' => '%s の最近の版',
    'The releases by %s were not compared with GitHub, because there is no GitHub token.' => 'GitHub のトークンが無いので、%s の版は GitHub と比べていません。',
    "the form of MetaCPAN's answer has changed" => 'MetaCPAN の返事の形が変わっています',
    'Page %s' => 'ページ %s',
    'The page is gone (404).' => '前回はあったページが無くなった(404)',
    'no text found (the page has changed, or it shows a browser check)' => '本文を読み取れません(ページの作りが変わったか、ブラウザの確認画面です)',
    'the page had %s lines the last time and has only %s now' => '前回は %s 行あったページが %s 行しかありません',
    '"%s" was read for the first time; changes are shown from the next run on.' => '「%s」は初めて読んだので、今の中身を基準として記録しました(変化は次の回から)。',
    '**The page exists now; it did not the last time.**' => '**前回まで無かったページができた**',
    'lines added: %s' => '%s 行増えた',
    'News about PDL' => 'PDL まわりの巡回',
    'From %s on (--since)' => '範囲: %s から(--since の指定)',
    'Last run: %s' => '前回: %s',
    'First run: the last %s days' => '初回: %s 日前からの分',
    'Times are those of this machine. The quoted text is an excerpt, not a summary.' => '時刻は、この機械の時刻。要点は本文からの抜き書き(要約ではない)。',
    'Not read' => '読めなかった所',
    'These are read from the same point again the next time.' => '次の回に、同じ所から読み直します。',
    'Your name is mentioned' => '自分の名前が出ている',
    'News where you take part' => '自分が関わっている所の動き',
    'News with one of your keywords' => '関心のある言葉を含む動き',
    'Other news' => 'ほかの動き',
    'other news' => 'ほか',
    'None' => 'なし',
    'Open PRs by %s' => '%s が出して、まだ開いている PR',
    'only the first 100 of %s are listed' => '%s 件のうち、はじめの 100 件だけ載せました',
    'Your open PRs' => '自分が出して、まだ開いている PR',
    'perhaps your turn: %s' => '自分の番かもしれないもの %s',
    'Branches left over from PRs by %s' => '%s の PR の、消し忘れたブランチ',
    'Branches left over from closed PRs were not looked for, because there is no GitHub token.' => 'GitHub のトークンが無いので、消し忘れたブランチは調べていません。',
    'Of %s PRs by %s only the latest %s were looked at for left over branches.' => '消し忘れたブランチは、PR %s 件(%s)のうち、新しいほうの %s 件だけを調べました。',
    'Branches you can delete' => '消し忘れたブランチ',
    'Merged PRs by %s and CPAN' => '%s の取り込まれた PR と、CPAN',
    'Merged, not on CPAN yet' => '取り込み済みで、CPAN にはまだ出ていない PR',
    'now on CPAN: %s' => 'CPAN に出たもの %s',
    'is now on CPAN, in %s' => 'CPAN に出た: %s に入っている',
    'not in the latest release, %s' => '今の版 %s には入っていない',
    'unknown whether it is in %s, because that version has no tag at GitHub' => '%s に入っているかは分からない(GitHub に、その版のタグが無い)',
    'Use "Delete branch" at the end of the page of the PR, or the command.' => 'PR のページの下の「Delete branch」を押すか、コマンドで消します。',
    'closed without a merge; delete it if it is no longer needed' => '取り込まれずに閉じた。用が済んでいれば消す',
    'check first: the branch has changed since the PR' => '先に確かめる: PR の後にブランチが変わっている',
    'difference' => '差分',
    'draft' => '下書き',
    'conflicts with the branch it is for' => '相手のブランチと衝突している',
    'last answer: %s' => '最後の返事 %s',
    'no answer yet' => '返事なし',
    'approved by %s' => '%s が承認',
    'changes requested by %s' => '%s が直しを依頼',
    'CI waits for the approval of a maintainer' => 'CI は相手の許可待ち',
    'CI has not ended' => 'CI は実行中',
    'no CI run' => 'CI なし',
    'CI passed' => 'CI 成功',
    'CI did not pass' => 'CI は成功していない(取り消しなど)',
    'details could not be read' => '詳しい状態は読めず',
    'opened %s' => '%s に提出',
    'CI failures before a later run:' => 'CI の途中の失敗:',
    'passed since' => 'その後、成功',
    'Not answered yet in your repositories' => '自分のリポジトリで、まだ返事の無いもの',
    'Changed pages' => 'ページの変化',
    'your name' => '名前あり',
    'more lines: %s' => 'ほかに %s 行',
    'new releases: %s' => '新しい版 %s',
    'Current:' => '今の版:',
    '%s is not on CPAN' => '%s は CPAN に無い',
    'since %s: %s' => '%s から %s 個',
    'not reported before: %s' => '前の報告に無いもの %s',
    'CPAN releases by %s' => 'CPAN の %s:',
    'Not in the Changes file on the default branch at GitHub:' => 'GitHub の既定のブランチの Changes には、まだ無い版:',
    'Could not be compared with GitHub:' => 'GitHub と比べられなかった版:',
    'Nothing in Changes about this version:' => 'Changes に中身の無い版:',
    'From Changes:' => 'Changes からの抜き書き:',
    'all %s' => '%s 個すべて',
    'more items: %s' => 'ほかに %s 項目',
    'Small updates' => '細かい更新',
    'small updates' => '細かい更新',
    'Perhaps waiting for your answer' => '自分の返事を待っているかもしれないもの',
    'Open items where somebody else wrote last. Answers given elsewhere, such as on IRC, are not known here.' =>
      '開いていて、相手の書き込みが最後のものだけです。IRC などで答えたかは分からないので、返事が要らないものは捨ててください。',
    'Who' => '相手',
    'What' => '中身',
    'State' => '状態',
    'Next step' => '次にすること',
    'Where' => '詳細',
    'Notes' => '覚え書き',
    'Pushes' => 'push',
    'repositories: %s' => '%s リポジトリ',
    'new repository' => '新しいリポジトリ',
    'Tags:' => 'タグ:',
    'CI failed:' => 'CI の失敗:',
    'more commits: %s' => 'ほかに %s コミット',
    'no new commit on the default branch' => '既定のブランチに新しいコミットは無い',
    'Pushes without a new commit on the default branch (a tag or another branch), %s:' => '既定のブランチに新しいコミットの無い push(タグか別のブランチ、%s):',
    'Pushed to, not looked at further, %s:' => 'push があったことだけ分かっている所(%s):',
    'and on pages: %s' => 'ページ %s',
    'new CPAN releases' => 'CPAN の新しい版',
    'repositories pushed to' => 'push のあったリポジトリ',
    'and no Discussions, because there is no token' => 'ほかに、トークンが無いので Discussions は見ていない',
    'requests' => '通信',
    'Opened by' => '立てた人:',
    'You answered at %s' => '自分は %s に返信済み',
    'No answer from you after this' => 'このあとの自分の返信は無い',
    'Keywords:' => '関心語:',
    'older ones left out: %s' => '古いほうの %s 件は省いた',
    '(no text)' => '(本文なし)',
    '[code, %s lines]' => '〔コード %s 行〕',
    '[image]' => '〔画像〕',
    'curl does not start' => 'curl を起動できません',
    '(deleted user)' => '(消えた利用者)',
    "--since takes a number of days or YYYY-MM-DD\n" => "--since は日数か YYYY-MM-DD で書いてください\n",
    'Configuration: %s' => '設定: %s',
    'Issues and PRs anywhere on GitHub that involve (your open PRs and left over branches at every run)' => '自分が関わった issue・PR(GitHub 全体)(自分の開いている PR と、消し忘れたブランチは毎回)',
    'Issues and PRs anywhere on GitHub that contain, with or without @' => '名前が書かれた issue・PR(GitHub 全体、@ の有無を問わない)',
    'All issues, PRs and Discussions of these organisations' => '組織の issue・PR・Discussions の全部',
    'Issues and PRs in the repositories of (unanswered ones at every run)' => 'リポジトリの持ち主ごとの issue・PR(返事の無いものは毎回出す)',
    'Issues and PRs of these repositories' => 'リポジトリ単位の issue・PR',
    'only %s' => '%s 番だけ',
    'Comments on these gists' => 'gist のコメント',
    'Pushes to the repositories of these owners' => 'push',
    'only that there was one' => 'push があったことだけ',
    'distributions beginning with: %s' => '名前の始まり: %s',
    'authors: %s' => '作者: %s',
    'current release at every run: %s' => '毎回いまの版を出す: %s',
    'the last %s days at every run, with Changes: %s' => '最近 %s 日分を、Changes の中身と一緒に毎回出す: %s',
    'Pages' => 'ページ',
    <<'EN' => <<'JA',
pdl_web_crawler.pl - report what is new about PDL since the last run

  perl pdl_web_crawler.pl              visit all places, write a report to ~/.pdl_web_crawler/reports/
  perl pdl_web_crawler.pl --list       list the places, without using the network
  perl pdl_web_crawler.pl --since 7    this time, show the last 7 days (or since YYYY-MM-DD),
                                       including what was reported before
  perl pdl_web_crawler.pl --dry-run    print the report, and do not count this as a run
  perl pdl_web_crawler.pl --verbose    show every request
  --lang en|ja    language of the messages and the report (default: "language" in the configuration)
  --config FILE   configuration (default: ~/.pdl_web_crawler/config.json)
  --dir DIR       where the state, the reports and the token are (default: ~/.pdl_web_crawler)
EN
pdl_web_crawler.pl - PDL まわりの決まった所を巡回し、前回から変わった分だけを報告する

  perl pdl_web_crawler.pl              巡回して ~/.pdl_web_crawler/reports/ に報告書を書く
  perl pdl_web_crawler.pl --list       巡回先を並べるだけ(通信しない)
  perl pdl_web_crawler.pl --since 7    今回だけ、7 日前(または YYYY-MM-DD)からの分を見る。前に出した物も出す
  perl pdl_web_crawler.pl --dry-run    報告書を画面に出すだけ。「前回」の記録は進めない
  perl pdl_web_crawler.pl --verbose    通信を 1 つずつ表示する
  --lang en|ja    表示と報告書の言葉(既定は設定ファイルの "language")
  --config FILE   設定ファイル(既定は ~/.pdl_web_crawler/config.json)
  --dir DIR       記録・報告書・トークンの置き場(既定は ~/.pdl_web_crawler)
JA
  );
}
