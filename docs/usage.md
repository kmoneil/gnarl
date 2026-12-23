---
title: Usage
nav_order: 3
---

# Usage
{: .no_toc }

1. TOC
{:toc}

## Commands

| Command | Does |
| --- | --- |
| `gnarl <path>...` | The report: each function over a limit, worst first, and a summary. `.` is the current directory; with no path, gnarl prints its usage and reads nothing. |
| `gnarl --explain <function>...` | Why a function scores what it does: each construct and its cost, the regions that carry it, and for a function over a limit, the ranges worth lifting out. |
| `gnarl --explain path:A-B` | What lines A to B cost, and about what moving them into a function of their own would leave: its numbers, its parameters, what it gives back, the jumps that leave the lines. |
| `gnarl --diff <ref>` | Each function the change from commit `<ref>` to the work tree touched, before and after: worse, mixed, added, the same, better, removed, moved to another file. With no path, the whole work tree, from any directory in it: a file above prints as `../top.zig`. |
| `gnarl --check <path>...` | Exit 1 if a function is over a critical limit, or, held to a baseline, new or worse; with a `.normal` list in `complexity.zon`, also if a file read is in no class. Lists only what fails, so a pass prints nothing. |
| `gnarl --update-baseline <path>...` | Write `complexity.baseline`: each function now over a critical limit, with its numbers. What it held of files outside the paths given is kept, and so is a `#` comment directly above an entry, which goes only with it. Over a baseline already there, it says what it tightened, raised, added and dropped, naming each function it raised or added and each comment that went with a function dropped. |
| `gnarl --update-baseline --dry-run <path>...` | Write nothing, and say what the update would change of the baseline there: each entry it would add, move or drop. |
| `gnarl --files <path>...` | Each file's fan-out, fan-in, the modules it imports, and its class with the glob that gave it, the most coupled first. |
| `gnarl skill [<topic>...]` | Print the guide an AI agent needs, or the topics named: `counts`, `output`, `thresholds`. `--all` prints the whole guide; `--install <dir>` writes `<dir>/gnarl/SKILL.md`, which has the agent run `gnarl skill`. |

## Naming a function

`--explain` and `--function` take a function as:

- `path:line`, as the report prints it, or any line inside the function;
- `path:A-B`, lines A to B, for `--explain`: the innermost function around
  them, and what those lines cost;
- its name, `Validator.record`, or the end of it, `record`, looked for in
  the paths given.

A `path:line` needs no path besides: gnarl reads only that file.

## Options

| Option | Does |
| --- | --- |
| `--exclude <path>` | Skip this file or directory, named as gnarl prints paths: relative to the current directory. May be given more than once. |
| `--no-ignore` | Read what git ignores too. By default, in a git work tree, what git ignores is not read. |
| `--config <file>` | Read the classes and thresholds from this file rather than `complexity.zon`. |
| `--baseline <file>` | The baseline `--check` holds to, or `--update-baseline` writes, rather than `complexity.baseline`. |
| `--dry-run` | With `--update-baseline`: write nothing, and say what it would change, entry by entry. |
| `--all` | List every function, within its limits or not. |
| `--top <n>` | List at most the n worst. |
| `--function <function>` | List only this function, whatever its numbers. May be given more than once. |
| `--format <format>` | `text` (the default), `md`, `json`, `xml`, `csv` or `tsv`. |
| `--json` | The same as `--format json`. |
| `--` | Take each argument after it as a path: `gnarl -- -x.zig`. |

Hidden files and directories, `zig-out`, `zig-pkg` and `zig-cache` are
skipped unless named outright. So is a symbolic link: what it leads to is
read where it is. So is a repository inside a git work tree, a submodule
or a clone, as git lists nothing in it: `gnarl . vendor/lib` reads it too.

Paths are printed relative to the current directory, and the globs of
`complexity.zon` and the entries of a baseline are written that way. A path
that leads into the current directory is the same path however it is given:
`src`, `$PWD/src` or `../project/src`. One that leads elsewhere is read,
and a note says that a class, an exclude or a baseline applies there only
where it names the file by the path given.

A file or a directory that cannot be opened is named on stderr, the rest
is read, and the exit status is 2. When git cannot say what it ignores, as
when a container runs gnarl on a repository another user owns, nothing is
left out for it, and a warning says why.

## Formats

`text` is a table for a terminal; `md` the same as Markdown, for a pull
request comment. `json` and `xml` carry every field and everything said
on stderr, with a `schema` number that goes up only when a field is
renamed, moved or taken away. `csv` and `tsv` are a header and a row per
function, or per explained item. [Output formats](output.md) lists every
field.

```sh
gnarl --diff origin/main --format md   # paste into a review
gnarl --json src | jq '.functions[0]'  # feed a dashboard
```

## Speed

gnarl reads all of Zig's standard library in half a second: 0.49 s for
0.17.1's 563 files and 14,244 functions, by the released binary of gnarl
0.12.0 on an Apple M5 Max, the median of 21 runs on 2026-12-22, with the
machine busy. Built `fast` rather than `safe`, as a release is, it takes
about seven tenths of that.

## Exit status

| Status | When |
| --- | --- |
| 0 | Every file was read, and with `--check`, nothing fails it. |
| 1 | `--check` found what does. |
| 2 | A usage error, a configuration or baseline that cannot be used or written (or, under `--check`, a `.gnarl` that counts otherwise than this gnarl), a path that could not be read or holds no `.zig` file, a file that does not parse, an `--explain` that names no function or more than one, or output that could not be written. A reader that stops early, as `head` does, is no failure. |

The files that could be read are reported either way.
