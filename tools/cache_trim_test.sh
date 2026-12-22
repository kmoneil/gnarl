#!/bin/sh
# cache_trim_test.sh: tools/cache_trim.sh against a scratch repo.
# `zig build test` runs it on a Mac. The script is copied into a scratch
# directory and trims the cache there; nothing of this repo is touched.
#
# The build it must not trim under is faked: a shell named `maker`, run
# from the scratch repo, which `pgrep -x maker` finds by that name as it
# finds Zig's. A `pgrep` of this test's own goes first on the PATH and
# finds no `zig`, whatever the machine is building: a build has no
# compile running for as long as its tests run.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/cache-trim.XXXXXX")" && pwd -P)
maker=
cleanup() {
    [ -z "$maker" ] || kill "$maker" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

fails=0
check() { # what, wanted, got
    if [ "$2" != "$3" ]; then
        echo "cache_trim_test: $1: wanted $2, got $3: $(cat "$work/out")" >&2
        fails=$((fails + 1))
    fi
}
fill() {
    mkdir -p "$work/repo/.zig-cache/o"
    echo built >"$work/repo/.zig-cache/o/a"
}
cache() {
    if [ -e "$work/repo/.zig-cache/o/a" ]; then echo kept; else echo emptied; fi
}
trim() { # arguments of cache_trim.sh; prints its exit status
    status=0
    PATH="$work/bin:$PATH" "$work/repo/tools/cache_trim.sh" "$@" >"$work/out" 2>&1 || status=$?
    echo "$status"
}

mkdir -p "$work/repo/tools" "$work/bin"
cp "$here/cache_trim.sh" "$work/repo/tools/"
cat >"$work/bin/pgrep" <<PGREP
#!/bin/sh
if [ "\$*" = "-x zig" ]; then exit 1; fi
exec "$(command -v pgrep)" "\$@"
PGREP
chmod +x "$work/bin/pgrep"

fill
check "under the cap, exit" 0 "$(trim)"
check "under the cap, the cache" kept "$(cache)"
check "a cap of 'x', exit" 64 "$(trim x)"
check "a cap of 'x', the cache" kept "$(cache)"

# A build running in the repo, between two compiles.
ln -s /bin/bash "$work/repo/maker"
(cd "$work/repo" && exec ./maker -c 'while :; do sleep 1; done') &
maker=$!
tries=0
until pgrep -x maker | grep -qx "$maker"; do
    tries=$((tries + 1))
    [ "$tries" -lt 50 ] || break
    sleep 0.1
done
check "a build running, exit" 2 "$(trim 0)"
check "a build running, the cache" kept "$(cache)"
kill "$maker"
wait "$maker" 2>/dev/null || true
maker=

check "no build and a cap of 0, exit" 0 "$(trim 0)"
check "no build and a cap of 0, the cache" emptied "$(cache)"
check "no cache, exit" 0 "$(trim 0)"

[ "$fails" -eq 0 ]
