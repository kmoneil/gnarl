# Contributing

gnarl builds with Zig 0.17 (CI and releases use 0.17.1) and has no
dependencies. `zig build` leaves the binary in `zig-out/bin/`.

```sh
zig build test              # everything below, in one command
zig build test-unit         # its unit tests and golden tables alone
zig build test-unit --fuzz=20K  # look for source gnarl gets wrong (src/property.zig); minutes
zig build lint              # zigvet and zigdep over gnarl's own source
zig build fmt               # format the source as zig fmt does
zig build test -Dupdate     # rewrite the golden tables after a deliberate rule change
```

`zig build test` runs the unit tests and the golden tables, checks the
formatting, and holds gnarl to its own complexity baseline. Pull requests
to `main` need it green on Linux, macOS and Windows, built `debug`, `safe`
and `fast`, and `zig build lint` clean. A test that needs git skips
without it; `-Drequire-git`, which CI gives, fails it.

Zig keeps every build in `.zig-cache` and never trims it, so a few days
of work can leave tens of GB there. `tools/cache_trim.sh` empties it
once it is over 8 GB (`tools/cache_trim.sh 0` empties it now); run it
now and then, never while a build runs. The next build is a full one.

`zig build lint` needs `zigvet` and `zigdep` on the PATH
(`brew install kmoneil/tap/zigvet kmoneil/tap/zigdep`). zigdep reports
each use of a name the Zig building gnarl has deprecated, with what to
write instead; `zigdep --fix build.zig src` rewrites the ones that keep
their meaning.

## gnarl is held to itself

`zig build test` runs `gnarl --check .` over gnarl's own source against
`complexity.baseline`. A new function over a critical limit fails it, and
so does a frozen one that gets worse. When a change makes a frozen function
better, `--check` says so: run `gnarl --update-baseline .` and commit the
tighter baseline with the change. Before you open a pull request,
`gnarl --diff origin/main` shows what your change did to each function it
touched.

## Counting rules

A counting rule is decided in writing before it is built. The cognitive
rules are [docs/cognitive.md](docs/cognitive.md), and its tests read that
document: every example in it is a test, each function's count and each
line's costs as its comments give them. A change to a rule is a change to
the document, its examples first.

Each counter (`src/cyclomatic.zig`, `src/cognitive.zig`,
`src/nesting.zig`, `src/lines.zig`, `src/params.zig`) has a test per rule,
with the count worked out by hand in a comment beside it, and an
`explain` whose reasons add up to the count, which a test checks on every
golden fixture.

## The examples

What the README and `docs/` show gnarl printing, it prints: the command of
each `console` block is run on a tree the test writes (`src/examples.zig`,
from the fixtures in `test/examples/`), and what is shown is compared with
what comes out. A line of `...` stands for lines left out. A new block needs
its tree named there. The speed is measured, and written, in one place,
[docs/usage.md](docs/usage.md#speed); measure it again, with the released
binary, when it is worth saying otherwise.

## The golden tables

`test/golden/` holds fixtures and, beside each, the table of every metric
of every function in it, the class it is held to and the limits it is
over. A change that moves any of them fails the golden test. When the
move is meant, `zig build test -Dupdate` rewrites the tables; read the
diff before committing it: a table is only as right as its reading.

## Output

Every document gnarl writes has its fields listed in
[docs/output.md](docs/output.md), and a test keeps the two the same: a
field added to the JSON and not to the document fails it, and so does one
the document lists and the JSON does not hold. The JSON and XML carry a
`schema` number that goes up when a field is renamed, moved or taken away;
a field added leaves it.

`src/skill.md` is what `gnarl skill --all` prints. `gnarl skill` prints
it up to the first topic, a `## ` heading ending `: gnarl skill <name>`,
and `gnarl skill <name>` that topic. `src/skill.zig` tests every example
in it against the binary, and holds the short guide and each topic under
a size. A new flag, metric or format is named there in the same change:
in a topic when an agent needs it only for some jobs.

## Counting changes

A change to a number gnarl gives a function, to the class it holds one
to, or to how it holds one to its limits, adds the release it goes out
in to `changes` in `src/counting.zig`. That is how a repo whose
`complexity.zon` names an earlier release hears that this one counts
otherwise. A change to the golden tables (`zig build test -Dupdate`) is
one such change, and a test holds it to that: `golden` in
`src/counting.zig` hashes the fixtures and tables as the last of
`changes` left them, and tables that move while their fixtures do not
fail until it names a new release. The failure gives the hashes to set.
Change a fixture apart from a rule, since a rule changed with one goes
unnoticed.

## Releasing

A tag is the release. Set `.version` in `build.zig.zon` (what
`gnarl --version` prints) in a pull request, and once it is on `main`,
tag that commit `vX.Y.Z` and push the tag.
`.github/workflows/release.yml` then runs the whole gate again on the
tagged commit, refuses a tag that disagrees with the version, builds the
six binaries with `zig build release`, attests them, publishes them with
`SHA256SUMS`, and tells the Homebrew tap, which checks and installs the
release before its formula moves to it.

A `v*` tag cannot be moved or deleted, so a mistake in one is a new
version. Run the release workflow by hand on `main` first: that run builds
and checks everything, the Homebrew formula's own test among it, and
publishes nothing.

## The site

GitHub Pages builds <https://kmoneil.github.io/gnarl/> from `docs/` on
`main`, with the just-the-docs theme (`docs/_config.yml`); there is no
workflow for it here. The reference pages, `docs/cognitive.md` and
`docs/output.md`, are the same files the repository shows. The site's own
pages repeat parts of the README and of `gnarl skill`, and a change to one
is a change to the others; the tables on `docs/metrics.md` are measured by
the same test as the skill's.

## Writing

Messages say what is wrong and what to do next, in plain words. Every
number gnarl prints can be explained by `--explain`; a new metric comes
with its explanation.
