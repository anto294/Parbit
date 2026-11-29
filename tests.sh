#!/usr/bin/env bash
# tests.sh — end-to-end tests for parbit.sh with real par2 and simulated bit rot.
#
#   ./tests.sh            run all tests
#   ./tests.sh rename     run only tests whose name contains "rename"
#
# Every test works in its own temporary folder (a copy of parbit.sh next to a
# "parbit/" folder), so your real data and parity are never touched.

set -uo pipefail
export LC_ALL=C NO_COLOR=1

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/parbit.sh"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/parbit-tests.XXXXXX")"
trap 'rm -rf -- "$ROOT"' EXIT
command -v par2 >/dev/null || { echo "par2 not installed"; exit 2; }

PASS=0 FAIL=0 FAILED=() T=''

# ---------------------------------------------------------------- helpers

setup() { # fresh test folder, cd into it
    T="$ROOT/$1"; mkdir -p "$T/parbit"; cp "$SRC" "$T/parbit.sh"; cd "$T" || exit 2
}
pb() { ./parbit.sh "$@" </dev/null 2>&1; }          # never a terminal: no menu, no prompts
rnd() { head -c "$2" /dev/urandom >"$1"; }          # file size
mtime() { stat -c %.9Y -- "$1"; }
# overwrite bytes in the middle of a file, keeping size and mtime (= bit rot)
rot() { # file offset [count]
    local mt; mt="$(mtime "$1")"
    head -c "${3:-16}" /dev/urandom | dd of="$1" bs=1 seek="$2" conv=notrunc status=none
    touch -m -d "@$mt" -- "$1"
}
ok()   { :; }
check() { # description command...
    if "${@:2}"; then return 0; fi
    echo "    FAIL: $1"; CUR_FAIL=1
}
has() { grep -qF -- "$2" <<<"$1"; }                 # output contains text
run_test() { # name function
    [[ -n "${FILTER:-}" && "$1" != *"$FILTER"* ]] && return 0
    CUR_FAIL=0
    printf '%-44s' "$1"
    ( set +e; "$2" ) >"$ROOT/$1.out" 2>&1 || CUR_FAIL=1
    if grep -q '^    FAIL' "$ROOT/$1.out"; then CUR_FAIL=1; fi
    if ((CUR_FAIL)); then
        echo "FAIL"; sed 's/^/  | /' "$ROOT/$1.out"; FAIL=$((FAIL + 1)); FAILED+=("$1")
    else
        echo "ok"; PASS=$((PASS + 1))
    fi
    cd "$ROOT" || exit 2
}

# ---------------------------------------------------------------- tests

t_update_basic() {
    setup update_basic
    rnd parbit/a.bin 50000; mkdir -p "parbit/sub dir"; rnd "parbit/sub dir/b c.bin" 3000000
    : >parbit/empty; ln -s a.bin parbit/link
    local out; out="$(pb update)"; check "update rc 0" [ $? -eq 0 ]
    check "a protected" [ -f .parbit/a.bin/.parbit-meta ]
    check "spaces protected" [ -f ".parbit/sub dir/b c.bin/data.par2" ]
    check "empty not protected" [ ! -e .parbit/empty ]
    check "symlink not protected" [ ! -e .parbit/link ]
    out="$(pb update)"; check "second update is a no-op" has "$out" "0 new, 0 refreshed, 0 removed"
    out="$(pb status)"; check "status counts 2 files" has "$out" "Protected files   2"
    check "status counts the empty file" has "$out" "1 empty"
    out="$(pb verify)"; check "verify rc 0" [ $? -eq 0 ]; check "2 intact" has "$out" "2 intact"
}

t_dry_run() {
    setup dry_run
    rnd parbit/a 1000
    local out; out="$(pb -n update)"
    check "lists the new file" has "$out" "1 new"
    check "nothing created" [ ! -e .parbit ]
}

t_scan_matches_stat() { # the find-based scan must produce the same state as stat
    setup scan_matches_stat
    rnd parbit/a 1000; touch -d '2001-02-03 04:05:06.1' parbit/a
    rnd parbit/b 1000; touch -d '2020-01-01 00:00:00' parbit/b
    pb update >/dev/null
    local out; out="$(pb -n update)"
    check "nothing pending after update" has "$out" "Everything is up to date"
}

