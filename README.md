# PDL_WebCrawler

`pdl_web_crawler.pl` visits a list of places about [PDL](https://pdl.perl.org) and writes a Markdown report of what is new since the last run:

- GitHub issues and pull requests, with their comments, reviews, edited texts and checkboxes
- GitHub Discussions, down to the replies
- your own open pull requests, wherever they are: answers, reviews, conflicts and CI
- branches in your own repositories and forks that are left over from merged or closed pull requests
- your merged pull requests that are not on CPAN yet
- pushes: commits, tags and failed CI runs
- new releases on CPAN, and all that chosen authors released lately, with what `Changes` says
- new lines on ordinary web pages, such as a mailing list archive

It also finds your name where it is written without an `@`, for which GitHub sends no notification.

The report begins with what mentions you, then what you take part in, then your keywords, then the rest. It says whether you have answered since, and ends with a table of the open items where somebody else wrote last. The quoted text is an excerpt, not a summary: requests ("please", "could you") and paragraphs with your name are kept first.

Your open pull requests are listed at every run until they are merged or closed, also when nothing has happened. Those that may be waiting for you come first: CI failed, there is a conflict, or somebody else wrote last.

Left over branches are listed at every run too, until they are deleted, with the page of the pull request and the command that deletes the branch. The script deletes nothing itself. Those whose pull request was merged come first, then those closed without a merge, then those that have changed since and need a check. A branch is not listed if it is the default branch, if another open pull request of yours comes from it, or if it never had a pull request.

Your merged pull requests in the repositories of others are listed until their commit is in the latest release on CPAN. That it is there is told once. The distribution is found by the repository in its metadata, and the commit is looked for in the tag of the version, `1.2`, `v1.2` or `Name-1.2`. Without such a tag the report says that it is unknown. Repositories that no distribution on CPAN names are left out.

Of the CI of a repository, the latest run that has ended is what counts. Failures before it are given as links under the name of the workflow, with a note if it has passed since. A push whose CI had not ended is looked at again the next time.

Authors named in `"pickup"` get a part of their own under CPAN: everything they released in the last 3 days (`"pickup_days"`), also if it was reported before, and the items of `Changes` for these versions. An item that several releases have in the same words is given once. A version that the `Changes` file on the default branch at GitHub does not have is marked; it may only not be pushed or merged yet.

A place that could not be read is named at the top of the report, and is read again from the same point the next time.

## Use

Needs perl 5.26 or later with its core modules, and `curl`.

```sh
mkdir -p ~/.pdl_web_crawler
cp pdl_web_crawler.example.json ~/.pdl_web_crawler/config.json    # then replace YOUR-GITHUB-NAME in it
perl pdl_web_crawler.pl --list         # the places it will visit
perl pdl_web_crawler.pl                # visit them and write a report
```

| Option | Meaning |
|---|---|
| `--since 7` | show the last 7 days, or since a date such as `2026-12-20`, including what was reported before |
| `--dry-run` | print the report, and do not count this as a run |
| `--list` | list the places, without using the network |
| `--lang ja` | messages and report in Japanese; `"language": "ja"` in the configuration does the same |
| `--verbose` | show every request |

The first run goes back 3 days. A web page is only recorded at the first run, and its changes are shown from the second run on.

## GitHub token

Without a token, GitHub answers 60 requests per hour, Discussions cannot be read, left over branches and merged pull requests not on CPAN are not looked for, releases are not compared with GitHub, and pushes and your open pull requests are only named. With one, a run over the 100 or so repositories of [PDLPorters](https://github.com/PDLPorters) took about 210 requests. The first run also asks once for each of your closed pull requests.

A [fine-grained token](https://github.com/settings/personal-access-tokens/new) with access to "Public repositories" and no further permission is enough. The script reads it from the environment variable `GITHUB_TOKEN`, or from `~/.pdl_web_crawler/token`:

```sh
(umask 077; cat > ~/.pdl_web_crawler/token)    # paste the token, then Enter and Ctrl-D
```

## Files

Everything personal is outside this repository, in `~/.pdl_web_crawler/`: `config.json`, `token`, `state.json` (what was seen) and `reports/`.

## Limits

- IRC is not read.
- GitHub is found through its search, which the script asks for one day more than needed, because new items can appear there late.
- Only CI by GitHub Actions is seen.
- Of a comment in Discussions, the first 100 replies are read.
- Web pages are compared line by line as text. Pages that need JavaScript or a login are not read.

## Tests

```sh
prove t/
```

The tests do not use the network. `t/fake_curl.pl` takes the place of `curl` and answers from prepared data.

## License

The same terms as Perl itself; see [LICENSE](LICENSE). How AI was used is in [AI_POLICY.md](AI_POLICY.md).
