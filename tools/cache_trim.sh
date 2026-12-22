#!/bin/sh
# Zig keeps every build it has made in .zig-cache and lets none go: a
# build leaves tens of MB there and a run of the tests hundreds, so a
# few days of work can come to tens of GB. This empties the cache once
# it is over a cap. That costs the next build its full time and nothing
# else: the cache holds nothing a build cannot make again.
#
#   tools/cache_trim.sh        empty .zig-cache when it is over 8 GB
#   tools/cache_trim.sh 2      ... when it is over 2 GB
#   tools/cache_trim.sh 0      empty it now
#
# ZIG_CACHE_CAP_GB sets the cap too. Run it by hand at the start of a
# session and before a long run of builds; a script of the repo that
# builds runs it first, as `tools/cache_trim.sh || [ $? -eq 2 ]`.
#
# The whole cache goes and not a part of it: which entries a later build
# still needs is Zig's to know, and it has no command that lets the
# others go.
#
# Refuses, exit 2, while a zig build, or a binary from the cache (a test
# runner), runs in the repo, since emptying the cache under a build
# breaks that build. Zig 0.17's `zig build` runs as `maker`, a program
# in the global cache, for the whole build, and the `zig` processes are
# only its compiles: the maker is what shows a build between them.
# Another account's processes show only when their command line names
# the repo's path, and the maker's does not, so run it when no build of
# yours is going.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
# The repo as the filesystem has it too, which lsof reports a working
# directory by, for a checkout reached through a symlink.
real=$(cd "$root" && pwd -P)
cap=${1:-${ZIG_CACHE_CAP_GB:-8}}
case $cap in
'' | *[!0-9]*)
    echo "cache_trim: the cap is a whole number of gigabytes, not '$cap'" >&2
    exit 64
    ;;
esac

cache=$root/.zig-cache
if [ ! -d "$cache" ]; then
    echo "cache_trim: no .zig-cache to trim"
    exit 0
fi

kb=$(du -sk "$cache" | cut -f1)
# A tenth of a GB, so 8.4 GB does not read "8 GB, over the cap of 8 GB".
size=$(awk -v kb="$kb" 'BEGIN { if (kb < 104858) printf "%d MB", kb / 1024; else printf "%.1f GB", kb / 1048576 }')
if [ "$kb" -le $((cap * 1048576)) ]; then
    echo "cache_trim: .zig-cache is $size, not over the cap of $cap GB: kept"
    exit 0
fi

# A zig, a maker, or a binary the cache holds, whose working directory
# or command line is in the repo. pgrep exits 1 when it finds nothing,
# and `set -e` holds in here too: without the `|| true`, no compile
# running would end the search before it asked for the maker.
for pid in $({
    pgrep -x zig || true
    pgrep -x maker || true
    pgrep -f '\.zig-cache/o/' || true
} 2>/dev/null | sort -u); do
    cwd=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')
    cmd=$(ps -o command= -p "$pid" 2>/dev/null || true)
    busy=
    case "$cwd" in "$root" | "$root"/* | "$real" | "$real"/*) busy=$pid ;; esac
    case "$cmd" in *"$root/"* | *"$real/"*) busy=$pid ;; esac
    if [ -n "$busy" ]; then
        echo "cache_trim: a build is running here (pid $busy): .zig-cache kept, $size" >&2
        exit 2
    fi
done

rm -rf "$cache"
echo "cache_trim: .zig-cache was $size, over the cap of $cap GB: emptied, and the next build is a full one"