t_repair_restores_content() {
    setup repair_restores_content
    rnd parbit/a 400000; cp parbit/a ref; pb update >/dev/null
    rot parbit/a 1000 64; rot parbit/a 300000 64
    local out rc; out="$(pb verify)"; rc=$?
    check "verify rc 1 (repairable)" [ $rc -eq 1 ]; check "reported damaged" has "$out" "DAMAGED (repairable)"
    out="$(pb repair)"; rc=$?
    check "repair rc 0" [ $rc -eq 0 ]; check "content restored" cmp -s parbit/a ref
    check "no .1 leftovers" [ -z "$(ls parbit | grep -v '^a$')" ]
    out="$(pb update)"; check "nothing to redo after repair" has "$out" "0 new, 0 refreshed"
}

t_repair_keeps_inode_perms_links() {
    setup repair_keeps_inode
    rnd parbit/a 200000; chmod 640 parbit/a; ln parbit/a hardlink; cp parbit/a ref
    local ino mt; ino="$(stat -c %i parbit/a)"
    pb update >/dev/null
    rot parbit/a 5000; mt="$(mtime parbit/a)"
    pb repair >/dev/null
    check "content restored" cmp -s parbit/a ref
    check "same inode" [ "$(stat -c %i parbit/a)" = "$ino" ]
    check "permissions kept" [ "$(stat -c %a parbit/a)" = 640 ]
    check "hard link repaired too" cmp -s hardlink ref
    check "mtime kept" [ "$(mtime parbit/a)" = "$mt" ]
}

t_keep_damaged() {
    setup keep_damaged
    rnd parbit/a 100000; pb update >/dev/null; pb config KEEP_DAMAGED yes >/dev/null
    rot parbit/a 500; cp parbit/a damaged
    pb repair >/dev/null
    local q; q="$(find .parbit-quarantine -name 'a.damaged' 2>/dev/null | head -1)"
    check "damaged copy quarantined" [ -n "$q" ]
    [[ -n "$q" ]] && check "quarantined copy is the damaged one" cmp -s "$q" damaged
}

t_unrecoverable() {
    setup unrecoverable
    rnd parbit/a 100000; pb update >/dev/null
    rot parbit/a 0 60000
    local rc; pb repair >/dev/null; rc=$?
    check "repair rc 2" [ $rc -eq 2 ]
}

t_rebuild_skips_damaged() {
    setup rebuild_skips_damaged
    rnd parbit/a 200000; rnd parbit/b 200000; cp parbit/a ref
    pb update >/dev/null
    rot parbit/a 7000
    pb config REDUNDANCY 10 >/dev/null
    local out rc; out="$(pb update --rebuild)"; rc=$?
    check "rebuild rc 1" [ $rc -eq 1 ]; check "damaged not rebuilt" has "$out" "not rebuilt"
    check "intact file rebuilt at 10%" grep -qx r=10 .parbit/b/.parbit-meta
    check "damaged keeps old parity" grep -qx r=20 .parbit/a/.parbit-meta
    pb repair >/dev/null
    check "still repairable" cmp -s parbit/a ref
}

t_edit_refreshes() {
    setup edit_refreshes
    rnd parbit/a 10000; pb update >/dev/null
    echo more >>parbit/a
    local out; out="$(pb update)"; check "size change refreshed" has "$out" "refreshed: a"
    rnd parbit/b 10000; pb update >/dev/null
    sleep 0.01; rot parbit/b 100; touch parbit/b      # same size, new (non-tz) timestamp
    out="$(pb update)"; check "same-size edit refreshed" has "$out" "refreshed: b"
    out="$(pb verify)"; check "verify clean" has "$out" "2 intact"
}

t_touch_restamps() {
    setup touch_restamps
    rnd parbit/a 10000; pb update >/dev/null
    touch parbit/a
    local out; out="$(pb update)"
    check "intact + new mtime = restamped" has "$out" "content intact"
    check "parity not rebuilt" has "$out" "0 refreshed"
}

t_tz_shift_damaged() {
    setup tz_shift_damaged
    rnd parbit/a 100000; cp parbit/a ref; pb update >/dev/null
    rot parbit/a 2000
    local t; t="$(mtime parbit/a)"; touch -m -d "@$(( ${t%.*} + 3600 )).${t#*.}" parbit/a
    local out rc; out="$(pb update)"; rc=$?
    check "update rc 1" [ $rc -eq 1 ]; check "reported as damage" has "$out" "time zone"
    pb repair >/dev/null
    check "repaired" cmp -s parbit/a ref
}

