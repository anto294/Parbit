#!/usr/bin/env bash
# parbit.sh — protect the files in the "parbit" folder next to this script with par2.
#
# Parity files live in ".parbit/", a hidden folder that mirrors "parbit/":
#   parbit/photos/a.jpg  ->  .parbit/photos/a.jpg/data.par2
#                            .parbit/photos/a.jpg/data.vol*.par2
#                            .parbit/photos/a.jpg/.parbit-meta   (size, mtime, redundancy)
#
# Run without arguments in a terminal for the interactive menu.
# Run `parbit.sh help` for all commands and options.
#
# Files next to the script:
#   .parbit.conf        settings (edited via the menu or `parbit.sh config`)
#   .parbitignore       patterns of files not to protect
#   .parbit.log         activity log
#   .parbit.state       time and result of the last update/verify
#   .parbit-quarantine  damaged copies kept after repair (if KEEP_DAMAGED=yes)
#
# Exit codes: 0 all good, 1 damaged but repairable files found,
#             2 unrecoverable files or par2 errors, 3 usage/setup error.

set -uo pipefail
shopt -s nullglob

# Numbers with a dot whatever the locale (stat would print "1795725586,6083…" in
# e.g. Italian), keeping the rest of the locale for UTF-8 file names.
if [[ -n "${LC_ALL:-}" ]]; then export LANG="$LC_ALL"; unset LC_ALL; fi
export LC_NUMERIC=C

VERSION="2.1.2"
SCRIPT="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="${SCRIPT%/*}"
DATA="$SCRIPT_DIR/parbit"
STORE="$SCRIPT_DIR/.parbit"
TMP="$SCRIPT_DIR/.parbit.tmp"
LOG="$SCRIPT_DIR/.parbit.log"
LOCK="$SCRIPT_DIR/.parbit.lock"
CONF="$SCRIPT_DIR/.parbit.conf"
IGNORE_FILE="$SCRIPT_DIR/.parbitignore"
STATE="$SCRIPT_DIR/.parbit.state"
QUAR="$SCRIPT_DIR/.parbit-quarantine"
META=".parbit-meta"
PAR="data.par2"
UNIT="parbit-$(printf '%s' "$SCRIPT_DIR" | md5sum | cut -c1-8)"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

# ---------------------------------------------------------------- settings

REDUNDANCY=20        # % of recovery data per file
NOTIFY=problems      # all | problems | off
KEEP_DAMAGED=no      # yes: move damaged copies to .parbit-quarantine instead of deleting
AUTO_REPAIR=yes      # yes: scheduled runs repair; no: they only verify and notify
DELETE_GUARD=50      # ask before dropping parity if >= this % of protected files vanished
VERIFY_REMIND=180    # warn when the last full verify is older than this many days (0 = off)
JOBS=1               # files verified in parallel (more helps on SSDs with many small files)
LOG_MAX=1048576      # rotate .parbit.log to .parbit.log.1 above this many bytes

CONF_KEYS=(REDUNDANCY NOTIFY KEEP_DAMAGED AUTO_REPAIR DELETE_GUARD VERIFY_REMIND JOBS)

valid() { # key value
    case "$1" in
        REDUNDANCY)   [[ "$2" =~ ^[0-9]+$ ]] && (( $2 >= 1 && $2 <= 100 )) ;;
        DELETE_GUARD) [[ "$2" =~ ^[0-9]+$ ]] && (( $2 >= 1 && $2 <= 100 )) ;;
        VERIFY_REMIND) [[ "$2" =~ ^[0-9]+$ ]] && (( $2 <= 3650 )) ;;
        JOBS)         [[ "$2" =~ ^[0-9]+$ ]] && (( $2 >= 1 && $2 <= 64 )) ;;
        NOTIFY)       [[ "$2" == all || "$2" == problems || "$2" == off ]] ;;
        KEEP_DAMAGED|AUTO_REPAIR) [[ "$2" == yes || "$2" == no ]] ;;
        *) return 1 ;;
    esac
}

load_config() {
    local k v
    if [[ -f "$CONF" ]]; then
        while IFS='=' read -r k v; do
            v="${v%%#*}"
            k="${k//[[:space:]]/}"; v="${v//[[:space:]]/}"
            [[ -z "$k" || "$k" == \#* ]] && continue
            k="${k^^}"
            valid "$k" "$v" && printf -v "$k" '%s' "$v"
        done <"$CONF"
    fi
    [[ -n "${PARBIT_REDUNDANCY:-}" ]] && valid REDUNDANCY "$PARBIT_REDUNDANCY" && REDUNDANCY="$PARBIT_REDUNDANCY"
}

save_config() {
    {
        echo "# parbit settings — edit with: parbit.sh / parbit.bat config <key> <value>"
        echo "REDUNDANCY=$REDUNDANCY      # % recovery data per file (1-100)"
        echo "NOTIFY=$NOTIFY              # all | problems | off"
        echo "KEEP_DAMAGED=$KEEP_DAMAGED  # yes | no"
        echo "AUTO_REPAIR=$AUTO_REPAIR    # yes | no (scheduled runs)"
        echo "DELETE_GUARD=$DELETE_GUARD  # % of vanished files that triggers the guard"
        echo "VERIFY_REMIND=$VERIFY_REMIND  # days between full verifies before a reminder (0 = off)"
        echo "JOBS=$JOBS                  # files verified in parallel (1-64)"
    } >"$CONF"
}

IGNORES=()
load_ignore() {
    local line
    IGNORES=()
    [[ -f "$IGNORE_FILE" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        IGNORES+=("${line%/}")
    done <"$IGNORE_FILE"
}

# gitignore-like: "*.tmp" matches the name at any depth, "cache" also matches
# everything below a folder called cache, "a/b/*.iso" matches the full path.
is_ignored() { # rel
    local p
    for p in "${IGNORES[@]}"; do
        # shellcheck disable=SC2053
        [[ "$1" == $p || "$1" == $p/* || "${1##*/}" == $p || "$1" == */$p/* ]] && return 0
    done
    return 1
}

# ---------------------------------------------------------------- output helpers

ASSUME_YES=0 DRY_RUN=0 QUIET=0 VERBOSE=0 COLOR=1 IN_MENU=0
IS_TTY=0; [[ -t 0 && -t 1 ]] && IS_TTY=1

