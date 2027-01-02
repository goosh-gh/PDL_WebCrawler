#!/usr/bin/env perl
# fake_curl.pl - takes the place of curl in the tests.  Answers from the JSON file named by
# FAKE_CURL_DB, and notes every request in FAKE_CURL_LOG.
use strict;
use warnings;
use JSON::PP;

my (%o, $url);
while (@ARGV) {
  my $a = shift;
  if ($a =~ /^(?:-A|-H|-D|-o|-w|--data-binary|--max-redirs|--connect-timeout|--max-time|--proto)$/) { $o{$a} = shift }
  elsif ($a !~ /^-/) { $url = $a }
}
sub slurp { open my $fh, '<:raw', $_[0] or die "$_[0]: $!"; local $/; <$fh> }
my $db = decode_json(slurp($ENV{FAKE_CURL_DB}));
my $sent = slurp($o{'-H'} =~ s/^\@//r);
my $post = $o{'--data-binary'} ? slurp($o{'--data-binary'} =~ s/^\@//r) : '';
(my $plain = $url) =~ s/%([0-9A-F]{2})/chr hex $1/ge;
open my $log, '>>', $ENV{FAKE_CURL_LOG} or die $!;
print $log "$plain token=", ($sent =~ /Authorization: Bearer (\S+)/ ? $1 : ''), "\n";

my ($path, $query) = split /\?/, $plain, 2;
my %q = map { split /=/, $_, 2 } split /&/, $query // '';
my ($status, $data, @extra) = (200);
if (my $f = $db->{fail}{$path}) { $status = $f->{status}; $data = { message => $f->{message} }; @extra = @{ $f->{headers} // [] } }
elsif ($path =~ m{/search/issues$}) {
  my $pr = $plain =~ /is:pull-request/ ? 1 : 0;
  my ($from) = $plain =~ /updated:>=([-\d]+T[:\d]+Z)/;
  my ($scope) = $plain =~ /&q=("[^"]*"|\S+)/;
  my @i = grep { ($_->{pull_request} ? 1 : 0) == $pr } @{ $db->{items} };
  @i = grep { $_->{updated_at} ge $from } @i if $from;
  @i = grep { !$_->{comments} } @i if $plain =~ /comments:0/;
  @i = grep { my $i = $_; $scope =~ /^(?:org|user):(.*)/ ? $i->{repository_url} =~ m{/repos/\Q$1\E/}i
      : $scope =~ /^author:(.*)/ ? $i->{user}{login} eq $1 && ($plain !~ /is:open/ || $i->{state} eq 'open')
      : $scope =~ /^involves:(.*)/ ? grep { $_ eq $1 } @{ $i->{x_involves} // [] } : 0 } @i;
  $data = { total_count => scalar @i, incomplete_results => JSON::PP::false, items => \@i };
}
elsif ($path =~ m{/graphql$}) {
  my $r = decode_json($post);
  my %page = (pageInfo => { hasNextPage => JSON::PP::false, endCursor => undef });
  $data = $r->{query} =~ /search\(/ ? { data => { search => { %page, nodes => $db->{discussions} } } }
    : { data => { node => { comments => { %page, nodes => $db->{discussion_comments}{ $r->{variables}{id} } } } } };
}
elsif ($path =~ m{/release/_search$}) {
  my ($range, $filter) = @{ decode_json($post)->{query}{bool}{filter} };
  if ($range->{term}) {    # the latest releases by repository
    my %url = map { $_ => 1 } @{ $filter->{bool}{should}[0]{terms}{'resources.repository.url'} };
    print {$log} "latest\n";
    $range = { range => { date => { gte => '' } } };
    $db->{cpan} = [ grep { $url{ $_->{resources}{repository}{url} // '' } } @{ $db->{latest} // [] } ];
  }
  my %author = map { $_ => 1 } @{ ($filter->{terms} // {})->{author} // [] };
  $data = { hits => { hits => [ map { +{ _source => $_ } } grep { (!%author || $author{ $_->{author} }) && $_->{date} ge $range->{range}{date}{gte} } @{ $db->{cpan} } ] } };
}
elsif ($path =~ m{/changes/by_releases$}) {
  $data = { changes => [ map { my ($author, $name) = split m{/}; my $t = $db->{changes}{$_};
    defined $t ? { author => $author, release => $name, changes_text => $t, changes_file => 'Changes' } : () } $query =~ /release=([^&]+)/g ] };
}
elsif ($q{head_sha}) { $data = { workflow_runs => $db->{runs}{ $q{head_sha} } // [] } }
elsif (exists $db->{paths}{$path}) {
  $data = $db->{paths}{$path};
  if (ref $data eq 'HASH' and my $all = $data->{workflow_runs}) {
    my ($n, $page) = ($db->{runs_per_page} // 100, $q{page} // 1);
    $data = { total_count => scalar @$all, workflow_runs => [ grep { defined } @$all[ $n * ($page - 1) .. $n * $page - 1 ] ] };
  }
  if (ref $data eq 'ARRAY') {
    $data = [ grep { !$q{since} || !$_->{updated_at} || $_->{updated_at} ge $q{since} } @$data ];
    if (my $n = $db->{page_size}) {
      my $page = $q{page} // 1;
      push @extra, qq(Link: <$path?page=@{[$page + 1]}>; rel="next", <$path?page=9>; rel="last") if @$data > $n * $page;
      $data = [ grep { defined } @$data[ $n * ($page - 1) .. $n * $page - 1 ] ];
    }
  }
}
else { ($status, $data) = (404, { message => 'Not Found' }) }
if (!ref $data) { push @extra, 'Content-Type: text/html; charset=utf-8' }
open my $h, '>:raw', $o{'-D'} or die $!;
print $h join("\r\n", 'HTTP/1.1 200 Connection established', '', "HTTP/2 $status", @extra, '', '');
open my $b, '>:raw', $o{'-o'} or die $!;
print $b ref $data ? JSON::PP->new->utf8->encode($data) : do { my $t = $data; utf8::encode($t); $t };
print $status;
