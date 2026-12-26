# Command planning

Commands use the configuration and exit-status contract in
[system design](design.md#command-contract). Configuration is strict JSON;
unknown keys and ambiguous package identities are errors. Command-line scope
overrides configured scope. Relative paths are resolved against the directory
that supplied them, so a scheduled invocation does not reinterpret a configured
Brewfile relative to its working directory.

Homebrew's own Brewfile evaluator supplies entries and conditional behavior.
It evaluates trusted Ruby configuration but does not invoke Bundle's installer
or entry installation hooks. Missing roots remain missing. Installed receipts
resolve tap identity before an unqualified name is assumed to be core.

Inventory uses actual active links and installed receipts. Old retained kegs
are available for manual recovery, not alternative active baselines. Conflicting
links and missing receipts become explicit assessment errors with recovery
commands. Formula and cask receipts supply reverse-dependency constraints,
including consumers outside the selected scope. Current API recipes cannot
rewrite those installed requirements.

Brewfile scope includes the installed runtime dependency closure. These
dependencies are upgrade targets even if their requesting root is unchanged or
pinned; each keeps its own pin, cooldown and security assessment. Scope output
identifies the consumers that brought an added package into scope. Traversal
follows installed dependencies, not reverse consumers or build-only recipes.

Cask dependency receipts record packages present at installation. Those edges
require an active package; they do not claim bottle build-time ABI evidence.
Formula consumers continue to constrain the same dependency through their
recorded bottle requirements. Native cask pins are included in both scope
decisions and inventory fingerprints.

Official casks declaring `auto_updates` in their installed recipe or fresh
Homebrew metadata are `self_managed`. This declaration includes user-triggered
vendor updates; it does not establish whether automatic updates are enabled.
Their independent update paths can bypass cooldowns and leave Homebrew's version
record stale,
so they remain visible in scope but receive no historical candidate discovery
or automatic upgrade. Reported versions are Homebrew-recorded versions, not
claims about the live application. A self-managed entry alone does not make
the assessment incomplete. Missing or malformed metadata, unreadable inventory
and other assessment failures remain errors.

Unsupported cask security coverage remains explicit; a recorded version does
not establish the live application's security state.

Recorded runtime dependencies still participate in normal managed planning,
and the retained cask remains a consumer constraint. Native pins keep their
existing precedence and do not control vendor updates. Pre-install
revalidation refuses a managed cask if fresh metadata now declares self-update
capability. No persistent updater setting is changed or inferred. See
Homebrew's [self-updating app behavior](https://docs.brew.sh/FAQ#how-does-brew-upgrade-handle-apps-that-update-themselves).

Homebrew's installed receipt does not reliably retain the bottle rebuild
identity. An embedded recipe's default rebuild value cannot establish which
bottle was poured: the recipe can have no bottle block, or carry older bottle
metadata. Inventory therefore represents the installed rebuild as unknown.
Rebuild-only candidates receive an explicit identity diagnostic with inspection
and forward-repair commands. A prefix installed from Homebrew's API carries that
condition on many packages at once, whose entries differ only in the package
name, so the terminal report names them together in a single note and leaves
the commands to `explain PACKAGE`; the JSON diagnostics stay one per package.
An already installed version and revision do not fail the run solely because
its bottle rebuild is unknown. This follows native Homebrew's version-based
upgrade boundary, without claiming identical installed artifact bytes. A known
installed vulnerability with a fix the plan does not select still fails
assessment, as does one whose candidates were not all checked against it. When
every candidate remains affected, or none exists, the result carries a warning
naming the advisories instead, and the run's status does not change.
Retaining a dependency at its recorded package version and revision follows
Homebrew's installed-dependency contract, which does not require a bottle
rebuild. This does not establish exact installed artifact identity. Any other
dependency build needs exact build evidence or a matching compatibility
identifier, and that identifier covers only builds at or after the recorded
package version and revision.

Installed identity relies exclusively on Homebrew's receipts and installed
recipes. The tool does not save a supplemental installation receipt, including
for its own upgrades. Version and revision advances remain available when
eligible; rebuild-only uncertainty is reported without blocking independent
work. The earlier
fixed-artifact installer experiments establish their tested installation and
runtime behavior, not a general way to infer an installed bottle's rebuild.

Candidate preparation checks official provenance before loading embedded Ruby.
The planner receives native build identity, dependency requirements and
candidate-specific age and security decisions. Its graph exists only for the
invocation; cache data stays with Homebrew. Human and JSON output are views of
the same result. Homebrew diagnostics go to stderr so JSON remains parseable.
Preparing a candidate can download its bottle to verify provenance and read
the embedded recipe. Formula withdrawals are checked against fresh current
metadata before historical recipes are evaluated.

`upgrade` first confirms that Homebrew is the
[qualified runtime](scheduled-adoption.md#homebrew-runtime-changes), then
computes a fresh plan, revalidates selected artifact and security evidence, and
executes independently resolved formula and cask components.
`--security-only` selects components containing an evidenced
installed-vulnerability fix; dependencies still need normal eligibility. Casks
use the native adapter described in [cask execution](cask-execution.md).
[Trusted tap formulae](trusted-taps.md) use exact historical release archives;
untrusted taps and unsupported release installers remain explicit errors.
Native pins retain unsupported packages without requiring historical discovery.
The result includes
proposed selections and actual execution outcomes separately.

Run the current read-only command from a checkout:

```sh
./bin/brew-cooldown plan --brewfile /path/to/Brewfile --json
```

Apply eligible upgrades with `./bin/brew-cooldown upgrade --brewfile
/path/to/Brewfile`. Inspect unfinished work with `./bin/brew-cooldown recover`.
These commands do not run Brewfile installation hooks or install missing roots.

`explain PACKAGE` runs the same scope assessment and focuses its human output on
the requested package's installed version, candidate decisions, eligibility
times, security coverage and dependency component. It accepts the same explicit
scope options as `plan`, or uses configured scope. It does not add the named
package to scope. The query matches declared roots and their installed runtime
dependencies. An outside-scope name is reported without widening the plan;
an ambiguous name requires a canonical `formula:TAP/NAME` or `cask:TAP/NAME`.
Qualified tap names and declared Brewfile aliases also identify scoped packages.

Explanations retain assessment errors from the whole scope, since a focused
view must not turn a failed plan into success. JSON includes the full plan plus
an `explanation` object with the matched identity and native installed baseline.
Cask explanations label that version as Homebrew-recorded, including for pins.
No separate explanation cache or saved plan is maintained.

Discovery first reads fresh current formula metadata for the whole scope in one
batched request. It establishes Homebrew's version scheme and its currently
published build. A package whose installed version and revision equal that
build skips the registry entirely: every newer tag would exceed the current
build and be rejected as a possible rollback, so none can advance it. Such a
package costs no registry request at all, which keeps an up-to-date scope to a
single metadata read. If Homebrew's current bottle is a rebuild of the installed
version, the unknown-rebuild diagnostic is reported from that metadata.

For a package that is behind, the registry supplies its history. When the
current scheme matches the installed scheme, native version ordering excludes
old tags before downloading their bottles. A scheme change requires inspecting
old-looking versions too, until the walk prepares a build whose verified recipe
still has at most the installed scheme. Homebrew's audit forbids lowering a
formula's scheme, so bottles published before that build's platform manifest
are ordered by version alone, as without a scheme change. Their versions below
the installation are not downloaded, including bottles that predate Homebrew's
attestations and would fail verification. A calendar-only date counts as
earlier only when the date ended before that instant in every timezone. Without
such a build, every tag is still prepared and its failures still fail the
assessment. Registry references disambiguate
upstream version suffixes from bottle rebuild suffixes. Every selected candidate
still gets its actual version scheme from the verified embedded recipe.

Preparing a candidate downloads and attests its bottle, the costliest step of a
run, and most candidates are still cooling down. A candidate's clock comes from
its platform manifest's publication time, not from that verification, so when
the manifest shows a release still cooling down, the walk holds it without
preparing it, and the run that could select it prepares it. The walk still
prepares a young release while the installed version is affected by an
advisory, since only a verified candidate can prove it a security fix; a
release dated only by calendar day, whose clock starts at a verified first
observation; and every release across a scheme change. A held release never
reaches the solver, its own advisories are reported as `not_assessed`, and a
bottle that would fail verification is reported once its release could be
selected rather than on every run before that.
An actively disabled formula is reported with Homebrew's reason; loading an
older recipe cannot bypass that current withdrawal signal.
Candidates ahead of Homebrew's currently published version, revision or rebuild
are rejected too: a rollback can leave the withdrawn artifact in the registry.
Version-scheme ordering still takes precedence over ordinary version strings.

During formula discovery, a verified build conclusively above that bound is
reported as an exclusion, not an assessment error. Discovery continues through
older candidates; an excluded bottle alone cannot fail an otherwise complete
assessment. This applies to both publication lag and rollbacks without guessing
which occurred. Unavailable or malformed evidence, including a missing rebuild
needed to compare otherwise equal builds, still fails assessment. Before
installation, a selected build that no longer satisfies the refreshed bound
still stops its component.

A current-build rejection reports the compared build identities and the API
source in the error, with the available source commit in a structured
diagnostic. This evidence belongs to the response used for that decision;
querying the API afterward may return a different release. Publication lag and
a rollback can both leave the registry ahead of the API, so the diagnostic
does not claim which caused the disagreement. Missing bottle rebuild evidence
remains missing rather than being displayed as a confirmed rebuild.

Managed cask discovery uses fresh official metadata to anchor source history
to a Homebrew commit. Each historical recipe is bound to its Git blob, loaded
through the native cask evaluator, and paired with a verified vendor download
when the release needs payload verification to establish eligibility.
The evaluator reads the bytes of the one contents API response that proves the
blob, so a walk across many releases never downloads a recipe a second time.
The source commit supplies the age of that exact recipe and checksum; missing or
unusable dates use the observation fallback. Current withdrawals and version
rollbacks constrain historical candidates. Independent recipe identities keep
their own clocks, and equally versioned eligible recipes prefer the later
publication. See [cask execution](cask-execution.md).

## Verification

`test/integration/self_managed_casks.rb` runs read-only planning and explanation
against already installed self-updating casks. It compares reported versions
with native receipts, checks that dependencies remain in scope and no cask
upgrade is proposed, and verifies unchanged installed state. The unit suite
uses recorded official metadata and native receipt excerpts to exercise
all-installed scope, automatic upgrade skipping, metadata failures and the
pre-install transition to self-management.

`test/integration/command_explain.rb` runs the actual package explanation with
an empty Homebrew cache. It compares the reported baseline with the native cask
receipt and checks that the complete scope assessment and security coverage
survive the focused view, without changing installed state. This also exercises
upstream history discovery without fixture downloads or a private catalog.

`test/integration/runtime_scope.rb` passed with Codex pinned at its historical
baseline. Its installed PCRE2 and ripgrep dependencies advanced while the cask
receipt and pin remained unchanged. The retained cask and upgraded dependency
binaries ran, and the repeated plan succeeded while still reporting unknown
installed bottle rebuild identity. The test uses the historical formula and
cask baseline fixtures described in the installer experiments.

`test/integration/command_cask_plan.rb` passed against a historical Codex
installation in the disposable Apple Silicon VM. The command selected
`0.153.4` while the current `0.155.1` was still cooling, reported unsupported
cask advisory coverage, and left installed state unchanged. A native cask pin
prevented the same upgrade. Recorded source fixtures exercise history
pagination, blob verification and missing publication evidence separately.

`test/integration/command_plan.rb` runs the actual command against retained
historical installations in an expendable VM. It checks that advancing
candidates are selected, a native pin prevents selection, JSON stays parseable,
and planning leaves package receipts and links unchanged. Its setup restores
the active kegs and pin state afterward. The unit tests cover configuration,
withdrawals, dependency identity, and terminal recovery instructions alongside
the policy, planner, registry, and advisory tests.

`test/integration/command_upgrade.rb` runs the actual upgrade command against
historical fixtures in the disposable VM, verifies native receipts and runtime
linkage, and checks that successful journals are removed. Its `partial` mode
holds the first component's native Ruby lock while PCRE2 and ripgrep upgrade.
Use a minimal fixture prefix for that mode: additional installed consumers can
connect Ruby and PCRE2 through shared runtime dependencies. In that connected
graph, holding either package's lock correctly holds the entire component and
does not exercise independent progress. Full-Brewfile qualification is a
separate check. `test/integration/command_recovery.rb` checks inspection and
acknowledgment of unfinished work, including rejection when inventory or the
journal set changes.
