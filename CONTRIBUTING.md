# Contributing

Thanks for your interest in improving `brew-cooldown`. The bar for a change is
"does this make a delayed upgrade safer, more explainable, or possible for more
packages without weakening what the policy promises". Bug fixes, sharper
diagnostics, support for another cask artifact type with execution evidence,
and clearer docs are all welcome.

## Before a large change

Open an issue describing the problem first. The installer guards, the journal
and the advisory assessment carry the safety invariants, and the
[system design](docs/design.md) records decisions that are easy to undo by
accident: no private release catalog, no durable state beyond the observation
ledger and the unfinished journal, and no fallback to a latest-only upgrade. A
short discussion up front saves rework.

## Running the checks

```sh
script/unit-tests
```

CI runs it on every pull request on Apple Silicon macOS with Homebrew pinned to
the qualified commit, beside the shared
[ci-baseline](https://github.com/curlewlabs-com/ci-baseline) checks: shellcheck
and shfmt on the scripts, RuboCop on the Ruby, prettier on the Markdown, YAML
and JSON, and the workflow lints. `script/unit-tests` parses every Ruby
source and runs `test/unit` through Homebrew's own Ruby, so locally it needs
only a Homebrew installation. The runtime decision test also uses the
`/usr/bin/ruby` macOS ships. The unit tests
use fixed timestamps and recorded upstream responses; they install nothing and
make no network requests.

A few probes under `test/integration` leave installed packages alone and are
safe on a workstation: `advisories.rb`, `registry.rb` and
`current_formulae.rb` query the live upstream sources,
`installed_inventory.rb` reads the installed packages,
`command_help.rb` checks help dispatch, `self_managed_casks.rb` plans and
explains already installed self-updating casks, and `command_recovery.rb` drives
`recover` against a temporary state directory. Run one with
`HOMEBREW_DEVELOPER=1 brew ruby -- test/integration/registry.rb`.

Every other integration test installs, upgrades, pins or interrupts real
packages. They refuse to start without `HOMEBREW_COOLDOWN_DISPOSABLE=1`, and
that variable belongs only in an expendable Apple Silicon macOS VM. The
[installer experiment](docs/installer-proof.md),
[boundary experiments](docs/installer-boundaries.md),
[execution and recovery](docs/execution-recovery.md) and
[cask execution](docs/cask-execution.md) describe each fixture and the order to
run them in, and `script/qualify` runs them in those orders, one track per VM.
The [Qualify workflow](.github/workflows/qualify.yml) gives each track its own
GitHub-hosted macOS job, which is such a VM: GitHub discards it when the job
ends. Never set that variable on a machine you care about.

## Conventions

- **Tests ship with the change.** A bug fix or feature includes its test in the
  same pull request.
- **Use real Homebrew, not a model of it.** Version ordering, advisory ranges,
  Brewfile evaluation and installation go through Homebrew's own code. A mocked
  installer only proves that the mock agrees with itself, so installation
  claims need VM evidence. Recorded upstream responses are fine as fixtures;
  say where and when they were retrieved.
- **Time is an input.** Policy code never reads the clock. Tests pass fixed UTC
  instants and cover a local date that differs from the UTC date.
- **Keep Homebrew internals in the adapter.** The policy and the planner take
  plain records. Homebrew does not promise stable internal APIs, so every use
  of one is a place the next Homebrew release can break.
- **Fail closed and say why.** Missing evidence is reported as missing, never
  treated as old, safe or empty. Errors name the operation and the package.
- **Comments explain _why_, not _what_.** Most of the non-obvious code here is
  non-obvious because of a Homebrew behavior that was observed. Keep that
  reason with the code.
- **Keep tracked text ASCII.** Use plain hyphens, `->`, and words instead of
  Unicode punctuation or decorative symbols.

## Supporting a newer Homebrew

`upgrade` runs only on the Homebrew commit the installer adapter was qualified
against. Supporting a newer commit means moving `QUALIFIED_HOMEBREW_COMMIT` in
`lib/brew_cooldown/qualified_homebrew.rb` in a pull request. That pull request
runs the Qualify workflow, which reruns every VM experiment on the new commit.
Its passing `qualified` check is the evidence, so merge only after it. A version
range is never a substitute for that run.

The [Homebrew release workflow](.github/workflows/homebrew-release.yml) opens
that pull request itself when Homebrew tags a release, and merges it on its
first run after `qualified` passes and GitHub reports the pull request ready to
merge, its required CI and CodeQL checks passed, and releases it as Releasing
below describes: it runs every 15 minutes. A
[github-cron-trigger](https://github.com/curlewlabs-com/github-cron-trigger)
clock delivers that schedule on time, and GitHub's own schedule still runs it,
later, when the clock is down. The workflow merges only a branch that still
moves nothing but the constant, to the tag's commit. A draft, or any other
change pushed to the branch, such as the adapter fix a failing track needs,
leaves the merge to a person. If `main` has moved since the branch was
qualified, the qualification still stands when `main`'s changes touch only
files no Qualify run reads, which
[`script/qualification-reads`](script/qualification-reads) defines; otherwise
the workflow closes the pull request and proposes the release again from
`main`. When an attempt of the pull request's Qualify run, or, once `qualified`
has passed, of its CI run, fails only because GitHub cancelled jobs it never
found a runner for, as it does when its
macOS capacity runs short, the workflow reruns that attempt's failed jobs, a
bounded number of times; a job that ran and failed leaves the pull request to a
person ([`script/lost-runners`](script/lost-runners)). Its log says when it
requested a rerun, when one is running, and when one was requested but has not
started.

The workflow opens that pull request with a fine-grained personal access token
in the `HOMEBREW_RELEASE_PR_TOKEN` secret; the workflow says why its own token
cannot. Limit the token to this repository
and grant only Pull requests: Read and write; GitHub adds read-only metadata
access itself. It cannot push or merge, and the workflow's own token does both.
Without the secret, or once the token expires, the workflow fails instead of
opening a proposal.

To rerun one track elsewhere, prepare a VM as `script/qualify` describes and run
`HOMEBREW_COOLDOWN_DISPOSABLE=1 script/qualify TRACK`; `--list` names the
tracks.

## Submitting

Keep each pull request focused on one change, make sure the checks pass, and
describe the _why_ in the pull request body. CI must be green before merge.

## Releasing

A patch or minor release needs no approval: whoever cuts it follows the steps
below in order, on a `main` commit whose required checks have passed. A major
version, a 1.0, or a minor before 1.0 that changes an interface consumers use
needs the maintainer's explicit approval before its tag is pushed.

A release is a fixed `vMAJOR.MINOR.PATCH` tag and the GitHub Release published
on it. There is no floating tag and no packaged artifact: `brew-cooldown` runs
from a checkout, and a release names a tested commit to check out. The
fixed-version-tag ruleset and release immutability keep both from moving once
published.

Release when `main` changes what runs, `bin/` or `lib/`, since the last tag. A
newly qualified Homebrew commit is such a change and always earns one, because
each release states the Homebrew commit `upgrade` accepts. A fix is a patch
release. New behavior, or a changed command, option or configuration key, is a
minor release until 1.0.

The Homebrew release workflow cuts a qualification's release itself, in the pass
that merges the proposal or a later one, when `main`'s head is that merge and
the move of `QUALIFIED_HOMEBREW_COMMIT` is the only change under `bin/` or
`lib/` since the newest tag
([`script/release-qualified-homebrew`](script/release-qualified-homebrew)). It
takes the next patch version and releases the merge. When the merge has the
proposal head's tree, and `main` held nothing the head lacked, the notes below
come from the proposal's CI, CodeQL and Qualify runs, which tested the released
tree. When the workflow's own merge brought in changes `main` had gained under
the proposal, in files no Qualify run reads
([`script/qualification-reads`](script/qualification-reads)), the proposal's
Qualify run still stands for it, and the workflow releases once CI passes on the
merge itself and CodeQL's analysis run on it succeeds, the evidence a release
cut by hand rests on: it dispatches CI there, which its own push does not start,
and reruns the failed jobs of that run when GitHub never gave them a runner, the
same bounded rerun a proposal's runs get. Just before it publishes such a
release, it reads the runs on the merge and then `main` again, and releases only
if neither changed; the check that the tag is free comes last. The notes name
the runs on each commit and the files the two trees differ in. Every other
release takes the steps below by hand: a qualification beside a change in what
runs, one whose merge brought in changes a Qualify run reads, one a person
merged over changes `main` had gained, one whose CI run on the merge failed in
any other way or whose CodeQL analysis run there failed, one where its last read
of `main` before the release found a push after the merge, and any minor or
major release. A tag pushed without its release is left to whoever pushed it.

1. Pick a `main` commit whose CI and CodeQL runs passed, and the Qualify run
   that passed on that tree, or on a tree that differs from it only in files no
   Qualify run reads. Compare the two trees directly, with every renamed file
   under both its names, and the check prints nothing:

   ```sh
   git diff --name-only --no-renames <tested commit> <commit> | script/qualification-reads
   ```

2. Tag it and push the tag:

   ```sh
   git tag v0.3.1 <commit>
   git push origin v0.3.1
   ```

3. Publish the release with notes in the existing releases' sections:
   Highlights, Compatibility and boundaries (naming the qualified Homebrew
   commit and version), and Verification (the released commit and the runs
   from step 1), ending with the compare link to the previous tag.

   ```sh
   gh release create v0.3.1 --verify-tag --notes-file notes.md \
     --title "v0.3.1 - <summary>"
   ```

## License

By submitting a contribution for inclusion in this project, you agree that it
is licensed under the MIT and Apache-2.0 licenses, as the README's License
section describes, without any additional terms or conditions.