init_colors() {
    if ((COLOR)) && [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
        B=$'\e[1m' D=$'\e[2m' RED=$'\e[31m' GRN=$'\e[32m' YEL=$'\e[33m' CYN=$'\e[36m' N=$'\e[0m'
    else
        B='' D='' RED='' GRN='' YEL='' CYN='' N=''
    fi
}

PROGRESS_ON=0
clear_progress() { ((PROGRESS_ON)) && printf '\r\e[K'; PROGRESS_ON=0; }
progress() { # i n label
    ((QUIET)) || [[ ! -t 1 ]] && return 0
    local cols=${COLUMNS:-$(tput cols 2>/dev/null || echo 80)} w=20 fill label="$3"
    fill=$(( $1 * w / ($2 > 0 ? $2 : 1) ))
    local bar; printf -v bar '%*s' "$fill" ''; bar="${bar// /#}"
    printf -v bar '%-*s' "$w" "$bar"
    local head; printf -v head '[%s] %d/%d ' "$bar" "$1" "$2"
    local room=$(( cols - ${#head} - 1 ))
    (( room < 5 )) && room=5
    (( ${#label} > room )) && label="…${label: -$((room - 1))}"
    printf '\r\e[K%s%s%s%s' "$D" "$head" "$label" "$N"
    PROGRESS_ON=1
}

say()  { clear_progress; ((QUIET)) || printf '%s\n' "$*"; }
warn() { clear_progress; printf '%s\n' "$*"; }   # always shown
log()  { printf '%s  %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }
rotate_log() { # keep one old log, .parbit.log.1
    [[ -f "$LOG" ]] && (( $(stat -c %s -- "$LOG") > LOG_MAX )) && mv -f -- "$LOG" "$LOG.1"
    return 0
}
die()  { clear_progress; printf '%sparbit:%s %s\n' "$RED" "$N" "$*" >&2; exit 3; }

ask() { # question default(y|n) -> 0 yes, 1 no
    local q="$1" def="${2:-n}" r
    ((ASSUME_YES)) && return 0
    if ((! IS_TTY)); then [[ "$def" == y ]]; return; fi
    clear_progress
    if [[ "$def" == y ]]; then read -r -p "$q [Y/n] " r </dev/tty; [[ -z "$r" || "$r" =~ ^[yY] ]]
    else                       read -r -p "$q [y/N] " r </dev/tty; [[ "$r" =~ ^[yY] ]]; fi
}

pause() { ((IN_MENU)) && { printf '\n%sPress any key to continue…%s' "$D" "$N"; read -rsn1 </dev/tty; echo; }; return 0; }

plural() { if (( $1 == 1 )); then printf '%d %s' "$1" "$2"; else printf '%d %ss' "$1" "$2"; fi; }   # n word
human() { numfmt --to=iec --suffix=B --format='%.1f' "${1:-0}" 2>/dev/null || echo "${1:-0}B"; }
dir_bytes() { [[ -d "$1" ]] && du -sb -- "$1" 2>/dev/null | cut -f1 || echo 0; }

notify() { # kind(info|problem) title body
    if [[ "$NOTIFY" == off || ( "$NOTIFY" == problems && "$1" == info ) ]]; then
        log "NOTIFY (not shown): $2 — ${3//$'\n'/ | }"; return 0
    fi
    log "NOTIFY: $2 — ${3//$'\n'/ | }"
    command -v notify-send >/dev/null || return 0
    [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" || -S "${XDG_RUNTIME_DIR:-/nonexistent}/bus" ]] || return 0
    local urg=normal; [[ "$1" == problem ]] && urg=critical
    notify-send -a parbit -i drive-harddisk -u "$urg" "$2" "$3" 2>/dev/null || true
}

short_list() { # up to 5 items
    local n=0 r
    for r in "$@"; do ((n++ < 5)) && printf '• %s\n' "$r"; done
    (($# > 5)) && printf '… and %d more\n' $(($# - 5))
    return 0
}

state_set() { # key value
    local tmp="$STATE.new"
    { [[ -f "$STATE" ]] && grep -v "^$1=" "$STATE"; printf '%s=%s\n' "$1" "$2"; } >"$tmp"
    mv -f -- "$tmp" "$STATE"
}
state_get() { [[ -f "$STATE" ]] && grep -m1 "^$1=" "$STATE" | cut -d= -f2-; }

# "2026-05-01 10:00 (208 days ago)", in yellow with a reminder when overdue
verify_age() {
    local lv days; lv="$(state_get last_verify || true)"
    if [[ -z "$lv" ]]; then
        if verify_overdue; then printf '%snever — time for a verify%s' "$YEL" "$N"; else printf 'never'; fi
        return 0
    fi
    days=$(( ( $(date +%s) - $(date -d "$lv" +%s) ) / 86400 ))
    if ((VERIFY_REMIND && days >= VERIFY_REMIND)); then
        printf '%s%s (%d days ago) — time for a verify%s' "$YEL" "$lv" "$days" "$N"
    else
        printf '%s (%d days ago)' "$lv" "$days"
    fi
}
VERIFY_DAYS=0
verify_overdue() { # true if a reminder is due; counts from the first update if never verified
    local ref; ((VERIFY_REMIND)) && [[ -d "$STORE" ]] || return 1
    ref="$(state_get last_verify || state_get first_update || true)"
    [[ -n "$ref" ]] || return 1
    VERIFY_DAYS=$(( ( $(date +%s) - $(date -d "$ref" +%s) ) / 86400 ))
    (( VERIFY_DAYS >= VERIFY_REMIND ))
}

# ---------------------------------------------------------------- scanning

file_state() { stat -c '%s %.9Y' -- "$1"; }   # "size mtime"

# par2 refuses parity paths containing wildcards (*, ?), so it always runs from
# inside the parity folder with the relative name "data.par2".
par2_in() { # dir par2-args...
    local dir="$1"; shift
    ( cd -- "$dir" && par2 "$@" </dev/null )
}

# par2 also expands wildcards in data file names (a file called "*" would pull
# in its neighbours) and ignores symlinks. For such paths par2 works on a hard
# link (or a copy, across filesystems) in a scratch folder; the meta file records
# this with "alias=1" (par2's base folder is then the scratch folder).
ALIAS_DIR="$SCRIPT_DIR/.parbit.alias"
needs_alias() { [[ "$1" == *[*?]* ]]; }
make_alias() { # file name-inside-scratch-folder
    local p="$ALIAS_DIR/$2"
    rm -rf -- "$ALIAS_DIR"; mkdir -p -- "${p%/*}"
    ln -- "$1" "$p" 2>/dev/null || cp -p -- "$1" "$p"
}
# par2 base folder and target when creating parity: P2_BASE, P2_TARGET
create_target() { # file alias(0|1)
    if (( $2 )); then make_alias "$1" file; P2_BASE="$ALIAS_DIR"; P2_TARGET="$ALIAS_DIR/file"
    else P2_BASE="$DATA"; P2_TARGET="$1"; fi
}

# A parity set remembers the name its file had when it was protected. When a
# file is moved/renamed, update only moves its parity folder (instant, and the
# parity stays the original one, so no damage can be baked in) and records the
# old name as "name=" in the meta file. To verify/repair, par2 must find the file
# under that name: it is renamed back for the duration of the check (same
# filesystem, instant) and returned right after. The journal puts it back even
# if the run is interrupted. If the old name is now taken by another file, a
# scratch link/copy is used instead.
JOURNAL="$SCRIPT_DIR/.parbit.journal"
ATTACH_MODE='' ATTACH_REL='' ATTACH_DIRS=()
attach() { # rel -> P2_BASE, P2_TARGET
    local rel="$1" f="$DATA/$1" name dst p
    meta_get "$STORE/$rel"
    ATTACH_REL="$rel" ATTACH_DIRS=()
    if (( M_ALIAS )); then
        name="${M_NAME:-file}"; make_alias "$f" "$name"
        P2_BASE="$ALIAS_DIR"; P2_TARGET="$ALIAS_DIR/$name"; ATTACH_MODE=alias
        return 0
    fi
    name="${M_NAME:-$rel}"; dst="$DATA/$name"
    if [[ "$name" == "$rel" ]]; then
        P2_BASE="$DATA"; P2_TARGET="$f"; ATTACH_MODE=direct
    elif [[ ! -e "$dst" && ! -L "$dst" ]]; then
        p="${dst%/*}"
        while [[ ! -d "$p" ]]; do ATTACH_DIRS+=("$p"); p="${p%/*}"; done   # deepest first
        mkdir -p -- "${dst%/*}"
        printf '%s\0%s\0' "$name" "$rel" >"$JOURNAL"
        mv -- "$f" "$dst"
        P2_BASE="$DATA"; P2_TARGET="$dst"; ATTACH_MODE=renamed
    else
        make_alias "$f" "$name"
        P2_BASE="$ALIAS_DIR"; P2_TARGET="$ALIAS_DIR/$name"; ATTACH_MODE=alias
    fi
}
detach() {
    local d
    case "$ATTACH_MODE" in
        renamed)
            mv -- "$P2_TARGET" "$DATA/$ATTACH_REL"
            for d in "${ATTACH_DIRS[@]}"; do rmdir -- "$d" 2>/dev/null; done
            rm -f -- "$JOURNAL" ;;
        alias)
            rm -rf -- "$ALIAS_DIR" ;;
    esac
    ATTACH_MODE=''
}
# Put back a file left under its old name by an interrupted run.
recover_journal() {
    [[ -f "$JOURNAL" ]] || return 0
    local name rel p
    while IFS= read -r -d '' name && IFS= read -r -d '' rel; do
        if [[ -e "$DATA/$name" && ! -e "$DATA/$rel" ]]; then
            p="$DATA/$rel"; mkdir -p -- "${p%/*}"
            mv -- "$DATA/$name" "$p"
            p="$DATA/$name"; p="${p%/*}"
            while [[ "$p" != "$DATA" ]] && rmdir -- "$p" 2>/dev/null; do p="${p%/*}"; done
            warn "${YEL}Restored${N} $rel (left under its old name by an interrupted run)."
            log "journal: restored $rel"
        fi
    done <"$JOURNAL"
    rm -f -- "$JOURNAL"
}

# par2 always splits a file into ~2000 blocks: tiny blocks make the parity of
# small files many times bigger than the files. Pick the block size instead:
# 4 KiB blocks (at least 10 per file) up to ~8 MB files, 2000 blocks above.
par2_sizing() { # size -> PAR2_OPTS
    local s="$1" bs small blocks rc
    bs=$(( (s + 1999) / 2000 ))
    small=$(( (s + 9) / 10 )); (( small > 4096 )) && small=4096
    (( bs < small )) && bs=$small
    bs=$(( (bs + 3) / 4 * 4 )); (( bs < 4 )) && bs=4
    blocks=$(( (s + bs - 1) / bs ))
    rc=$(( (blocks * REDUNDANCY + 99) / 100 )); (( rc < 1 )) && rc=1
    PAR2_OPTS=(-s"$bs" -c"$rc" -n1)
}

# .parbit-meta: "size mtime", "r=<redundancy>", "alias=0|1", optional "name=<name in the parity set>"
meta_get() { # parity_dir -> M_STATE, M_R, M_ALIAS, M_NAME
    M_STATE='' M_R='' M_ALIAS='' M_NAME=''
    [[ -f "$1/$META" ]] || return 1
    { IFS= read -r M_STATE; IFS= read -r M_R || true; IFS= read -r M_ALIAS || true
      IFS= read -r M_NAME || true; } <"$1/$META"
    M_R="${M_R#r=}"; M_ALIAS="${M_ALIAS#alias=}"; M_ALIAS="${M_ALIAS:-0}"; M_NAME="${M_NAME#name=}"
    return 0
}
meta_write() { # parity_dir state redundancy alias [name]
    { printf '%s\nr=%s\nalias=%s\n' "$2" "$3" "$4"; [[ -n "${5:-}" ]] && printf 'name=%s\n' "$5"; } >"$1/$META"
}

# The content was checked and is intact: only record the new size/mtime.
meta_restamp() { # parity_dir new_state
    meta_get "$1"
    meta_write "$1" "$2" "$M_R" "$M_ALIAS" "$M_NAME"
}

# Same size, mtime moved by a whole number of quarter hours with the same
# sub-second part: a time-zone/DST shift (exFAT/FAT drives used on another OS),
# not an edit.
tz_shift() { # old_state new_state
    local ot="${1#* }" nt="${2#* }" d
    [[ "${1%% *}" == "${2%% *}" && "${ot#*.}" == "${nt#*.}" ]] || return 1
    d=$(( ${nt%.*} - ${ot%.*} )); (( d < 0 )) && d=$(( -d ))
    (( d > 0 && d % 900 == 0 && d <= 26 * 3600 ))
}

# par2 verify of one protected file; returns par2's exit code, output in CHECK_OUT
CHECK_OUT=''
par2_check() { # rel
    local rc
    attach "$1"
    CHECK_OUT="$(par2_in "$STORE/$1" verify -q -q -B "$P2_BASE" "$PAR" 2>&1)"; rc=$?
    detach
    return $rc
}

# Relative paths (NUL-separated) of protected files = folders holding a .parbit-meta.
list_protected() {
    [[ -d "$STORE" ]] || return 0
    find "$STORE" -type f -name "$META" -print0 | sort -z |
        while IFS= read -r -d '' m; do
            m="${m%/*}"; printf '%s\0' "${m#"$STORE"/}"
        done
}

# Compare parbit/ with .parbit/. Fills:
#   NEW (unprotected) MOD (edited since protected) DEL (parity of vanished files)
#   DROP (parity of files still there but no longer protected: ignored, emptied,
#         replaced by a symlink, unsupported name)
#   MOV_FROM/MOV_TO (moved or renamed: a vanished and a new file with the same size+mtime)
#   STALE_R (protected with a different redundancy) BADNAME (names with a newline)
#   UNCH IGNORED EMPTY DATA_BYTES
scan() {
    NEW=() MOD=() DEL=() DROP=() MOV_FROM=() MOV_TO=() STALE_R=() BADNAME=()
    UNCH=0 IGNORED=0 EMPTY=0 DATA_BYTES=0
    local -A seen=() newst=()
    local rec rel st size t frac
    load_ignore
    # a single find for the whole tree (one stat per file would mean two forks
    # per file); "-type f" already leaves out symlinks. The mtime is brought to
    # the format of file_state ("%.9Y": 9 decimals).
    while IFS= read -r -d '' rec; do
        size="${rec%% *}"; rec="${rec#* }"; t="${rec%% *}"; rel="${rec#* }"
        if is_ignored "$rel"; then ((IGNORED++)); continue; fi
        ((size)) || { ((EMPTY++)); continue; }
        if [[ "$rel" == *$'\n'* ]]; then BADNAME+=("$rel"); continue; fi
        seen["$rel"]=1
        t="${t/,/.}"; [[ "$t" == *.* ]] || t+=.0
        frac="${t#*.}000000000"; st="$size ${t%%.*}.${frac:0:9}"
        DATA_BYTES=$(( DATA_BYTES + size ))
        if ! meta_get "$STORE/$rel"; then NEW+=("$rel"); newst["$rel"]="$st"
        elif [[ "$st" != "$M_STATE" ]]; then MOD+=("$rel")
        else
            ((UNCH++))
            [[ "$M_R" != "$REDUNDANCY" ]] && STALE_R+=("$rel")
        fi
    done < <(find "$DATA" -type f -printf '%s %T@ %P\0' | sort -z)
    while IFS= read -r -d '' rel; do
        [[ -n "${seen["$rel"]+x}" ]] && continue
        if [[ -e "$DATA/$rel" || -L "$DATA/$rel" ]]; then DROP+=("$rel"); else DEL+=("$rel"); fi
    done < <(list_protected)

    # moves: pair vanished and new files by size+mtime, only when unambiguous
    ((${#DEL[@]} && ${#NEW[@]})) || return 0
    local -A delkey=() dcount=() ncount=() gone=() came=()
    local k
    for rel in "${DEL[@]}"; do
        meta_get "$STORE/$rel" || continue
        delkey["$M_STATE"]="$rel"; dcount["$M_STATE"]=$(( ${dcount["$M_STATE"]:-0} + 1 ))
    done
    for rel in "${NEW[@]}"; do k="${newst["$rel"]}"; ncount["$k"]=$(( ${ncount["$k"]:-0} + 1 )); done
    for rel in "${NEW[@]}"; do
        k="${newst["$rel"]}"
        [[ -n "${delkey["$k"]+x}" && "${dcount["$k"]}" == 1 && "${ncount["$k"]}" == 1 ]] || continue
        MOV_FROM+=("${delkey["$k"]}"); MOV_TO+=("$rel")
        gone["${delkey["$k"]}"]=1; came["$rel"]=1
    done
    ((${#MOV_TO[@]})) || return 0
    local keep=()
    for rel in "${NEW[@]}"; do [[ -n "${came["$rel"]+x}" ]] || keep+=("$rel"); done; NEW=("${keep[@]}")
    keep=()
    for rel in "${DEL[@]}"; do [[ -n "${gone["$rel"]+x}" ]] || keep+=("$rel"); done; DEL=("${keep[@]}")
    return 0
}

print_list() { # color symbol limit items...
    local c="$1" s="$2" lim="$3" n=0 r; shift 3
    for r in "$@"; do
        if ((lim && n >= lim)); then printf '    %s… and %d more (use -v to list all)%s\n' "$D" $(($# - n)) "$N"; break; fi
        printf '    %s%s%s %s\n' "$c" "$s" "$N" "$r"; ((n++))
    done
}

print_plan() { # show what update would do
    local lim=10; ((VERBOSE)) && lim=0
    if (( ${#BADNAME[@]} )); then
        warn "${YEL}${#BADNAME[@]} file(s) not protected: the name contains a line break${N} (rename to protect):"
        print_list "$YEL" '!' "$lim" "${BADNAME[@]}"
    fi
    if (( ${#NEW[@]} + ${#MOD[@]} + ${#DEL[@]} + ${#DROP[@]} + ${#MOV_TO[@]} == 0 )); then
        say "${GRN}Everything is up to date${N} ($UNCH files protected)."
        ((${#STALE_R[@]})) && say "${YEL}${#STALE_R[@]} files use a different redundancy than ${REDUNDANCY}%${N} — 'update --rebuild' to redo them."
        return 0
    fi
    ((${#NEW[@]})) && { say "${B}${#NEW[@]} new${N} file(s) to protect:"; print_list "$GRN" + "$lim" "${NEW[@]}"; }
    ((${#MOD[@]})) && { say "${B}${#MOD[@]} modified${N} file(s) to refresh:"; print_list "$YEL" '~' "$lim" "${MOD[@]}"; }
    ((${#DEL[@]})) && { say "${B}${#DEL[@]} deleted${N} file(s), parity to remove:"; print_list "$RED" - "$lim" "${DEL[@]}"; }
    ((${#DROP[@]})) && { say "${B}${#DROP[@]} no longer protected${N} (now ignored, empty or a link), parity to remove:"; print_list "$RED" - "$lim" "${DROP[@]}"; }
    if ((${#MOV_TO[@]})); then
        local mv=() j
        for j in "${!MOV_TO[@]}"; do mv+=("${MOV_FROM[j]}  →  ${MOV_TO[j]}"); done
        say "${B}${#MOV_TO[@]} moved/renamed${N} file(s), parity follows them (nothing to recompute):"
        print_list "$CYN" '→' "$lim" "${mv[@]}"
    fi
    return 0
}

# ---------------------------------------------------------------- update

cmd_update() { # [--rebuild]
    local rebuild=0 rel d f st i=0 errors=0 added=0 refreshed=0 removed=0 t0=$SECONDS skip_del=0
    [[ "${1:-}" == --rebuild ]] && rebuild=1
    scan

    if ((DRY_RUN)); then
        say "${CYN}Dry run — nothing will be changed.${N}"; print_plan
        ((rebuild && ${#STALE_R[@]})) && say "${#STALE_R[@]} file(s) would be rebuilt at ${REDUNDANCY}%."
        return 0
    fi
    if ((${#BADNAME[@]} && ! IN_MENU)); then
        warn "${YEL}${#BADNAME[@]} file(s) not protected: the name contains a line break${N} (rename to protect):"
        print_list "$YEL" '!' 10 "${BADNAME[@]}"
    fi
    if ((IN_MENU)); then
        print_plan
        (( ${#NEW[@]} + ${#MOD[@]} + ${#DEL[@]} + ${#DROP[@]} + ${#MOV_TO[@]} + (rebuild ? ${#STALE_R[@]} : 0) == 0 )) && return 0
        ask "Proceed?" y || { say "Cancelled."; return 0; }
    fi

    mkdir -p "$STORE"

    # moved/renamed files: move their parity folder, remember the name inside the set
    local moved=0 j from to dst name
    for j in "${!MOV_TO[@]}"; do
        from="${MOV_FROM[j]}" to="${MOV_TO[j]}" dst="$STORE/${MOV_TO[j]}"
        if [[ -e "$dst" ]]; then NEW+=("$to"); DEL+=("$from"); continue; fi   # mirror path busy: treat as new + deleted
        meta_get "$STORE/$from"
        if (( M_ALIAS )); then name="$M_NAME"
        else name="${M_NAME:-$from}"; [[ "$name" == "$to" ]] && name=''; fi   # back to its original name
        mkdir -p -- "${dst%/*}"
        mv -- "$STORE/$from" "$dst"
        meta_write "$dst" "$M_STATE" "$M_R" "$M_ALIAS" "$name"
        say "${CYN}→${N} moved: $from → $to"; log "moved: $from -> $to"
        ((moved++))
    done

    # 0) same size but new timestamp: check the content before rebuilding, so a
    #    time-zone shift or a "touch" doesn't bake existing damage into new parity
    local mod=() suspect=() restamped=0 old rc
    for rel in "${MOD[@]}"; do
        f="$DATA/$rel"; st="$(file_state "$f")" || continue
        meta_get "$STORE/$rel"; old="$M_STATE"
        if [[ "${st%% *}" == "${old%% *}" ]]; then
            progress "$((restamped + ${#suspect[@]} + 1))" "${#MOD[@]}" "checking $rel"
            par2_check "$rel"; rc=$?
            if ((rc == 0)); then
                meta_restamp "$STORE/$rel" "$st"
                say "${D}= timestamp changed, content intact: $rel${N}"; log "restamped: $rel"
                ((restamped++)); continue
            fi
            if ((rc == 1 || rc == 2)) && tz_shift "$old" "$st"; then
                warn "${RED}✘ DAMAGED${N} (timestamp shifted by a time zone, parity kept): $rel"
                log "damaged after time-zone shift, parity kept: $rel"
                suspect+=("$rel"); continue
            fi
        fi
        mod+=("$rel")
    done
    local todo=("${NEW[@]}" "${mod[@]}")

    # --rebuild: these files were not edited, so new parity must come from intact
    # content; a damaged one keeps its old parity (so it stays repairable)
    if ((rebuild)); then
        local n=0
        for rel in "${STALE_R[@]}"; do
            progress "$((++n))" "${#STALE_R[@]}" "checking $rel"
            par2_check "$rel"; rc=$?
            if ((rc == 0)); then todo+=("$rel"); continue; fi
            warn "${RED}✘ DAMAGED${N} (not rebuilt, old parity kept): $rel"
            log "damaged, not rebuilt, parity kept: $rel"
            suspect+=("$rel")
        done
        clear_progress
    fi

    # 1a) parity of files that are still there but no longer protected
    for rel in "${DROP[@]}"; do
        rm -rf -- "${STORE:?}/$rel"
        say "${RED}-${N} removed parity (no longer protected): $rel"; log "removed parity (no longer protected): $rel"
        ((removed++))
    done

    # 1b) parity of vanished files, with a guard against e.g. an unmounted drive
    if ((${#DEL[@]})); then
        local total=$(( UNCH + ${#MOD[@]} + ${#DEL[@]} + ${#DROP[@]} + moved )) pct
        pct=$(( ${#DEL[@]} * 100 / total ))
        if (( total >= 5 && pct >= DELETE_GUARD )); then
            warn "${RED}${B}Warning:${N} ${#DEL[@]} of $total protected files (${pct}%) are missing from parbit/."
            warn "Is the folder/drive mounted correctly?"
            if ! ask "Remove their parity anyway?" n; then
                skip_del=1
                warn "Parity of missing files kept. Run 'update -y' to remove it anyway."
                notify problem "parbit: ${#DEL[@]} files missing" "${pct}% of protected files vanished; parity was kept.
Run 'parbit.sh update -y' if the deletion was intended."
            fi
        fi
        if ((! skip_del)); then
            for rel in "${DEL[@]}"; do
                rm -rf -- "${STORE:?}/$rel"
                say "${RED}-${N} removed parity: $rel"; log "removed parity: $rel"
                ((removed++))
            done
        fi
    fi

    # leftovers of interrupted runs (parity without meta) and empty folders
    while IFS= read -r -d '' f; do
        d="${f%/*}"; [[ -f "$d/$META" ]] || rm -rf -- "$d"
    done < <(find "$STORE" -type f -name "$PAR" -print0)
    find "$STORE" -mindepth 1 -type d -empty -delete 2>/dev/null

    # 2) create parity for new / modified (/ rebuilt) files
    for rel in "${todo[@]}"; do
        ((i++)); progress "$i" "${#todo[@]}" "$rel"
        f="$DATA/$rel"; d="$STORE/$rel"
        [[ -f "$f" ]] || continue
        st="$(file_state "$f")" || continue
        local had=0; [[ -f "$d/$META" ]] && had=1

        # build in a temp folder, then swap in: an interrupted run never leaves half a set
        rm -rf -- "$TMP"; mkdir -p -- "$TMP"
        par2_sizing "${st%% *}"
        local alias=0; needs_alias "$f" && alias=1
        create_target "$f" "$alias"
        if par2_in "$TMP" create -q -q "${PAR2_OPTS[@]}" -B "$P2_BASE" "$PAR" "$P2_TARGET" >"$TMP/.out" 2>&1; then
            rm -rf -- "$TMP/.out" "$ALIAS_DIR"
            meta_write "$TMP" "$st" "$REDUNDANCY" "$alias"
            rm -rf -- "$d"; mkdir -p -- "${d%/*}"; mv -- "$TMP" "$d"
            if ((had)); then say "${YEL}~${N} refreshed: $rel"; log "refreshed: $rel"; ((refreshed++))
            else             say "${GRN}+${N} protected: $rel"; log "protected: $rel"; ((added++)); fi
        else
            warn "${RED}! ERROR${N} on $rel:"; sed 's/^/    /' "$TMP/.out"
            log "ERROR creating parity: $rel"
            ((errors++))
        fi
    done
    clear_progress
    rm -rf -- "$TMP" "$ALIAS_DIR"

    local summary="$added new, $refreshed refreshed, $removed removed, $errors errors"
    ((moved)) && summary+=", $moved moved"
    ((restamped)) && summary+=", $restamped re-dated"
    ((${#suspect[@]})) && summary+=", ${#suspect[@]} damaged"
    say "${B}Update:${N} $summary ($((SECONDS - t0))s)."
    if ((${#suspect[@]})); then
        warn "${YEL}Run 'repair' to fix the damaged file(s) listed above.${N}"
        notify problem "parbit: ${#suspect[@]} damaged file(s)" "Found during update, repairable with 'parbit.sh repair':
$(short_list "${suspect[@]}")"
    fi
    state_set last_update "$(date '+%F %T')"
    state_set last_update_result "$summary"
    [[ -n "$(state_get first_update || true)" ]] || state_set first_update "$(date '+%F %T')"
    verify_overdue && say "${YEL}Reminder:${N} no full verify for $VERIFY_DAYS days. Run 'verify' (or 'repair')."
    if ((errors)); then
        notify problem "parbit: update errors" "$errors file(s) could not be protected, see $LOG"
        return 2
    fi
    ((${#suspect[@]})) && return 1
    (( added + refreshed + removed + moved )) && notify info "parbit: update done" "$summary"
    return 0
}

# ---------------------------------------------------------------- verify / repair

REPAIR_OUT=''
# par2 writes a repaired file as a brand-new file (new inode, default
# permissions, hard links broken). So par2 repairs a scratch link to the file
# instead, and the result is written over the real file in place: owner,
# permissions, ACLs and hard links stay as they were.
repair_one() { # rel -> 0 repaired, 1 failed
    local rel="$1" f="$DATA/$1" d="$STORE/$1" name mt fixed
    local q; q="$QUAR/$(date +%Y%m%d-%H%M%S)/$rel"
    mt="$(stat -c %.9Y -- "$f")"   # current mtime (differs from meta after a time-zone shift)
    meta_get "$d"
    if (( M_ALIAS )); then name="${M_NAME:-file}"; else name="${M_NAME:-$rel}"; fi
    make_alias "$f" "$name"; fixed="$ALIAS_DIR/$name"

    if ! REPAIR_OUT="$(par2_in "$d" repair -q -q -B "$ALIAS_DIR" "$PAR" 2>&1)" || [[ ! -f "$fixed" ]]; then
        rm -rf -- "$ALIAS_DIR"; log "repair failed: $rel"; return 1
    fi
    if [[ ! "$fixed" -ef "$f" ]]; then   # still the same inode = par2 changed nothing
        if [[ "$KEEP_DAMAGED" == yes ]]; then mkdir -p -- "${q%/*}"; cp -p -- "$f" "$q.damaged"; fi
        if ! cat -- "$fixed" >"$f"; then
            # e.g. disk full: keep the repaired copy, the parity is still there too
            mkdir -p -- "${q%/*}"; mv -f -- "$fixed" "$q.repaired"
            REPAIR_OUT="could not write the repaired file over $f; repaired copy saved as $q.repaired"
            rm -rf -- "$ALIAS_DIR"; log "repair failed (write): $rel"; return 1
        fi
    fi
    rm -rf -- "$ALIAS_DIR"
    touch -m -d "@$mt" -- "$f"   # keep the file's mtime, so the next update has nothing to redo
    meta_restamp "$d" "$(file_state "$f")"
    log "repaired: $rel"
    return 0
}

# With JOBS > 1, verify in parallel the files par2 can check where they are
# (protected under their current name, no alias) and keep the exit codes.
declare -A PRE_RC=()
precheck() { # rels...
    PRE_RC=()
    ((JOBS > 1)) || return 0
    local rel rc list=() i=0
    for rel in "$@"; do
        [[ -f "$DATA/$rel" ]] && meta_get "$STORE/$rel" || continue
        (( ! M_ALIAS )) && [[ -z "$M_NAME" ]] && list+=("$rel")
    done
    ((${#list[@]} > 1)) || return 0
    while IFS=$'\t' read -r -d '' rc rel; do
        PRE_RC["$rel"]="$rc"; progress "$((++i))" "${#list[@]}" "$rel"
    done < <(printf '%s\0' "${list[@]}" | xargs -0 -n1 -P "$JOBS" bash -c '
        cd -- "$1/$3" 2>/dev/null || { printf "9\t%s\0" "$3"; exit 0; }
        par2 verify -q -q -B "$2" data.par2 </dev/null >/dev/null 2>&1
        printf "%s\t%s\0" "$?" "$3"' _ "$STORE" "$DATA")
    clear_progress
}

# Turn command-line paths into prefixes relative to parbit/
FILTERS=()
set_filters() {
    local a abs
    FILTERS=()
    for a in "$@"; do
        abs="$(realpath -m -- "$a")"
        if [[ "$abs" == "$DATA" ]]; then FILTERS=(); return
        elif [[ "$abs" == "$DATA"/* ]]; then FILTERS+=("${abs#"$DATA"/}")
        else a="${a#./}"; a="${a#parbit/}"; FILTERS+=("${a%/}"); fi
    done
}
matches_filter() {
    local p
    ((${#FILTERS[@]})) || return 0
    for p in "${FILTERS[@]}"; do [[ "$1" == "$p" || "$1" == "$p"/* ]] && return 0; done
    return 1
}

cmd_verify() { # mode(0 verify, 1 repair) [paths...]
    local do_repair="$1"; shift
    local ok=0 repaired=() damaged=() lost=() stale=0 missing=0
    local rel d f st rc out i=0 t0=$SECONDS bytes=0 targets=() all=()
    [[ -d "$STORE" ]] || { say "No parity yet: run 'update' first."; return 0; }
    set_filters "$@"
    mapfile -d '' all < <(list_protected)
    for rel in "${all[@]}"; do matches_filter "$rel" && targets+=("$rel"); done
    ((${#targets[@]})) || { say "No protected files match."; return 0; }
    precheck "${targets[@]}"

    for rel in "${targets[@]}"; do
        ((i++)); progress "$i" "${#targets[@]}" "$rel"
        d="$STORE/$rel"; f="$DATA/$rel"
        if [[ ! -e "$f" ]]; then
            say "${D}? deleted or moved (run update): $rel${N}"; ((missing++)); continue
        fi
        st="$(file_state "$f")"; meta_get "$d"
        local old="$M_STATE"
        if [[ "${st%% *}" != "${old%% *}" ]]; then
            # size changed = intentional edit, not corruption
            say "${D}~ modified since protected (run update): $rel${N}"; ((stale++)); continue
        fi
        bytes=$(( bytes + ${st%% *} ))
        local pre="${PRE_RC["$rel"]-}"
        if [[ "$pre" == [012] ]]; then rc=$pre; out=''
        else par2_check "$rel"; rc=$?; out="$CHECK_OUT"; fi

        if [[ "$st" != "$old" ]]; then
            # same size, new timestamp: time-zone shift, "touch", or a same-size edit
            if ((rc == 0)); then
                meta_restamp "$d" "$st"; log "restamped: $rel"
                say "${D}= timestamp changed, content intact: $rel${N}"; ((ok++)); continue
            elif ! tz_shift "$old" "$st"; then
                say "${D}~ modified since protected (run update): $rel${N}"; ((stale++))
                bytes=$(( bytes - ${st%% *} )); continue
            fi
            # shifted by a time zone and damaged: real damage, handled below
        fi

        case $rc in
            0) ((ok++)) ;;
            1)
                if ((do_repair)); then
                    if repair_one "$rel"; then say "${GRN}✓ REPAIRED:${N} $rel"; repaired+=("$rel")
                    else warn "${RED}✘ repair FAILED:${N} $rel"; printf '%s\n' "$REPAIR_OUT" | sed 's/^/    /'; lost+=("$rel"); fi
                else
                    say "${YEL}✘ DAMAGED (repairable):${N} $rel"; log "damaged (repairable): $rel"
                    damaged+=("$rel")
                fi ;;
            2)  warn "${RED}✘ DAMAGED (NOT repairable, too much damage):${N} $rel"; log "damaged, NOT repairable: $rel"
                lost+=("$rel") ;;
            *)  warn "${RED}! par2 error ($rc)${N} on $rel:"; printf '%s\n' "$out" | sed 's/^/    /'
                log "par2 error ($rc): $rel"
                lost+=("$rel") ;;
        esac
    done
    clear_progress
    local elapsed=$((SECONDS - t0))   # before the question below, which waits for an answer

    # verify found damage in a terminal: offer to repair right away
    if ((! do_repair && ${#damaged[@]} && IS_TTY && ! ASSUME_YES)) &&
       ask "${#damaged[@]} damaged file(s) can be repaired. Repair now?" y; then
        for rel in "${damaged[@]}"; do
            if repair_one "$rel"; then say "${GRN}✓ REPAIRED:${N} $rel"; repaired+=("$rel")
            else warn "${RED}✘ repair FAILED:${N} $rel"; printf '%s\n' "$REPAIR_OUT" | sed 's/^/    /'; lost+=("$rel"); fi
        done
        damaged=()
    fi

    local summary="${ok} intact, ${#repaired[@]} repaired, ${#damaged[@]} damaged, ${#lost[@]} unrecoverable"
    say ""
    say "${B}Checked${N} $(plural ${#targets[@]} file) ($(human "$bytes")) in ${elapsed}s:" \
        "${GRN}$ok intact${N}, ${GRN}${#repaired[@]} repaired${N}," \
        "${YEL}${#damaged[@]} damaged${N}, ${RED}${#lost[@]} unrecoverable${N}"
    if ((! ${#FILTERS[@]})); then
        scan
        (( stale + missing + ${#NEW[@]} )) &&
            say "${D}Out of date: $stale modified, $missing deleted/moved, ${#NEW[@]} unprotected → run 'update'${N}"
    fi
    ((${#FILTERS[@]})) || { state_set last_verify "$(date '+%F %T')"; state_set last_verify_result "$summary"; }
    log "verify: $summary"

    ((${#repaired[@]})) && notify problem "parbit: ${#repaired[@]} file(s) repaired" "$(short_list "${repaired[@]}")"
    ((${#damaged[@]}))  && notify problem "parbit: ${#damaged[@]} damaged file(s)" "Repairable with 'parbit.sh repair':
$(short_list "${damaged[@]}")"
    ((${#lost[@]}))     && notify problem "parbit: UNRECOVERABLE file(s)" "$(short_list "${lost[@]}")"
    (( ${#repaired[@]} + ${#damaged[@]} + ${#lost[@]} == 0 )) && notify info "parbit: all files intact" "$(plural "$ok" file) checked"

    ((${#lost[@]})) && return 2
    ((${#damaged[@]})) && return 1
    return 0
}

# ---------------------------------------------------------------- status

timer_state() {
    [[ -f "$UNIT_DIR/$UNIT.timer" ]] || { echo off; return; }
    local cal; cal="$(sed -n 's/^OnCalendar=//p' "$UNIT_DIR/$UNIT.timer")"
    if systemctl --user is-active --quiet "$UNIT.timer" 2>/dev/null; then echo "$cal"
    else echo "$cal (inactive)"; fi
}

cmd_status() {
    scan
    local prot=$(( UNCH + ${#MOD[@]} + ${#MOV_TO[@]} )) pbytes qbytes
    pbytes=$(dir_bytes "$STORE"); qbytes=$(dir_bytes "$QUAR")
    say "${B}parbit $VERSION${N}  ${D}$SCRIPT_DIR${N}"
    say ""
    say "  Protected files   $prot  ($(human "$DATA_BYTES") of data)"
    if (( DATA_BYTES > 0 )); then
        say "  Parity size       $(human "$pbytes")  ($(( pbytes * 100 / DATA_BYTES ))% of data)"
    else
        say "  Parity size       $(human "$pbytes")"
    fi
    say "  Pending           ${#NEW[@]} new, ${#MOD[@]} modified, ${#DEL[@]} deleted, ${#MOV_TO[@]} moved, ${#DROP[@]} to drop"
    say "  Not protected     $IGNORED ignored, $EMPTY empty$( ((${#BADNAME[@]})) && printf ', %s%d with a line break in the name%s' "$YEL" "${#BADNAME[@]}" "$N")"
    ((${#STALE_R[@]})) && say "  ${YEL}Other redundancy  ${#STALE_R[@]} files (not ${REDUNDANCY}%) → update --rebuild${N}"
    say "  Last update       $(state_get last_update || echo never)  ${D}$(state_get last_update_result || true)${N}"
    say "  Last verify       $(verify_age)  ${D}$(state_get last_verify_result || true)${N}"
    say "  Schedule          $(timer_state)"
    say "  Settings          redundancy ${REDUNDANCY}%, notify $NOTIFY, keep damaged $KEEP_DAMAGED, auto-repair $AUTO_REPAIR, guard ${DELETE_GUARD}%, remind ${VERIFY_REMIND}d, jobs $JOBS"
    ((qbytes)) && say "  Quarantine        $(human "$qbytes") in .parbit-quarantine/"
    if ((VERBOSE)); then say ""; print_plan; fi
    return 0
}

# ---------------------------------------------------------------- reset

cmd_reset() {
    [[ -d "$STORE" ]] || { say "Nothing to reset."; return 0; }
    local n; n=$(find "$STORE" -type f -name "$META" | wc -l)
    warn "This deletes the parity of $n file(s) ($(human "$(dir_bytes "$STORE")")). Your data is not touched."
    if ((! ASSUME_YES)); then
        ((IS_TTY)) || die "refusing to reset without a terminal; use 'reset -y'."
        ask "Delete ALL parity files?" n || { say "Cancelled."; return 0; }
    fi
    rm -rf -- "$STORE" "$TMP"
    log "all parity deleted"
    say "Parity deleted. Run 'update' to rebuild it."
    if ((IN_MENU)) && ask "Rebuild it now?" n; then IN_MENU=0 cmd_update; fi
    return 0
}

# ---------------------------------------------------------------- auto (scheduled)

cmd_auto() {
    local rc1 rc2
    cmd_update; rc1=$?
    if [[ "$AUTO_REPAIR" == yes ]]; then cmd_verify 1; else cmd_verify 0; fi; rc2=$?
    return $(( rc1 > rc2 ? rc1 : rc2 ))
}

# ---------------------------------------------------------------- schedule (systemd user timer)

cmd_schedule() { # [daily|weekly|monthly|off|status]
    local freq="${1:-}"
    command -v systemctl >/dev/null || die "systemctl not found: use cron with '$SCRIPT auto' instead."
    if [[ -z "$freq" ]]; then
        say "Scheduled check: ${B}$(timer_state)${N}"
        say "A scheduled run does 'update' then $( [[ $AUTO_REPAIR == yes ]] && echo repair || echo verify ), and notifies you."
        ((IS_TTY)) || return 0
        say "  1) daily   2) weekly   3) monthly   4) off   other) keep"
        local r; read -r -n1 -p "Choice: " r </dev/tty; echo
        case "$r" in 1) freq=daily ;; 2) freq=weekly ;; 3) freq=monthly ;; 4) freq=off ;; *) return 0 ;; esac
    fi
    case "$freq" in
        status) systemctl --user list-timers "$UNIT.timer" --all --no-pager; return 0 ;;
        off)
            systemctl --user disable --now "$UNIT.timer" >/dev/null 2>&1
            rm -f -- "$UNIT_DIR/$UNIT.timer" "$UNIT_DIR/$UNIT.service"
            systemctl --user daemon-reload
            log "schedule: off"; say "Schedule removed."; return 0 ;;
        daily|weekly|monthly) ;;
        *) die "unknown frequency '$freq' (daily, weekly, monthly, off, status)" ;;
    esac
    local exe="${SCRIPT//%/%%}"; exe="${exe//\$/\$\$}"
    mkdir -p "$UNIT_DIR"
    cat >"$UNIT_DIR/$UNIT.service" <<EOF
[Unit]
Description=parbit: protect and check files in ${SCRIPT_DIR//%/%%}/parbit
# skip quietly (no failure) while the drive is not mounted
ConditionPathIsDirectory=${DATA//%/%%}

[Service]
Type=oneshot
ExecStart="$exe" auto
Nice=19
IOSchedulingClass=idle
SuccessExitStatus=1
EOF
    cat >"$UNIT_DIR/$UNIT.timer" <<EOF
[Unit]
Description=parbit: $freq check of ${SCRIPT_DIR//%/%%}/parbit

[Timer]
OnCalendar=$freq
Persistent=true
RandomizedDelaySec=15min

[Install]
WantedBy=timers.target
EOF
    systemctl --user daemon-reload && systemctl --user enable --now "$UNIT.timer" >/dev/null 2>&1 ||
        die "could not enable the timer (see: systemctl --user status $UNIT.timer)"
    log "schedule: $freq"
    say "${GRN}Scheduled $freq${N} ($UNIT.timer). Next run:"
    systemctl --user list-timers "$UNIT.timer" --no-pager | sed -n 2p
}

# ---------------------------------------------------------------- config / ignore / log

cmd_config() { # [key [value]]
    local k="${1:-}" v="${2:-}"
    if [[ -z "$k" ]]; then
        for k in "${CONF_KEYS[@]}"; do printf '%-13s %s\n' "$k" "${!k}"; done; return 0
    fi
    k="${k^^}"; k="${k//-/_}"
    [[ " ${CONF_KEYS[*]} " == *" $k "* ]] || die "unknown setting '$1' (${CONF_KEYS[*]})"
    [[ -z "$v" ]] && { printf '%s\n' "${!k}"; return 0; }
    valid "$k" "$v" || die "invalid value '$v' for $k"
    printf -v "$k" '%s' "$v"; save_config
    log "config: $k=$v"; say "$k = $v"
    if [[ "$k" == REDUNDANCY ]]; then
        say "Existing parity keeps its old redundancy; new and edited files use ${v}%."
        if ask "Rebuild all existing parity at ${v}% now?" n; then local IN_MENU=0; cmd_update --rebuild; fi
    fi
    return 0
}

cmd_ignore() {
    if [[ ! -f "$IGNORE_FILE" ]]; then
        cat >"$IGNORE_FILE" <<'EOF'
# parbit ignore list — one pattern per line, relative to parbit/
#   *.tmp          files with this name at any depth
#   cache          a file or folder called "cache" at any depth
#   videos/*.mkv   a path pattern
# Ignored files that already have parity lose it at the next update.
EOF
    fi
    if ((IS_TTY)); then
        "${VISUAL:-${EDITOR:-nano}}" "$IGNORE_FILE" </dev/tty
        scan
        say "Ignored files now: $IGNORED.  Pending: ${#NEW[@]} new, ${#MOD[@]} modified, $(( ${#DEL[@]} + ${#DROP[@]} )) to drop."
    else
        cat "$IGNORE_FILE"
    fi
}

cmd_log() { # [lines]
    [[ -f "$LOG" || -f "$LOG.1" ]] || { say "Log is empty."; return 0; }
    local n="${1:-40}"
    [[ "$n" =~ ^[0-9]+$ ]] || die "log: lines must be a number"
    cat -- "$LOG.1" "$LOG" 2>/dev/null | tail -n "$n" | sed -E \
        -e "s/(ERROR|FAILED|NOT repairable|UNRECOVERABLE|damaged)/${RED}\1${N}/" \
        -e "s/(repaired|protected)/${GRN}\1${N}/" -e "s/^([0-9-]+ [0-9:]+)/${D}\1${N}/"
}

# ---------------------------------------------------------------- menu

menu_header() {
    scan
    local prot=$(( UNCH + ${#MOD[@]} + ${#MOV_TO[@]} )) pend=$(( ${#NEW[@]} + ${#MOD[@]} + ${#DEL[@]} + ${#DROP[@]} + ${#MOV_TO[@]} ))
    printf '\e[H\e[2J'
    say "${B}${CYN}parbit${N} $VERSION  ${D}$SCRIPT_DIR${N}"
    say "  ${B}$prot${N} files protected ($(human "$DATA_BYTES")), redundancy ${REDUNDANCY}%"
    if ((pend)); then say "  ${YEL}Pending: ${#NEW[@]} new, ${#MOD[@]} modified, ${#DEL[@]} deleted, ${#MOV_TO[@]} moved${N}"
    else              say "  ${GRN}Parity up to date${N}"; fi
    say "  Last verify: $(verify_age) ${D}$(state_get last_verify_result || true)${N}"
    say "  Schedule: $(timer_state)"
    say ""
}

menu() {
    IN_MENU=1
    if [[ ! -d "$DATA" ]]; then
        say "There is no 'parbit' folder next to the script ($SCRIPT_DIR)."
        ask "Create it now?" y || exit 0
        mkdir -p -- "$DATA"; say "Created $DATA — put the files to protect there."; pause
    fi
    local c
    while :; do
        menu_header
        say "  ${B}1${N}  Update parity        ${D}protect new/edited files, drop deleted${N}"
        say "  ${B}2${N}  Verify               ${D}check integrity (offers repair)${N}"
        say "  ${B}3${N}  Repair               ${D}verify and fix damaged files${N}"
        say "  ${B}4${N}  Status               ${D}details and pending changes${N}"
        say "  ${B}5${N}  Verify a path…       ${D}check only a file or folder${N}"
        say "  ${B}6${N}  Settings"
        say "  ${B}7${N}  Ignore list"
        say "  ${B}8${N}  Schedule automatic checks"
        say "  ${B}9${N}  Activity log"
        say "  ${B}0${N}  Reset (delete all parity)"
        say "  ${B}h${N}  Help     ${B}q${N}  Quit"
        read -rsn1 -p "› " c </dev/tty; echo
        case "$c" in
            1) cmd_update; pause ;;
            2) cmd_verify 0; pause ;;
            3) cmd_verify 1; pause ;;
            4) VERBOSE=1 cmd_status; pause ;;
            5) local p; read -r -e -p "Path inside parbit/: " p </dev/tty
               [[ -n "$p" ]] && { if [[ -e "$DATA/$p" || -e "$p" ]]; then cmd_verify 0 "$p"; else warn "Not found: $p"; fi; }
               pause ;;
            6) menu_settings ;;
            7) cmd_ignore; pause ;;
            8) cmd_schedule; pause ;;
            9) cmd_log 40; pause ;;
            0) cmd_reset; pause ;;
            h|H|\?) usage; pause ;;
            q|Q|$'\e') printf '\e[H\e[2J'; exit 0 ;;
        esac
    done
}

menu_settings() {
    local c v
    while :; do
        printf '\e[H\e[2J'
        say "${B}Settings${N}  ${D}($CONF)${N}"
        say ""
        say "  ${B}1${N}  Redundancy            ${CYN}${REDUNDANCY}%${N}   ${D}recovery data per file; damage up to ~this % is fixable${N}"
        say "  ${B}2${N}  Notifications         ${CYN}$NOTIFY${N}   ${D}all / problems / off${N}"
        say "  ${B}3${N}  Keep damaged copies   ${CYN}$KEEP_DAMAGED${N}   ${D}move them to .parbit-quarantine after repair${N}"
        say "  ${B}4${N}  Scheduled runs repair ${CYN}$AUTO_REPAIR${N}   ${D}no = scheduled runs only verify and notify${N}"
        say "  ${B}5${N}  Mass-deletion guard   ${CYN}${DELETE_GUARD}%${N}   ${D}ask before dropping parity if this many files vanish${N}"
        say "  ${B}6${N}  Verify reminder       ${CYN}${VERIFY_REMIND} days${N}   ${D}warn when the last full verify is older (0 = off)${N}"
        say "  ${B}7${N}  Parallel verify jobs  ${CYN}${JOBS}${N}   ${D}files checked at once (SSD: try $(nproc 2>/dev/null || echo 4); HDD: 1)${N}"
        say "  ${B}b${N}  Back"
        read -rsn1 -p "› " c </dev/tty; echo
        case "$c" in
            1) read -r -p "Redundancy % (1-100) [$REDUNDANCY]: " v </dev/tty
               [[ -n "$v" ]] && { cmd_config REDUNDANCY "$v"; pause; } ;;
            2) case "$NOTIFY" in all) v=problems ;; problems) v=off ;; *) v=all ;; esac; cmd_config NOTIFY "$v" >/dev/null ;;
            3) [[ "$KEEP_DAMAGED" == yes ]] && v=no || v=yes; cmd_config KEEP_DAMAGED "$v" >/dev/null ;;
            4) [[ "$AUTO_REPAIR" == yes ]] && v=no || v=yes; cmd_config AUTO_REPAIR "$v" >/dev/null ;;
            5) read -r -p "Guard % (1-100) [$DELETE_GUARD]: " v </dev/tty
               [[ -n "$v" ]] && { cmd_config DELETE_GUARD "$v"; pause; } ;;
            6) read -r -p "Remind after how many days (0 = off) [$VERIFY_REMIND]: " v </dev/tty
               [[ -n "$v" ]] && { cmd_config VERIFY_REMIND "$v"; pause; } ;;
            7) read -r -p "Parallel jobs (1-64) [$JOBS]: " v </dev/tty
               [[ -n "$v" ]] && { cmd_config JOBS "$v"; pause; } ;;
            b|B|q|Q|$'\e') return ;;
        esac
    done
}

# ---------------------------------------------------------------- main

usage() {
    cat <<EOF
${B}parbit $VERSION${N} — protect the files in ./parbit with par2 (parity in ./.parbit)

${B}Usage:${N} ${0##*/} [options] [command] [args]
       ${0##*/}              interactive menu (in a terminal) / update (otherwise)

${B}Commands:${N}
  update [--rebuild]       protect new/modified files, drop parity of deleted files
                           --rebuild also redoes files made with another redundancy
  verify [path…]           check integrity (whole folder or just these paths);
                           in a terminal, offers to repair what it finds
  repair [path…]           verify and repair damaged files
  status                   overview: protected files, sizes, pending changes, last runs
  auto                     update + repair/verify, for cron and timers
  schedule [daily|weekly|monthly|off|status]
                           run 'auto' periodically with a systemd user timer
  config [key [value]]     show or change settings (${CONF_KEYS[*]})
  ignore                   edit the ignore list (.parbitignore)
  log [lines]              show the activity log
  reset                    delete all parity files
  menu                     interactive menu
  help                     this text

${B}Options:${N}
  -y, --yes       answer yes to every question (reset, deletion guard)
  -n, --dry-run   show what 'update' would do without changing anything
  -v, --verbose   list every file (status, dry run)
  -q, --quiet     only print problems
      --no-color  disable colors (also NO_COLOR=1)
  -V, --version   print the version

${B}Exit codes:${N} 0 ok, 1 damaged but repairable, 2 unrecoverable/errors, 3 usage error
${B}Environment:${N} PARBIT_REDUNDANCY overrides the redundancy setting
EOF
}

cleanup() { clear_progress; [[ "$ATTACH_MODE" == renamed ]] && detach; rm -rf -- "$TMP" "$ALIAS_DIR"; }
trap 'cleanup; printf "\nInterrupted.\n" >&2; exit 130' INT TERM

ARGS=()
for a in "$@"; do
    case "$a" in
        -y|--yes)      ASSUME_YES=1 ;;
        -n|--dry-run)  DRY_RUN=1 ;;
        -v|--verbose)  VERBOSE=1 ;;
        -q|--quiet)    QUIET=1 ;;
        --no-color)    COLOR=0 ;;
        -V|--version)  echo "parbit $VERSION"; exit 0 ;;
        -h|--help)     ARGS=(help) ; break ;;
        *)             ARGS+=("$a") ;;
    esac
done
set -- "${ARGS[@]}"
init_colors
load_config

if (($# == 0)); then
    if ((IS_TTY)); then set -- menu; else set -- update; fi
fi
cmd="$1"; shift

case "$cmd" in
    help) usage; exit 0 ;;
    log)  cmd_log "$@"; exit ;;
    config) cmd_config "$@"; exit ;;
esac

command -v par2 >/dev/null || die "par2 not found. Install it with: sudo pacman -S par2cmdline"
if [[ ! -d "$DATA" && "$cmd" != menu && "$cmd" != schedule ]]; then
    say "No 'parbit' folder next to the script ($SCRIPT_DIR): nothing to do."; exit 0
fi

exec 9>"$LOCK"
if ! flock -n 9; then
    [[ "$cmd" == auto ]] && { log "auto: skipped, another instance is running"; exit 0; }
    die "another instance is already running."
fi
rotate_log
[[ -d "$DATA" ]] && recover_journal

case "$cmd" in
    menu)     ((IS_TTY)) || die "the menu needs a terminal"; menu ;;
    update)   cmd_update "$@" ;;
    verify)   cmd_verify 0 "$@" ;;
    repair)   cmd_verify 1 "$@" ;;
    status)   cmd_status ;;
    auto)     cmd_auto ;;
    schedule) cmd_schedule "$@" ;;
    ignore)   cmd_ignore ;;
    reset)    cmd_reset ;;
    *) usage >&2; exit 3 ;;
esac