t_rename_moves_parity() {
    setup rename_moves_parity
    mkdir -p parbit/x; rnd parbit/x/a 100000; cp parbit/x/a ref; pb update >/dev/null
    mkdir -p parbit/y; mv parbit/x/a parbit/y/renamed
    local out; out="$(pb update)"
    check "detected as move" has "$out" "moved: x/a → y/renamed"
    check "parity moved" [ -f .parbit/y/renamed/data.par2 ]
    check "old name recorded" grep -qx name=x/a .parbit/y/renamed/.parbit-meta
    rot parbit/y/renamed 4000
    out="$(pb repair)"
    check "moved file repaired" cmp -s parbit/y/renamed ref
    check "file back at its new name" [ -f parbit/y/renamed ]
    check "old name not left behind" [ ! -e parbit/x/a ]
    check "no journal left" [ ! -e .parbit.journal ]
}

t_rename_old_name_taken() {
    setup rename_old_name_taken
    rnd parbit/a 100000; cp parbit/a ref; pb update >/dev/null
    mv parbit/a parbit/b; pb update >/dev/null
    rnd parbit/a 5000; pb update >/dev/null        # a new file now uses the old name
    rot parbit/b 3000
    pb repair >/dev/null
    check "b repaired via scratch copy" cmp -s parbit/b ref
    check "new a untouched" [ "$(stat -c %s parbit/a)" = 5000 ]
}

t_journal_recovery() {
    setup journal_recovery
    rnd parbit/a 1000; pb update >/dev/null
    mv parbit/a parbit/old; printf '%s\0%s\0' old a >.parbit.journal   # interrupted mid-check
    local out; out="$(pb status)"
    check "file restored" [ -f parbit/a ]; check "old name gone" [ ! -e parbit/old ]
    check "reported" has "$out" "Restored"
}

t_wildcard_names() {
    setup wildcard_names
    rnd 'parbit/a*b' 50000; rnd 'parbit/a?b' 50000; rnd parbit/aXb 50000; cp 'parbit/a*b' ref
    pb update >/dev/null
    check "alias recorded" grep -qx alias=1 '.parbit/a*b/.parbit-meta'
    rot 'parbit/a*b' 1000
    pb repair >/dev/null
    check "wildcard name repaired" cmp -s 'parbit/a*b' ref
    local out; out="$(pb verify)"; check "all intact" has "$out" "3 intact"
}

t_newline_name() {
    setup newline_name
    rnd parbit/ok 1000; rnd "parbit/bad"$'\n'"name" 1000
    local out; out="$(pb update)"
    check "warned" has "$out" "line break"
    check "normal file protected" [ -f .parbit/ok/.parbit-meta ]
    check "newline file not protected" [ ! -e .parbit/bad$'\n'name ]
}

t_ignore_drops_without_guard() {
    setup ignore_drops
    for i in 1 2 3 4 5 6; do rnd parbit/f$i.tmp 1000; done; rnd parbit/keep 1000
    pb update >/dev/null
    echo '*.tmp' >.parbitignore
    local out rc; out="$(pb update)"; rc=$?
    check "rc 0" [ $rc -eq 0 ]
    check "no mass-deletion warning" bash -c '! grep -q "missing from" <<<"$1"' _ "$out"
    check "parity of ignored files dropped" [ ! -e .parbit/f1.tmp ]
    check "kept file still protected" [ -f .parbit/keep/.parbit-meta ]
}

t_delete_guard() {
    setup delete_guard
    for i in 1 2 3 4 5 6; do rnd parbit/f$i 1000; done
    pb update >/dev/null
    rm parbit/f1 parbit/f2 parbit/f3 parbit/f4
    local out; out="$(pb update)"
    check "guard triggered" has "$out" "missing from parbit/"
    check "parity kept" [ -d .parbit/f1 ]
    pb -y update >/dev/null
    check "-y removes it" [ ! -e .parbit/f1 ]
}

t_parallel_verify() {
    setup parallel_verify
    for i in $(seq 1 12); do rnd parbit/f$i 20000; done; cp parbit/f7 ref
    mkdir parbit/m; rnd parbit/m/x 20000; pb update >/dev/null
    mv parbit/m/x parbit/moved; pb update >/dev/null           # one renamed (checked serially)
    pb config JOBS 4 >/dev/null
    local out rc; out="$(pb verify)"; rc=$?
    check "clean rc 0" [ $rc -eq 0 ]; check "13 intact" has "$out" "13 intact"
    rot parbit/f7 100; rot parbit/moved 100
    out="$(pb verify)"; rc=$?
    check "damage found rc 1" [ $rc -eq 1 ]; check "2 damaged" has "$out" "2 damaged"
    pb repair >/dev/null; check "repaired" cmp -s parbit/f7 ref
}

