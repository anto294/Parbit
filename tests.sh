#!/usr/bin/env bash
# tests.sh — end-to-end tests for parbit.sh with real par2 and simulated bit rot.
#
#   ./tests.sh            run all tests
#   ./tests.sh rename     run only tests whose name contains "rename"
#
# Every test works in its own temporary folder (a copy of parbit.sh next to a
# "parbit/" folder), so your real data and parity are never touched. They run in
# parallel. A few need something special (a C compiler, Python, user namespaces) and are
# skipped without it. KEEP=1 keeps the temporary folders, to look at a failure.

set -uo pipefail
export LC_ALL=C NO_COLOR=1

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/parbit.sh"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/parbit-tests.XXXXXX")"
[[ -n "${KEEP:-}" ]] && echo "kept: $ROOT" || trap 'rm -rf -- "$ROOT"' EXIT
command -v par2 >/dev/null || { echo "par2 not installed"; exit 2; }

PASS=0 FAIL=0 SKIP=0 FAILED=() T=''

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
check() { # description command...
    if "${@:2}"; then return 0; fi
    echo "    FAIL: $1"
}
skip() { echo "    SKIP: $1"; exit 0; }
has() { grep -qF -- "$2" <<<"$1"; }                 # output contains text
hasnt() { ! has "$@"; }
sets() { find .parbit -name .parbit-meta 2>/dev/null | wc -l; }   # number of protected files
fake() { # name script: put a fake command first in PATH (the real one is "$REAL")
    mkdir -p bin; printf '#!/bin/bash\nREAL=%q\n%s\n' "$(PATH="${PATH#"$T/bin:"}" type -P "$1")" "$2" >"bin/$1"; chmod +x "bin/$1"
    [[ "$PATH" == "$T/bin:"* ]] || PATH="$T/bin:$PATH"
}
run_test() { # name: in the background, output to NAME.out
    ( set +e; "t_$1" ) >"$ROOT/$1.out" 2>&1 </dev/null || echo "    FAIL: exit code $?" >>"$ROOT/$1.out"
}
report() { # name
    printf '%-44s' "$1"
    if grep -q '^    FAIL' "$ROOT/$1.out"; then
        echo "FAIL"; sed 's/^/  | /' "$ROOT/$1.out"; FAIL=$((FAIL + 1)); FAILED+=("$1")
    elif grep -q '^    SKIP' "$ROOT/$1.out"; then
        sed -n 's/^    SKIP: /skipped: /p' "$ROOT/$1.out"; SKIP=$((SKIP + 1))
    else
        echo "ok"; PASS=$((PASS + 1))
    fi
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
    # systemd must accept it wherever the script is
    local odd="$T/L'archivio \"x\" %h \$y \\z*"; mkdir -p "$odd/parbit"; cp parbit.sh "$odd/"; rm -r cfg
    PATH="$T/bin:$PATH" XDG_CONFIG_HOME="$T/cfg" "$odd/parbit.sh" schedule weekly </dev/null >/dev/null 2>&1
    if command -v systemd-analyze >/dev/null; then
        check "accepted by systemd" bash -c '! systemd-analyze --user verify "$1"/*.service 2>&1 | grep -iE "special char|fatal|bad unit"' _ cfg/systemd/user
    fi
}

t_config_validation() {
    setup config_validation
    local rc; pb config REDUNDANCY 0 >/dev/null; rc=$?
    check "invalid value rejected" [ $rc -eq 3 ]
    pb config JOBS 65 >/dev/null; check "JOBS max 64" [ $? -eq 3 ]
    pb config jobs 8 >/dev/null; check "JOBS saved" grep -q '^JOBS=8' .parbit.conf
}

t_odd_names() { # names par2 spells differently, or expands, or (0.8) crashes on
    setup odd_names
    local n names=('back\slash' $'tab\there' 'Album.../track' 'x../y' $'latin1-\xe8' 'q' 'due però' '[a].bin' ' lead' '-n' '@' $'esc\e[31m')
    for n in "${names[@]}"; do mkdir -p -- "$(dirname -- "parbit/$n")" "$(dirname -- "ref/$n")"; rnd "parbit/$n" 20000; cp -- "parbit/$n" "ref/$n"; done
    pb update >/dev/null; local out rc; out="$(pb verify)"; rc=$?
    check "all intact (rc $rc)" [ $rc -eq 0 ]; check "all checked" has "$out" "${#names[@]} intact"
    for n in "${names[@]}"; do rot "parbit/$n" 9000; done
    pb repair >/dev/null; check "all repaired" diff -r parbit ref
}

t_odd_names_old_set() { # the same, for parity made by Parbit 2.1, which recorded those names as they were
    setup odd_names_old_set
    local n d; mkdir ref
    for n in 'back\slash' 'Album.../track' $'tab\there' $'latin1-\xe8' ; do
        mkdir -p -- "$(dirname "parbit/$n")" "$(dirname "ref/$n")"; rnd "parbit/$n" 20000; cp -- "parbit/$n" "ref/$n"
        d=".parbit/$n"; mkdir -p "$d"
        (cd "$d" && par2 create -q -q -s2000 -c2 -n1 -B "$T/parbit" data.par2 "$T/parbit/$n") >/dev/null 2>&1
        printf '20000 %s\nr=20\nalias=0\n' "$(mtime "parbit/$n")" >"$d/.parbit-meta"
    done
    local out; out="$(pb verify)"; check "old parity still good" has "$out" "4 intact"
    for n in 'back\slash' 'Album.../track' $'tab\there' $'latin1-\xe8'; do rot "parbit/$n" 9000; done
    pb repair >/dev/null; check "repaired from it" diff -r parbit ref
}

# a library that makes some bytes of a file unreadable, as a bad sector does
bad_sector() { # file offset -> BAD (environment for the command)
    command -v cc >/dev/null || skip "no C compiler"
    cat >bad.c <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
static int bad(int fd, off_t o, size_t n) {
  struct stat a, b; const char *f = getenv("BAD_FILE"); off_t s = atoll(getenv("BAD_OFFSET"));
  return !fstat(fd, &a) && !stat(f, &b) && a.st_ino == b.st_ino && a.st_dev == b.st_dev && o < s + 4096 && o + (off_t)n > s ? (errno = EIO) : 0;
}
#define NEXT(f) static __typeof__(f) *next; if (!next) next = (__typeof__(f) *)dlsym(RTLD_NEXT, #f)
ssize_t read(int fd, void *p, size_t n) { NEXT(read); return bad(fd, lseek(fd, 0, SEEK_CUR), n) ? -1 : next(fd, p, n); }
ssize_t pread64(int fd, void *p, size_t n, off64_t o) { NEXT(pread64); return bad(fd, o, n) ? -1 : next(fd, p, n, o); }
// the other ways to read a file: not available, so that programs fall back to read()
ssize_t copy_file_range(int a, off64_t *x, int b, off64_t *y, size_t n, unsigned f) { errno = ENOSYS; return -1; }
ssize_t splice(int a, off64_t *x, int b, off64_t *y, size_t n, unsigned f) { errno = EINVAL; return -1; }
size_t fread(void *p, size_t s, size_t n, FILE *f) { NEXT(fread); return bad(fileno(f), ftello(f), s * n) ? 0 : next(p, s, n, f); }
EOF
    cc -shared -fPIC -o bad.so bad.c -ldl 2>/dev/null || skip "the C compiler can't build a library"
    BAD=(env LD_PRELOAD="$T/bad.so" BAD_FILE="$T/$1" BAD_OFFSET="$2")
}
t_bad_sector() {
    setup bad_sector
    rnd parbit/film 300000; rnd parbit/other 20000; cp parbit/film ref; pb update >/dev/null
    bad_sector parbit/film 122880
    local out rc; out="$("${BAD[@]}" ./parbit.sh verify </dev/null 2>&1)"; rc=$?
    check "verify rc 1, repairable (rc $rc)" [ $rc -eq 1 ]; check "says why" has "$out" "can't be read"
    out="$("${BAD[@]}" ./parbit.sh repair </dev/null 2>&1)"; rc=$?
    # (the fake sector stays unreadable, so reading it back fails: the repaired copy is kept)
    check "repaired copy saved" cmp -s "$(find .parbit-quarantine -name film.repaired | head -1)" ref
    head -c 4096 /dev/zero | dd of=parbit/film bs=4096 seek=30 conv=notrunc status=none; touch -r ref parbit/film   # a sector now readable, but lost
    printf '300000 %s\nr=20\nalias=0\n' "$(mtime parbit/film)" >.parbit/film/.parbit-meta
    pb repair >/dev/null; check "parity still good" cmp -s parbit/film ref
}

t_unreadable_folder() { # what can't be seen is not deleted
    setup unreadable_folder
    ((EUID)) || skip "root can read every folder"
    mkdir parbit/ok parbit/bad; for i in 1 2 3 4 5 6; do rnd parbit/ok/$i 1000; done; rnd parbit/bad/x 1000; rnd parbit/bad/y 1000
    pb update >/dev/null; rm parbit/ok/1; chmod 000 parbit/bad
    local out rc; out="$(pb update)"; rc=$?
    check "update rc 2" [ $rc -eq 2 ]; check "says so" has "$out" "2 protected files out of reach"
    check "parity kept" [ -f .parbit/bad/x/.parbit-meta ]; check "deleted file's parity removed" [ ! -e .parbit/ok/1 ]
    out="$(pb verify)"; rc=$?; check "verify rc 2" [ $rc -eq 2 ]; check "verify says so" has "$out" "2 not checked"
    chmod 755 parbit/bad; out="$(pb update)"; check "fine again" has "$out" "0 new, 0 refreshed, 0 removed, 0 errors"
    mkdir parbit/lost+found; chmod 000 parbit/lost+found; rm parbit/ok/2; out="$(pb update)"; rc=$?; chmod 755 parbit/lost+found
    check "a folder that never had protected files is not a problem" [ $rc -eq 0 ]
    check "and parity is still cleaned" [ ! -e .parbit/ok/2 ]
}

t_unreadable_file() { # no permission to read it: not checked, which is not "damaged"
    setup unreadable_file
    ((EUID)) || skip "root can read every file"
    rnd parbit/a.bin 50000; rnd parbit/b.bin 50000; pb update >/dev/null; chmod 000 parbit/a.bin
    local out rc j
    for j in 1 4; do
        pb config JOBS $j >/dev/null; out="$(pb repair)"; rc=$?
        check "rc 2 (JOBS=$j)" [ $rc -eq 2 ]; check "says why" has "$out" "NOT CHECKED, no permission to read it: a.bin"
        check "not called damaged" has "$out" "1 intact, 0 repaired, 0 damaged, 0 unrecoverable, 1 not checked"
    done
    touch parbit/a.bin; out="$(pb update)"; chmod 644 parbit/a.bin
    check "a new time that can't be checked: parity kept" has "$out" "parity kept"; check "still protected" [ -f .parbit/a.bin/.parbit-meta ]
}

t_no_space_for_copy() { # a moved file, no hard links, old name taken: par2 needs a copy, but the disk is full
    setup no_space_for_copy
    fake ln 'exit 1'
    rnd parbit/a.bin 50000; pb update >/dev/null; mv parbit/a.bin parbit/b.bin; pb update >/dev/null; rnd parbit/a.bin 1000; pb update >/dev/null
    fake cp 'echo "no space left" >&2; exit 1'
    local out rc; out="$(pb verify)"; rc=$?
    check "rc 2" [ $rc -eq 2 ]; check "not called damaged" has "$out" "1 intact, 0 repaired, 0 damaged, 0 unrecoverable, 1 not checked"
}

t_repair_power_loss() { # killed while writing the repaired file: nothing is lost, repair can finish
    setup repair_power_loss
    rnd parbit/a.bin 3000000; chmod 440 parbit/a.bin; cp parbit/a.bin ref; pb update >/dev/null
    chmod u+w parbit/a.bin; rot parbit/a.bin 100; rot parbit/a.bin 2900000; chmod 440 parbit/a.bin
    fake cat 'if [[ "$2" == *.parbit.alias/* ]]; then head -c 1000000 -- "$2"; kill -9 "$MAIN" $PPID; exit 1; fi; exec "$REAL" "$@"'
    sed -i '2i export MAIN=$$' parbit.sh
    pb repair >/dev/null 2>&1; rm -r bin
    check "size unchanged" [ "$(stat -c %s parbit/a.bin)" = 3000000 ]; check "half written" bash -c '! cmp -s parbit/a.bin ref'
    local out; out="$(pb update)"
    check "reported" has "$out" "was interrupted"; check "not taken for an edit" has "$out" "0 new, 0 refreshed"
    pb repair >/dev/null; check "repair finishes the job" cmp -s parbit/a.bin ref
    check "mode kept" [ "$(stat -c %a parbit/a.bin)" = 440 ]; check "nothing left behind" [ ! -e .parbit.repairing ]
}

t_edited_after_power_loss() { # the user replaced the half-written file before the next run
    setup edited_after_power_loss
    rnd parbit/a.bin 100000; pb update >/dev/null; rnd parbit/a.bin 100000; cp parbit/a.bin new
    printf '%s\0%s\0%s\0' a.bin "$(date -d '2 days ago' +%s.%N)" 644 >.parbit.repairing; touch -d '1 hour ago' .parbit.repairing
    local out; out="$(pb update)"; check "taken for an edit" has "$out" "refreshed: a.bin"
    pb repair >/dev/null; check "left as it is" cmp -s parbit/a.bin new; check "marker removed" [ ! -e .parbit.repairing ]
}

t_repair_ctrl_c() { # Ctrl+C while writing the repaired file: the write is completed first
    setup repair_ctrl_c
    command -v python3 >/dev/null || skip "no Python"
    rnd parbit/a.bin 3000000; cp parbit/a.bin ref; pb update >/dev/null; rot parbit/a.bin 100; rot parbit/a.bin 2900000
    fake cat 'if [[ "$2" == *.parbit.alias/* ]]; then head -c 1000000 -- "$2"; : >writing; sleep 1; tail -c +1000001 -- "$2"; else exec "$REAL" "$@"; fi'
    python3 - <<'EOF'
import os, signal, subprocess, time
signal.signal(signal.SIGINT, signal.default_int_handler)   # background jobs of a script ignore it
p = subprocess.Popen(["./parbit.sh", "repair"], stdin=subprocess.DEVNULL, stdout=open("out", "w"), stderr=subprocess.STDOUT, start_new_session=True)
for _ in range(1200):
    if os.path.exists("writing"): break
    time.sleep(0.05)
else: print("    FAIL: the writing never started")
os.killpg(p.pid, signal.SIGINT); print(p.wait())
EOF
    check "stopped" grep -q Interrupted out; check "file complete" cmp -s parbit/a.bin ref
    rm -r bin; local out; out="$(pb verify)"; check "intact" has "$out" "1 intact"
}

t_repair_readonly_file() {
    setup repair_readonly_file
    rnd parbit/a.jpg 100000; cp parbit/a.jpg ref; pb update >/dev/null; rot parbit/a.jpg 5000; chmod 444 parbit/a.jpg
    pb repair >/dev/null; check "rc 0" [ $? -eq 0 ]; check "repaired" cmp -s parbit/a.jpg ref
    check "still read-only" [ "$(stat -c %a parbit/a.jpg)" = 444 ]
}

t_edited_during_check() { # a file saved while a scheduled run reads it must never be put back
    setup edited_during_check
    rnd parbit/doc 400000; pb update >/dev/null
    fake par2 'if [[ "$1" == verify && ! -e edited ]]; then : >'"$T"'/edited; printf NEW | dd of='"$T"'/parbit/doc bs=1 seek=5000 conv=notrunc status=none; fi; exec "$REAL" "$@"'
    local out; out="$(pb auto)"
    check "not repaired" hasnt "$out" "REPAIRED"; check "the edit is still there" [ "$(dd if=parbit/doc bs=1 skip=5000 count=3 status=none)" = NEW ]
    check "said so" has "$out" "modified during the check"
}
t_edited_during_repair() {
    setup edited_during_repair
    rnd parbit/doc 400000; pb update >/dev/null; rot parbit/doc 9000
    fake par2 'if [[ "$1" == repair ]]; then "$REAL" "$@"; rc=$?; printf NEW | dd of='"$T"'/parbit/doc bs=1 seek=5000 conv=notrunc status=none; exit $rc; fi; exec "$REAL" "$@"'
    local out rc; out="$(pb repair)"; rc=$?
    check "rc 1, still repairable (rc $rc)" [ $rc -eq 1 ]; check "the edit is still there" [ "$(dd if=parbit/doc bs=1 skip=5000 count=3 status=none)" = NEW ]
}

t_auto() { # scheduled runs: protect, repair, and always keep what a repair replaces
    setup auto
    rnd parbit/a.bin 100000; rnd parbit/b.bin 100000; cp parbit/a.bin ref; pb update >/dev/null
    rot parbit/a.bin 500; cp parbit/a.bin before; rnd parbit/c.bin 1000
    local out rc; out="$(pb auto)"; rc=$?
    check "rc 0" [ $rc -eq 0 ]; check "new file protected" has "$out" "protected: c.bin"; check "repaired" cmp -s parbit/a.bin ref
    check "replaced version kept" cmp -s "$(find .parbit-quarantine -name a.bin.damaged | head -1)" before
    rot parbit/a.bin 500; local t; t="$(mtime parbit/a.bin)"; touch -m -d "@$(( ${t%.*} + 7200 )).${t#*.}" parbit/a.bin
    pb auto >/dev/null; check "damage found by update and then repaired: rc 0" [ $? -eq 0 ]
    pb config AUTO_REPAIR no >/dev/null; rot parbit/a.bin 500; pb auto >/dev/null; check "AUTO_REPAIR=no only reports: rc 1" [ $? -eq 1 ]
}

t_parity_damaged() { # the parity can rot too
    setup parity_damaged
    rnd parbit/a.bin 100000; cp parbit/a.bin ref; pb update >/dev/null
    rot "$(ls .parbit/a.bin/data.vol*)" 3000 64
    local out rc; out="$(pb verify)"; rc=$?
    check "verify rc 1" [ $rc -eq 1 ]; check "reported" has "$out" "PARITY DAMAGED (the file is intact): a.bin"
    pb config JOBS 4 >/dev/null; rnd parbit/b.bin 1000; pb update >/dev/null
    out="$(pb verify)"; check "also with JOBS" has "$out" "1 with damaged parity"
    out="$(pb repair)"; rc=$?; check "rebuilt, rc 0" [ $rc -eq 0 ]; check "says so" has "$out" "PARITY REBUILT: a.bin"
    out="$(pb verify)"; check "clean" has "$out" "2 intact, 0 repaired, 0 damaged, 0 unrecoverable"; check "no parity problem" hasnt "$out" "parity"
    rot parbit/a.bin 100; pb repair >/dev/null; check "the new parity works" cmp -s parbit/a.bin ref
}
t_parity_unusable() { # e.g. empty files after a power cut
    setup parity_unusable
    rnd parbit/a.bin 100000; pb update >/dev/null; for f in .parbit/a.bin/data*; do : >"$f"; done
    local out rc; out="$(pb verify)"; rc=$?; check "verify rc 1" [ $rc -eq 1 ]; check "reported" has "$out" "PARITY UNUSABLE"
    out="$(pb repair)"; rc=$?; check "rebuilt, rc 0" [ $rc -eq 0 ]
    out="$(pb verify)"; check "protected again" has "$out" "1 intact"
    rm .parbit/a.bin/data.par2; cp parbit/a.bin ref; rot parbit/a.bin 100
    pb repair >/dev/null; check "repaired without the index file" cmp -s parbit/a.bin ref
}

t_moved_without_links() { # exFAT, FAT: no hard links, so the file is renamed back during the check
    setup moved_without_links
    fake ln 'exit 1'
    mkdir parbit/x; rnd parbit/x/a.bin 100000; cp parbit/x/a.bin ref; pb update >/dev/null
    mkdir parbit/y; mv parbit/x/a.bin parbit/y/b.bin; rmdir parbit/x; pb update >/dev/null
    local out; out="$(pb verify)"; check "intact" has "$out" "1 intact"; check "file in place" [ -f parbit/y/b.bin ]
    check "old folder not left behind" [ ! -e parbit/x ]; check "no journal left" [ ! -e .parbit.journal ]
    rot parbit/y/b.bin 4000; pb repair >/dev/null; check "repaired" cmp -s parbit/y/b.bin ref
    rnd parbit/x 500; pb update >/dev/null          # the old folder's name is now a file
    out="$(pb verify)"; check "old path blocked: still checked" has "$out" "2 intact"
}
t_recreated_during_check() { # a program saves a new file under the name being checked (no hard links)
    setup recreated_during_check
    fake ln 'exit 1'
    rnd parbit/old.bin 50000; pb update >/dev/null; mv parbit/old.bin parbit/new.bin; pb update >/dev/null; cp parbit/new.bin ref
    fake par2 '[[ "$1" == verify ]] && echo fresh >'"$T"'/parbit/new.bin; exec "$REAL" "$@"'
    local out; out="$(pb verify)"
    check "the new file is kept" [ "$(cat parbit/new.bin)" = fresh ]; check "the checked one too" cmp -s parbit/old.bin ref
    check "said so" has "$out" "created again during its check"
}
t_moved_readonly_folder() {
    setup moved_readonly_folder
    mkdir parbit/d; rnd parbit/a.bin 50000; pb update >/dev/null; mv parbit/a.bin parbit/d/b.bin; pb update >/dev/null
    chmod 555 parbit/d; local out; out="$(pb verify)"; chmod 755 parbit/d; check "intact" has "$out" "1 intact"
}

t_moved_equal_files() { # same size and time: the name tells them apart
    setup moved_equal_files
    mkdir parbit/old; for i in 1 2 3; do rnd parbit/old/$i.wav 30000; touch -d '2020-01-01' parbit/old/$i.wav; done; cp parbit/old/2.wav ref
    pb update >/dev/null; rot parbit/old/2.wav 100; mv parbit/old parbit/new
    local out; out="$(pb update)"; check "all three moved" has "$out" "0 new, 0 refreshed, 0 removed, 0 errors, 3 moved"
    pb repair >/dev/null; check "repaired with the old parity" cmp -s parbit/new/2.wav ref
}

t_moved_and_time_zone() { # renamed on a computer in another time zone, and damaged meanwhile
    setup moved_and_time_zone
    # (different sizes: two files written one after the other can get the same time)
    rnd parbit/a.bin 50000; rnd parbit/b.bin 40000; rnd parbit/c.bin 20000; cp parbit/a.bin ref; pb update >/dev/null
    local t n; rot parbit/a.bin 9000; mkdir parbit/new; mv parbit/a.bin parbit/new/x.bin; mv parbit/b.bin parbit/new/y.bin
    t="$(mtime parbit/c.bin)"; rnd parbit/new/z.bin 20000; touch -m -d "@$t" parbit/new/z.bin; rm parbit/c.bin   # another file, with the size and time of c.bin
    for n in x y z; do t="$(mtime parbit/new/$n.bin)"; touch -m -d "@$(( ${t%.*} - 32400 )).${t#*.}" parbit/new/$n.bin; done
    local out; out="$(pb update)"; check "moved, not new; the damage is seen" has "$out" "0 new, 1 refreshed, 0 removed, 0 errors, 3 moved, 1 re-dated, 1 damaged"
    pb repair >/dev/null; check "repaired with the old parity" cmp -s parbit/new/x.bin ref
    out="$(pb verify)"; check "all intact" has "$out" "3 intact"
}

t_other_file_system() { # copied to a drive that stores coarser times: damage must not become "correct" parity
    setup other_file_system
    local f t i=0
    for f in ntfs exfat fat edit ext3; do rnd parbit/$f.bin 50000; touch -d "2024-05-06 07:08:0$((i+=1)).123456789" parbit/$f.bin; cp parbit/$f.bin ref.$f; done
    pb update >/dev/null; for f in ntfs exfat fat ext3 edit; do rot parbit/$f.bin 9000; done
    touch -d "2024-05-06 07:08:01.123456700" parbit/ntfs.bin       # 100 ns
    touch -d "2024-05-06 09:08:02.120000000" parbit/exfat.bin      # 10 ms, and two hours of time zone
    touch -d "2024-05-06 07:08:04" parbit/fat.bin                  # 2 s, rounded up: counts as the same time
    touch -d "2024-05-06 07:08:05" parbit/ext3.bin                 # 1 s
    touch -d "2024-05-06 07:09:44.5" parbit/edit.bin               # a real edit
    local out; out="$(pb update)"; check "one edit, three damaged" has "$out" "1 refreshed, 0 removed, 0 errors, 3 damaged"
    pb repair >/dev/null; for f in ntfs exfat fat ext3; do check "$f repaired" cmp -s parbit/$f.bin ref.$f; done
}

t_two_systems() { # one exFAT drive: Windows stores even seconds, Linux hundredths; neither is an edit
    setup two_systems
    local f out day='2024-05-06 07:08'; mkdir ref
    for f in windows linux moved; do rnd parbit/$f.bin 50000; done
    touch -d "$day:02" parbit/windows.bin; touch -d "$day:04.63" parbit/linux.bin; touch -d "$day:07.63" parbit/moved.bin
    cp parbit/* ref; pb update >/dev/null; for f in windows linux moved; do rot parbit/$f.bin 9000; done
    touch -d "$day:02.63" parbit/windows.bin                                        # protected on Windows, now on Linux
    touch -d "$day:04" parbit/linux.bin                                             # protected on Linux, now on Windows
    mv parbit/moved.bin "parbit/new name.bin"; touch -d "$day:06" "parbit/new name.bin"   # and renamed there
    out="$(pb update)"; check "no edits, one move" has "$out" "0 new, 0 refreshed, 0 removed, 0 errors, 1 moved, 1 damaged"
    pb repair >/dev/null; for f in windows linux; do check "$f repaired" cmp -s parbit/$f.bin ref/$f.bin; done
    check "moved, and repaired" cmp -s "parbit/new name.bin" ref/moved.bin
    touch -d "$day:02" parbit/windows.bin; touch -d "$day:04.63" parbit/linux.bin
    out="$(pb verify)"; check "nothing to say on the way back" hasnt "$out" "timestamp"; check "all intact" has "$out" "3 intact"
}

t_case_rename() { # exFAT, FAT: a new case in a name is still the same file
    setup case_rename
    cat >inside.sh <<'EOF'
mount -t tmpfs -o casefold tmpfs mnt 2>/dev/null && mkdir mnt/p && chattr +F mnt/p 2>/dev/null || { echo "no case-insensitive tmpfs"; exit 9; }
cd mnt/p; cp "$1/parbit.sh" .; mkdir -p parbit/Foto; for i in 1 2 3 È; do head -c 2000$i /dev/urandom >parbit/Foto/IMG$i.JPG 2>/dev/null || head -c 9000 /dev/urandom >parbit/Foto/IMG$i.JPG; done
./parbit.sh update; mv parbit/Foto parbit/tmp; mv parbit/tmp parbit/foto; mv parbit/foto/IMG1.JPG parbit/x; mv parbit/x parbit/foto/img1.jpg; mv parbit/foto/IMGÈ.JPG parbit/x; mv parbit/x parbit/foto/imgè.JPG
echo ---; ./parbit.sh update; ./parbit.sh verify; ./parbit.sh verify parbit/foto/img1.jpg; echo "sets: $(find .parbit -name .parbit-meta | wc -l)"
# moved, then a new case; without hard links the check renames the file, and must give it back its present name
mkdir nolinks; printf '#!/bin/sh\nexit 1\n' >nolinks/ln; chmod +x nolinks/ln; mv parbit/foto/IMG3.JPG parbit/moved.jpg; ./parbit.sh update; mv parbit/moved.jpg parbit/x; mv parbit/x parbit/MOVED.jpg
PATH="$PWD/nolinks:$PATH" ./parbit.sh verify; echo "names: $(ls parbit | tr '\n' ' ')"
# lower case to upper case, and then deleted: nothing must be left behind
sets() { find .parbit -name .parbit-meta | wc -l; }; before=$(sets); mkdir parbit/basso; head -c 5000 /dev/urandom >parbit/basso/x.bin; ./parbit.sh update
mv parbit/basso parbit/x; mv parbit/x parbit/BASSO; ./parbit.sh update; with=$(sets); rm parbit/BASSO/x.bin; ./parbit.sh update; echo "upper case: $((with - before)) $(($(sets) - before))"
echo '*.JPG' >.parbitignore; ./parbit.sh update; echo "after ignoring *.JPG: $(find .parbit -name .parbit-meta | wc -l)"
EOF
    mkdir mnt; local out rc; out="$(unshare -rm bash inside.sh "$T" 2>&1 </dev/null)"; rc=$?
    ((rc)) && skip "no user namespaces or case-insensitive tmpfs"
    out="${out#*---}"
    check "nothing removed" has "$out" "0 new, 0 refreshed, 0 removed, 0 errors"; check "all still protected" has "$out" "sets: 4"
    check "all intact" has "$out" "Checked 4 files"; check "the new case stays" has "$out" "names: MOVED.jpg foto "
    check "kept, then removed with the file" has "$out" "upper case: 1 0"; check "found by its new name" has "$out" "Checked 1 file "
    check "ignore list applied" has "$out" "after ignoring *.JPG: 2"
}

t_readonly_drive() {
    setup readonly_drive
    rnd parbit/a.bin 1000; pb update >/dev/null
    local out; out="$(unshare -rm bash -c 'mount --bind . . && mount -o remount,ro,bind . && cd "$PWD" && ./parbit.sh auto; echo "rc $?"' 2>&1 </dev/null)"
    [[ "$out" == *"rc "* ]] || skip "no user namespaces"
    check "rc 3" has "$out" "rc 3"; check "says why" has "$out" "can't write in"
}

t_full_disk() { # what can't be written must not wipe what is there
    setup full_disk
    cat >inside.sh <<'EOF'
mount -t tmpfs -o size=1200k tmpfs mnt && cd mnt || { echo "no namespaces"; exit 9; }
cp "$1/parbit.sh" .; mkdir -p parbit/d; head -c 300000 /dev/urandom >parbit/a.bin; ./parbit.sh update; ./parbit.sh verify; ./parbit.sh config JOBS 3
mv parbit/a.bin parbit/d/b.bin; ./parbit.sh update; touch parbit/d/b.bin; dd if=/dev/zero of=fill bs=1k 2>/dev/null
./parbit.sh verify; ./parbit.sh config NOTIFY off; echo "config rc $?"; rm fill
grep -q first_update= .parbit.state && echo "state kept"; grep -q ^JOBS=3 .parbit.conf && echo "settings kept"; grep -qx name=a.bin .parbit/d/b.bin/.parbit-meta && echo "meta kept"
EOF
    mkdir mnt; local out rc; out="$(unshare -rm bash inside.sh "$T" 2>&1 </dev/null)"; rc=$?
    ((rc == 9)) || [[ "$out" != *kept* && "$out" == *unshare* ]] && skip "no user namespaces"
    check "says it could not save" has "$out" "Not saved"; check "config rc 3" has "$out" "config rc 3"
    check "state kept" has "$out" "state kept"; check "settings kept" has "$out" "settings kept"; check "meta kept" has "$out" "meta kept"
}

t_linked_folders() { # parbit/ and .parbit/ may be links to folders elsewhere
    setup linked_folders
    rmdir parbit; mkdir data store; ln -s data parbit; ln -s store .parbit; rnd data/a.bin 50000; cp data/a.bin ref
    local out; out="$(pb update)"; check "protected" has "$out" "1 new"; rot data/a.bin 100
    out="$(pb repair)"; check "repaired" cmp -s data/a.bin ref; out="$(pb verify parbit/a.bin)"; check "by path" has "$out" "1 intact"
}

t_guard_all_gone() { # an empty parbit/ is a drive not mounted, even with few files
    setup guard_all_gone
    rnd parbit/a.bin 1000; rnd parbit/b.bin 1000; pb update >/dev/null; rm parbit/*
    local out; out="$(pb update)"; check "asks" has "$out" "missing from parbit/"; check "parity kept" [ "$(sets)" = 2 ]
    out="$(pb verify)"; check "nothing checked: not recorded as a verify" [ -z "$(grep last_verify= .parbit.state)" ]
}

t_quiet() {
    setup quiet
    rnd parbit/a.bin 100000; pb update >/dev/null; local out
    out="$(pb -q verify)"; check "silent when all is well" [ -z "$out" ]
    rot parbit/a.bin 500; out="$(pb -q verify)"; check "damage is shown" has "$out" "DAMAGED (repairable): a.bin"
    out="$(pb -q repair)"; check "so is a repair" has "$out" "REPAIRED: a.bin"
}

t_arguments() {
    setup arguments
    rnd parbit/a.bin 100000; rnd "parbit/-x" 1000; cp parbit/a.bin ref; pb update >/dev/null; rot parbit/a.bin 500; cp parbit/a.bin damaged
    local c; for c in "-n repair" "-n auto" "-n reset -y" "update --rebiuld" "update parbit/a.bin" "status now" "--foo" "nonsense" "reset all" "verify parbit/nothing"; do
        pb $c >/dev/null; check "'$c' refused" [ $? -eq 3 ]
    done
    check "nothing repaired" cmp -s parbit/a.bin damaged
    local out; out="$(pb verify -- parbit/-x)"; check "paths after --" has "$out" "1 intact"
    out="$(pb verify parbit/-x parbit/nope)"; check "says which path matched nothing" has "$out" "No protected file matches: nope"
    pb log >/dev/null; check "log rc 0" [ $? -eq 0 ]; out="$(pb -n)"; check "-n alone is a dry run" has "$out" "Dry run"
}

t_ignore_patterns() {
    setup ignore_patterns
    rnd "parbit/foto(1).jpg" 1000; rnd parbit/foto.jpg 1000; rnd parbit/a.tmp 1000; mkdir parbit/cache; rnd parbit/cache/x 1000; rnd parbit/b1 1000; rnd parbit/b2 1000
    printf '\xef\xbb\xbf*(1).jpg\r\n*.tmp\r\ncache/\r\nb[1]' >.parbitignore; pb update >/dev/null
    check "protects only the rest" [ "$(cd .parbit && echo *)" = "b2 foto.jpg" ]
}

t_config_file() {
    setup config_file
    rnd parbit/a.bin 1000; pb update >/dev/null
    PARBIT_REDUNDANCY=77 ./parbit.sh config NOTIFY off >/dev/null </dev/null
    check "PARBIT_REDUNDANCY is not saved" grep -q '^REDUNDANCY=20 ' .parbit.conf
    printf 'REDUNDANCY=30\nJOBS=2' >.parbit.conf; check "last line without a line break" [ "$(pb config JOBS)" = 2 ]
    pb config REDUNDANCY 010 >/dev/null; check "010 refused (octal for bash)" [ $? -eq 3 ]
    local out; out="$( exec 9>.parbit.lock; flock 9; ./parbit.sh -y config REDUNDANCY 40 </dev/null 2>&1 9>&- )"
    check "a rebuild from 'config' waits for the lock" has "$out" "another instance"
    out="$(pb -y config REDUNDANCY 40)"; check "and works" grep -qx r=40 .parbit/a.bin/.parbit-meta
}

t_old_dates() { # before 1970, with fractions of a second
    setup old_dates
    rnd parbit/a.bin 1000; touch -d '1965-03-04 05:06:07.25 UTC' parbit/a.bin; rnd parbit/b.bin 1000; touch -d '1970-01-01 UTC' parbit/b.bin
    pb update >/dev/null; local out; out="$(pb -n update)"; check "up to date" has "$out" "Everything is up to date"
    local t; t="$(mtime parbit/a.bin)"; rot parbit/a.bin 100; touch -m -d '1965-03-04 05:06:07.25 UTC' parbit/a.bin
    pb repair >/dev/null; check "time kept" [ "$(mtime parbit/a.bin)" = "$t" ]
}

t_menu() { # on a pseudo-terminal: "keys => expected on screen"
    setup menu
    command -v python3 >/dev/null || skip "no Python"
    rnd parbit/a.bin 100000; pb update >/dev/null; rot parbit/a.bin 500; cp parbit/a.bin damaged; rnd parbit/new.bin 1000
    local out; out="$(python3 - <<'EOF'
import os, pty, re, select, sys, time
def run(*steps):
    pid, fd = pty.fork()
    if pid == 0: os.environ.update(TERM="xterm", COLUMNS="100"); os.execv("./parbit.sh", ["./parbit.sh"])
    seen = ""
    def until(text, t=10):
        nonlocal seen
        end = time.time() + t
        while text not in seen:
            if time.time() > end: return False
            if select.select([fd], [], [], 0.1)[0]:
                try: seen += re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", os.read(fd, 65536).decode(errors="replace"))
                except OSError: return text in seen
        seen = seen[seen.index(text) + len(text):]; return True
    for keys, expect in steps:
        if keys: os.write(fd, keys)
        if not until(expect): print(f"    FAIL: after {keys!r} expected {expect!r}, got: {seen[-200:]!r}"); os.close(fd); return
    os.close(fd); os.waitpid(pid, 0)
top = (b"", "Quit")
run(top, (b"\x1b[A", "Quit"), (b"6", "Back"), (b"1", "(1-100)"), (b"abc\n", "Not a valid value"), (b" ", "Back"), (b"b", "Quit"))
run(top, (b"1", "Proceed? [Y/n]"), (b"\x04", "Cancelled"))
run(top, (b"9", "Press any key"), (b"\x1b[15~", "Quit"), (b"h", "Usage:"))    # F5 at the pause: not a "1"
run(top, (b"2", "Repair now? [Y/n]"), (b"n\n", "1 damaged"))
run(top, (b"5", "Path inside parbit/:"), (b"a.bin\n", "DAMAGED"), (b"", "Repair now? [Y/n]"), (b"y\n", "REPAIRED"))
EOF
)"
    [[ -z "$out" ]] || echo "$out"
    check "the only repair is the one accepted" bash -c '! cmp -s parbit/a.bin damaged'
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
    command -v python3 >/dev/null || skip "no Python"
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

FILTER="${1:-}" NAMES=()
for t in $(declare -F | awk '{print $3}' | grep '^t_'); do
    [[ "${t#t_}" == *"$FILTER"* ]] && NAMES+=("${t#t_}")
done
for t in "${NAMES[@]}"; do
    while (( $(jobs -rp | wc -l) >= $(nproc) )); do wait -n; done
    run_test "$t" &
done
wait
for t in "${NAMES[@]}"; do report "$t"; done
echo
echo "$PASS passed, $FAIL failed$( ((SKIP)) && echo ", $SKIP skipped")"
((FAIL)) && { printf '  %s\n' "${FAILED[@]}"; exit 1; }
exit 0