t_verify_path() {
    setup verify_path
    mkdir parbit/d; rnd parbit/d/a 1000; rnd parbit/b 1000; pb update >/dev/null
    local out; out="$(pb verify parbit/d)"
    check "only 1 checked" has "$out" "Checked 1 file ("
    check "partial verify not recorded" [ -z "$(grep last_verify= .parbit.state)" ]
}

t_log_rotation() {
    setup log_rotation
    rnd parbit/a 1000
    head -c 1100000 /dev/zero | tr '\0' 'x' >.parbit.log
    pb update >/dev/null
    check "rotated" [ -f .parbit.log.1 ]
    check "new log small" [ "$(stat -c %s .parbit.log)" -lt 10000 ]
    local out; out="$(pb log 5)"; check "log shows recent entries" has "$out" "protected: a"
}

t_schedule_unit() { # with a fake systemctl: only checks the generated unit files
    setup schedule_unit
    mkdir -p bin cfg; printf '#!/bin/sh\nexit 0\n' >bin/systemctl; chmod +x bin/systemctl
    PATH="$T/bin:$PATH" XDG_CONFIG_HOME="$T/cfg" ./parbit.sh schedule weekly </dev/null >/dev/null 2>&1
    local svc; svc="$(cat cfg/systemd/user/parbit-*.service 2>/dev/null)"
    check "service written" [ -n "$svc" ]
    check "skips when not mounted" has "$svc" "ConditionPathIsDirectory=$T/parbit"
    check "timer weekly" grep -q OnCalendar=weekly cfg/systemd/user/parbit-*.timer
}

t_config_validation() {
    setup config_validation
    local rc; pb config REDUNDANCY 0 >/dev/null; rc=$?
    check "invalid value rejected" [ $rc -eq 3 ]
    pb config JOBS 65 >/dev/null; check "JOBS max 64" [ $? -eq 3 ]
    pb config jobs 8 >/dev/null; check "JOBS saved" grep -q '^JOBS=8' .parbit.conf
}

# parity made by parbit.ps1 on Windows (tests/fixture-windows, written by
# "tests.ps1 -Export"): a file in a folder with spaces and a renamed file
t_fixture_windows() {
    local fx="$HERE/tests/fixture-windows"
    [[ -d "$fx" ]] || { echo "(no tests/fixture-windows yet: run 'tests.ps1 -Export' on Windows)"; return 0; }
    setup fixture_windows
    rm -rf parbit; cp -r "$fx/parbit" "$fx/.parbit" .
    cp parbit/new/renamed.bin ref1; cp "parbit/sub dir/a b.bin" ref2
    local out; out="$(pb verify)"
    check "Windows parity verifies (3 intact)" has "$out" "3 intact"
    has "$out" "3 intact" || sed 's/^/      /' <<<"$out"
    rot parbit/new/renamed.bin 300; rot "parbit/sub dir/a b.bin" 300
    pb repair >/dev/null
    check "renamed file repaired" cmp -s parbit/new/renamed.bin ref1
    check "subfolder file repaired" cmp -s "parbit/sub dir/a b.bin" ref2
}

# PowerShell variable names ignore case ($s is $S) and "$x?" reads a variable
# called "x?": both broke parbit.ps1 once, so check its source here too
t_ps1_lint() {
    local out
    out="$(python3 - "$HERE/parbit.ps1" "$HERE/tests.ps1" <<'PY'
import re, sys, collections
for p in sys.argv[1:]:
    s = open(p, encoding="utf-8-sig").read()
    g = collections.defaultdict(set)
    for n in re.findall(r"\$(?:script:|global:)?\{?([A-Za-z_][A-Za-z0-9_]*)", s):
        g[n.lower()].add(n)
    for k, v in g.items():
        if len(v) > 1: print(f"{p}: names differing only in case: {sorted(v)}")
    for m in re.findall(r'"[^"\n]*\$[A-Za-z_][A-Za-z0-9_]*\?[^"\n]*"', s):
        print(f"{p}: '?' right after a variable in a string: {m}")
    if not open(p, "rb").read(3) == b"\xef\xbb\xbf": print(f"{p}: missing UTF-8 BOM")
PY
)"
    check "parbit.ps1 / tests.ps1 lint clean" [ -z "$out" ]
    [[ -z "$out" ]] || echo "$out"
}

# ---------------------------------------------------------------- run

FILTER="${1:-}"
for t in $(declare -F | awk '{print $3}' | grep '^t_'); do run_test "${t#t_}" "$t"; done
echo
echo "$PASS passed, $FAIL failed"
((FAIL)) && { printf '  %s\n' "${FAILED[@]}"; exit 1; }
exit 0
