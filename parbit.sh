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
#   .parbit-quarantine  damaged copies kept after repair (KEEP_DAMAGED=yes, and always
#                       in scheduled runs)
#
# Exit codes: 0 all good, 1 damaged but repairable files found,
#             2 unrecoverable files or par2 errors, 3 usage/setup error.

set -uo pipefail
shopt -s nullglob

# Numbers with a dot whatever the locale (stat would print "1795725586,6083…" in
# e.g. Italian), keeping the rest of the locale for UTF-8 file names.
if [[ -n "${LC_ALL:-}" ]]; then export LANG="$LC_ALL"; unset LC_ALL; fi
export LC_NUMERIC=C
# par2 0.8 (Debian, Ubuntu) waits by spinning: many times slower when the computer is busy,
# above all at the low priority of the scheduled runs
export OMP_WAIT_POLICY="${OMP_WAIT_POLICY:-passive}"

VERSION="2.2"
SCRIPT="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="${SCRIPT%/*}"
# resolved: either may be a link to a folder elsewhere, which find would not enter
DATA="$(readlink -m -- "$SCRIPT_DIR/parbit")"
STORE="$(readlink -m -- "$SCRIPT_DIR/.parbit")"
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
UNIT_DIR="${XDG_CONFIG_HOME:-${HOME:-}/.config}/systemd/user"

# ---------------------------------------------------------------- settings

REDUNDANCY=20        # % of recovery data per file
NOTIFY=problems      # all | problems | off
KEEP_DAMAGED=no      # yes: keep damaged copies in .parbit-quarantine (scheduled runs always do)
AUTO_REPAIR=yes      # yes: scheduled runs repair; no: they only verify and notify
DELETE_GUARD=50      # ask before dropping parity if >= this % of protected files vanished
VERIFY_REMIND=180    # warn when the last full verify is older than this many days (0 = off)
JOBS=1               # files verified in parallel (more helps on SSDs with many small files)
LOG_MAX=1048576      # rotate .parbit.log to .parbit.log.1 above this many bytes

CONF_KEYS=(REDUNDANCY NOTIFY KEEP_DAMAGED AUTO_REPAIR DELETE_GUARD VERIFY_REMIND JOBS)

valid() { # key value
    local num='^(0|[1-9][0-9]{0,4})$'   # no leading zeros: bash would read them as octal
    case "$1" in
        REDUNDANCY|DELETE_GUARD) [[ "$2" =~ $num ]] && (( $2 >= 1 && $2 <= 100 )) ;;
        VERIFY_REMIND) [[ "$2" =~ $num ]] && (( $2 <= 3650 )) ;;
        JOBS)         [[ "$2" =~ $num ]] && (( $2 >= 1 && $2 <= 64 )) ;;
        NOTIFY)       [[ "$2" == all || "$2" == problems || "$2" == off ]] ;;
        KEEP_DAMAGED|AUTO_REPAIR) [[ "$2" == yes || "$2" == no ]] ;;
        *) return 1 ;;
    esac
}

BOM=$'\xEF\xBB\xBF'   # byte-order mark, which some Windows editors put at the start of a file
SAVED_REDUNDANCY=''
load_config() {
    local k v
    if [[ -f "$CONF" ]]; then
        while IFS='=' read -r k v || [[ -n "$k" ]]; do
            v="${v%%#*}"; k="${k#"$BOM"}"
            k="${k//[[:space:]]/}"; v="${v//[[:space:]]/}"
            [[ -z "$k" || "$k" == \#* ]] && continue
            k="${k^^}"
            valid "$k" "$v" && printf -v "$k" '%s' "$v"
        done <"$CONF"
    fi
    SAVED_REDUNDANCY="$REDUNDANCY"   # the environment counts for one run: it must not end up in the file
    [[ -n "${PARBIT_REDUNDANCY:-}" ]] && valid REDUNDANCY "$PARBIT_REDUNDANCY" && REDUNDANCY="$PARBIT_REDUNDANCY"
}

save_config() {
    {
        echo "# parbit settings — edit with: parbit.sh / parbit.bat config <key> <value>"
        echo "REDUNDANCY=$SAVED_REDUNDANCY      # % recovery data per file (1-100)"
        echo "NOTIFY=$NOTIFY              # all | problems | off"
        echo "KEEP_DAMAGED=$KEEP_DAMAGED  # yes | no"
        echo "AUTO_REPAIR=$AUTO_REPAIR    # yes | no (scheduled runs)"
        echo "DELETE_GUARD=$DELETE_GUARD  # % of vanished files that triggers the guard"
        echo "VERIFY_REMIND=$VERIFY_REMIND  # days between full verifies before a reminder (0 = off)"
        echo "JOBS=$JOBS                  # files verified in parallel (1-64)"
    } >"$CONF.new" && mv -f -- "$CONF.new" "$CONF"
}

IGNORES=()
load_ignore() {
    local line paren='\('
    IGNORES=()
    [[ -f "$IGNORE_FILE" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"; line="${line#"$BOM"}"
        line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        line="${line//\(/"$paren"}"   # "*(1).jpg" means a name with "(1)", not bash's *(…) pattern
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
log()  { { printf '%s  %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; } 2>/dev/null; }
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
    if [[ "$def" == y ]]; then q+=" [Y/n] "; else q+=" [y/N] "; fi
    read -r -p "$q" r </dev/tty || { echo; return 1; }   # Ctrl+D is not a yes
    [[ "${r:-$def}" =~ ^[yYsS] ]]
}

pause() { ((IN_MENU)) && { echo; read_key "${D}Press any key to continue…${N}"; }; return 0; }

noun() { if (( $1 == 1 )); then echo "$2"; else echo "${2}s"; fi; }   # n word: the word, or its plural
plural() { echo "$1 $(noun "$1" "$2")"; }                            # n word: "n words"
human() { numfmt --to=iec --suffix=B --format='%.1f' "${1:-0}" 2>/dev/null || echo "${1:-0}B"; }
dir_bytes() { local n=''; [[ -d "$1" ]] && n="$(du -sb -- "$1" 2>/dev/null | cut -f1)"; echo "${n:-0}"; }

notify() { # kind(info|problem) title body
    if [[ "$NOTIFY" == off || ( "$NOTIFY" == problems && "$1" == info ) ]]; then
        log "NOTIFY (not shown): $2 — ${3//$'\n'/ | }"; return 0
    fi
    log "NOTIFY: $2 — ${3//$'\n'/ | }"
    command -v notify-send >/dev/null || return 0
    [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" || -S "${XDG_RUNTIME_DIR:-/nonexistent}/bus" ]] || return 0
    local urg=normal; [[ "$1" == problem ]] && urg=critical
    notify-send -a parbit -i drive-harddisk -u "$urg" "$2" "$3" 2>/dev/null 9>&- || true
}

short_list() { # up to 5 items
    local n=0 r
    for r in "$@"; do ((n++ < 5)) && printf '• %s\n' "$r"; done
    (($# > 5)) && printf '… and %d more\n' $(($# - 5))
    return 0
}

state_set() { # key value
    local tmp="$STATE.new"
    { [[ -f "$STATE" ]] && grep -v "^$1=" "$STATE"; printf '%s=%s\n' "$1" "$2"; } >"$tmp" && mv -f -- "$tmp" "$STATE"
}
state_get() { [[ -f "$STATE" ]] && grep -m1 "^$1=" "$STATE" | cut -d= -f2-; }
days_since() { # "YYYY-MM-DD hh:mm:ss"; a date that can't be read counts as long ago
    echo $(( ( $(date +%s) - $(date -d "$1" +%s 2>/dev/null || echo 0) ) / 86400 ))
}

# "2026-05-01 10:00 (208 days ago)", in yellow with a reminder when overdue
verify_age() {
    local lv days; lv="$(state_get last_verify || true)"
    if [[ -z "$lv" ]]; then
        if verify_overdue; then printf '%snever — time for a verify%s' "$YEL" "$N"; else printf 'never'; fi
        return 0
    fi
    days=$(days_since "$lv")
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
    VERIFY_DAYS=$(days_since "$ref")
    (( VERIFY_DAYS >= VERIFY_REMIND ))
}

# ---------------------------------------------------------------- scanning

# "size mtime" of a file, the mtime in seconds with 9 decimals -> ST
fmt_state() { # size mtime-as-printed-by-find ("1798447930.7876812000")
    local t="${2/,/.}" frac
    [[ "$t" == *.* ]] || t+=.0
    frac="${t#*.}000000000"; ST="$1 ${t%%.*}.${frac:0:9}"
}
file_state() { # file -> ST; fails if the file isn't there
    local s; ST=''
    s="$(find "$1" -maxdepth 0 -printf '%s %T@' 2>/dev/null)" && [[ -n "$s" ]] || return 1
    fmt_state "${s%% *}" "${s#* }"
}

# par2 refuses parity paths containing wildcards (*, ?), so it always runs from
# inside the parity folder with the relative name "data.par2".
par2_in() { # dir par2-args...
    local dir="$1"; shift
    ( cd -- "$dir" && par2 "$@" </dev/null )
}

# Names par2 can't find again: it expands * and ?, and when it reads a parity set it
# changes "\" to "/", control characters to %XX, "../" (a folder whose name ends in "..")
# to "%2E%2E/" and other encodings to UTF-8. Files with such a name are protected
# under a neutral one, "file": par2 works on a hard link (or a copy, where links aren't
# possible) in a scratch folder, and the meta file records it with "alias=1" (par2's base
# folder is then the scratch folder).
ALIAS_DIR="$SCRIPT_DIR/.parbit.alias"
UTF8=$'^([\x01-\x7f]|[\xc2-\xdf][\x80-\xbf]|\xe0[\xa0-\xbf][\x80-\xbf]|[\xe1-\xef][\x80-\xbf][\x80-\xbf]|\xf0[\x90-\xbf][\x80-\xbf][\x80-\xbf]|[\xf1-\xf4][\x80-\xbf][\x80-\xbf][\x80-\xbf])*$'
is_utf8() { local LC_ALL=C; [[ "$1" =~ $UTF8 ]]; }
needs_alias() { # path relative to parbit/
    [[ "$1" == *[*?\\[:cntrl:]]* || "$1" == *../* ]] && return 0
    [[ "$1" == *[![:ascii:]]* ]] && ! is_utf8 "$1"
}
link_alias() { # file name-inside-scratch-folder: hard link only
    local to="$ALIAS_DIR/$2"
    rm -rf -- "$ALIAS_DIR"; mkdir -p -- "${to%/*}" && ln -- "$1" "$to" 2>/dev/null
}
make_alias() { link_alias "$1" "$2" || cp -p -- "$1" "$ALIAS_DIR/$2"; }
# A copy of a file the drive can't read completely (bad sectors): the unreadable parts
# are left as zeros, for par2 to rebuild.
salvage_copy() { # file name-inside-scratch-folder
    local to="$ALIAS_DIR/$2" size; size="$(stat -c %s -- "$1")" || return 1
    rm -rf -- "$ALIAS_DIR"; mkdir -p -- "${to%/*}" || return 1
    dd if="$1" of="$to" bs=4096 iflag=fullblock conv=noerror,sync status=none 2>/dev/null
    (( $(stat -c %s -- "$to" 2>/dev/null || echo 0) >= size )) && truncate -s "$size" -- "$to"
}

# A parity set remembers the name its file had when it was protected. When a
# file is moved/renamed, update only moves its parity folder (instant, and the
# parity stays the original one, so no damage can be baked in) and records the
# old name as "name=" in the meta file. To verify/repair, par2 must find the file
# under that name: it gets a hard link with the old name in the scratch folder.
# Where hard links don't exist (exFAT, FAT) the file is renamed back for the
# duration of the check (instant, while a copy would take time and space) and
# returned right after; the journal puts it back even if the run is interrupted.
# If the old name is now taken by another file, a scratch copy is used instead.
JOURNAL="$SCRIPT_DIR/.parbit.journal"
set_name() { # rel -> SET_NAME, the file's name inside its parity set (and M_*)
    local out
    meta_get "$STORE/$1"
    if (( M_ALIAS )); then SET_NAME="${M_NAME:-file}"; return; fi
    SET_NAME="${M_NAME:-${AS_STORED["$1"]-$1}}"
    needs_alias "$SET_NAME" || return 0
    # a set made by Parbit 2.1 or older: ask par2 how it spells that name, and use a link called so
    rm -rf -- "$ALIAS_DIR"; mkdir -p -- "$ALIAS_DIR"
    out="$(par2_in "$STORE/$1" verify -B "$ALIAS_DIR" "$PAR" 2>/dev/null)"
    [[ "$out" == *'Target: "'*'" - missing'* ]] || return 0
    out="${out#*'Target: "'}"; SET_NAME="${out%%'" - missing'*}"; M_ALIAS=1
}
ATTACH_MODE='' ATTACH_REL='' ATTACH_DIRS=()
attach() { # rel -> P2_BASE, P2_TARGET; fails if par2 can't be given the file (no space for a copy)
    local f="$DATA/$1" dst p d
    ATTACH_REL="$1" ATTACH_DIRS=()
    set_name "$1"
    if (( ! M_ALIAS )) && { [[ "$SET_NAME" == "$1" ]] || { ((NOCASE)) && [[ "${SET_NAME,,}" == "${1,,}" ]]; }; }; then
        P2_BASE="$DATA"; P2_TARGET="$DATA/$SET_NAME"; ATTACH_MODE=direct; return 0
    fi
    P2_BASE="$ALIAS_DIR"; P2_TARGET="$ALIAS_DIR/$SET_NAME"; ATTACH_MODE=alias
    link_alias "$f" "$SET_NAME" && return 0
    dst="$DATA/$SET_NAME"; p="${dst%/*}"
    if (( ! M_ALIAS )) && [[ ! -e "$dst" && ! -L "$dst" ]]; then
        while [[ ! -e "$p" && ! -L "$p" ]]; do ATTACH_DIRS+=("$p"); p="${p%/*}"; done   # deepest first
        if [[ "$(stat -c %d -- "$f")" == "$(stat -c %d -- "$p")" ]] && mkdir -p -- "${dst%/*}" 2>/dev/null &&
           printf '%s\0%s\0' "$SET_NAME" "$1" >"$JOURNAL" && mv -T -- "$f" "$dst" 2>/dev/null; then
            P2_BASE="$DATA"; P2_TARGET="$dst"; ATTACH_MODE=renamed
            rm -rf -- "$ALIAS_DIR"; return 0
        fi
        rm -f -- "$JOURNAL"
        for d in "${ATTACH_DIRS[@]}"; do rmdir -- "$d" 2>/dev/null; done
    fi
    cp -p -- "$f" "$P2_TARGET"
}
detach() {
    local d f="$DATA/$ATTACH_REL"
    case "$ATTACH_MODE" in
        renamed)
            if [[ -e "$f" || -L "$f" ]]; then   # a program wrote a new file there meanwhile: keep both
                warn "${YEL}$ATTACH_REL was created again during its check:${N} the file checked is now $SET_NAME"
                log "created again during its check: $ATTACH_REL; the file checked is now $SET_NAME"
                rm -f -- "$JOURNAL"
            elif mkdir -p -- "${f%/*}" && mv -T -- "$P2_TARGET" "$f"; then
                for d in "${ATTACH_DIRS[@]}"; do rmdir -- "$d" 2>/dev/null; done
                rm -f -- "$JOURNAL"
            fi ;;   # otherwise the journal stays, and the next run puts it back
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
            mv -T -- "$DATA/$name" "$p" || return 0   # keep the journal, try again next time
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
    local name=''; [[ -z "${5:-}" ]] || printf -v name 'name=%s\n' "$5"
    # by way of a new file: on a full disk the old one stays
    printf '%s\nr=%s\nalias=%s\n%s' "$2" "$3" "$4" "$name" >"$1/$META.new" && mv -f -- "$1/$META.new" "$1/$META"
}

# The content was checked and is intact: only record the new size/mtime.
meta_restamp() { # parity_dir new_state
    meta_get "$1"
    meta_write "$1" "$2" "$M_R" "$M_ALIAS" "$M_NAME"
}

# Two states of a file -> T_OLD, T_NEW, T_GAP in nanoseconds; fails if the size differs
time_gap() { # old_state new_state
    [[ "$1|$2" =~ ^([0-9]+)\ ([0-9]+)\.([0-9]{9})\|([0-9]+)\ ([0-9]+)\.([0-9]{9})$ ]] || return 1   # (or before 1970)
    [[ "${BASH_REMATCH[1]}" == "${BASH_REMATCH[4]}" ]] || return 1
    T_OLD=$(( 10#${BASH_REMATCH[2]}${BASH_REMATCH[3]} )) T_NEW=$(( 10#${BASH_REMATCH[5]}${BASH_REMATCH[6]} ))
    T_GAP=$(( T_NEW > T_OLD ? T_NEW - T_OLD : T_OLD - T_NEW ))
}
# The same time, as the other system stores it: on exFAT and FAT, Windows keeps only even
# seconds, Linux hundredths too. So less than 2 seconds apart, and one is an even second.
same_time() { # old_state new_state
    [[ "$1" == "$2" ]] && return 0
    time_gap "$1" "$2" && (( T_GAP < 2000000000 && (T_OLD % 2000000000 == 0 || T_NEW % 2000000000 == 0) ))
}
# Same size and a new time that no edit would give: moved by a whole number of quarter
# hours (time zone or DST, on exFAT/FAT drives used elsewhere), or rounded to what another
# file system can store (100 ns on NTFS, 10 ms on exFAT, 1 or 2 s on others), or both.
clock_shift() { # old_state new_state
    local r g quarter=900000000000
    same_time "$1" "$2" && return 0
    time_gap "$1" "$2" && (( T_GAP <= 104 * quarter + 2000000000 )) || return 1   # up to 26 hours
    r=$(( T_GAP % quarter )); (( r > quarter / 2 )) && r=$(( quarter - r ))
    for g in 1 100 1000 1000000 10000000 1000000000 2000000000; do
        (( r < g && T_NEW % g == 0 )) && return 0
    done
    return 1
}

# Run par2 verify in a parity folder -> CHECK_RC (par2's exit code), CHECK_OUT, and
# CHECK_BLOCKS: the recovery blocks par2 could load (empty: unknown).
# (also run by precheck, in other processes)
run_verify() { # parity_dir base [file]
    local out
    # exFAT, FAT: read the file from the drive, not from memory. exfat-fuse also keeps old
    # content there, for a name that changed only in case.
    ((NOCASE)) && [[ -n "${3:-}" ]] && dd if="$3" iflag=nocache count=0 status=none 2>/dev/null
    [[ -e "$1/data.par2" ]] || : >"$1/data.par2"   # par2 wants this file, but the others hold a copy of all it says
    CHECK_OUT="$(cd -- "$1" || exit 9; par2 verify -B "$2" data.par2 </dev/null 2>&1)"; CHECK_RC=$?
    out="$CHECK_OUT" CHECK_BLOCKS=''
    [[ "$out" == *Loading* ]] && CHECK_BLOCKS=0
    while [[ "$out" =~ including\ ([0-9]+)\ recovery ]]; do
        CHECK_BLOCKS=$(( CHECK_BLOCKS + BASH_REMATCH[1] )); out="${out#*"${BASH_REMATCH[0]}"}"
    done
}
# The parity itself can rot: compare the recovery blocks par2 found with the number in
# the parity file names ("data.vol000+147.par2").
parity_damaged() { # parity_dir blocks-found
    local v n want=0
    [[ -n "$2" ]] || return 1
    for v in "$1"/data.vol*+*.par2; do
        n="${v##*+}"; n="${n%.par2}"; [[ "$n" =~ ^[0-9]+$ ]] && want=$(( want + 10#$n ))
    done
    (( want == 0 || $2 < want ))
}
par2_errors() { # what par2 said, without the progress and the usual lines
    tr '\r' '\n' <<<"$1" | sed -E '/^(Loading|Loaded|Opening|Scanning|Verifying|Computing|Constructing|Solving|Repairing|There are|The (block|total) size|No new packets|$)/d; s/^/    /'
}

# par2 verify of one protected file: returns par2's exit code, or 9 if the file could not
# be checked at all (why in CHECK_OUT; par2 would call it damaged). UNREADABLE=1: the drive can't read some parts of it (bad sectors);
# par2 gives up on such a file, so the rest of it is checked in a scratch copy.
UNREADABLE=0
par2_check() { # rel
    local f="$DATA/$1"
    UNREADABLE=0 CHECK_BLOCKS=''
    if [[ ! -r "$f" ]]; then CHECK_RC=9 CHECK_OUT="no permission to read it"; return 9; fi
    if attach "$1"; then run_verify "$STORE/$1" "$P2_BASE" "$P2_TARGET"
    else CHECK_RC=9 CHECK_OUT="no space for a scratch copy"; fi
    detach
    if (( CHECK_RC > 2 && CHECK_RC != 9 )) && ! cat -- "$f" >/dev/null 2>&1; then
        UNREADABLE=1
        if salvage_copy "$f" "$SET_NAME"; then run_verify "$STORE/$1" "$ALIAS_DIR"
        else CHECK_RC=9 CHECK_OUT="the drive can't read parts of it, and there is no space for a scratch copy"; fi
        rm -rf -- "$ALIAS_DIR"
    fi
    return "$CHECK_RC"
}

# Create the parity of one file. It is built in a scratch folder and then swapped in, so
# that an interrupted run never leaves half a set. Fails with the reason in CHECK_OUT.
make_parity() { # rel
    local f="$DATA/$1" d="$STORE/$1" base="$DATA" target="$DATA/$1" alias=0 st
    file_state "$f" || { CHECK_OUT="the file is gone"; return 1; }
    st="$ST"
    rm -rf -- "$TMP"; mkdir -p -- "$TMP"
    par2_sizing "${st%% *}"
    needs_alias "$1" && alias=1
    while :; do
        if ((alias)); then
            base="$ALIAS_DIR" target="$ALIAS_DIR/file"
            CHECK_OUT="$(make_alias "$f" file 2>&1)" || return 1
        fi
        CHECK_OUT="$(par2_in "$TMP" create -q -q "${PAR2_OPTS[@]}" -B "$base" "$PAR" "$target" 2>&1)" && break
        (( ! alias && ${#1} == 1 )) || return 1
        alias=1; rm -f -- "${TMP:?}"/*   # par2 0.8 crashes on one-letter names: try again with a neutral one
    done
    rm -rf -- "$ALIAS_DIR"
    CHECK_OUT="$( { meta_write "$TMP" "$st" "$REDUNDANCY" "$alias" && rm -rf -- "$d" && mkdir -p -- "${d%/*}" &&
                    mv -T -- "$TMP" "$d"; } 2>&1 )"
}

# Relative paths (NUL-separated) of protected files = folders holding a .parbit-meta.
list_protected() {
    [[ -d "$STORE" ]] || return 0
    find "$STORE" -type f -name "$META" -print0 | sort -z |
        while IFS= read -r -d '' m; do
            m="${m%/*}"; printf '%s\0' "${m#"$STORE"/}"
        done
}

# exFAT, FAT and similar drives: "Photo.JPG" and "photo.jpg" are the same file. There
# .PARBIT exists too, and yet the folder has only one entry with that name. (With -ef some
# drivers would fool us: exfat-fuse gives the two names different inode numbers.)
# AS_STORED: files whose name has changed only in case -> the name of their parity folder.
NOCASE=0
declare -A AS_STORED=()
drive_ignores_case() { # -> NOCASE
    NOCASE=0; [[ -e "$SCRIPT_DIR/.PARBIT" && "$(find "$SCRIPT_DIR/" -maxdepth 1 -iname .parbit -printf x)" == x ]] && NOCASE=1
}

# True if a file that isn't found may still be there: the nearest folder above it can't
# be listed completely (no permission, disk error), so its absence proves nothing.
declare -A FOLDER_OK=()
out_of_reach() { # rel
    local p="$DATA/$1"
    while p="${p%/*}"; [[ "$p" != "$DATA" && ! -d "$p" ]]; do :; done
    if [[ -z "${FOLDER_OK["$p"]+x}" ]]; then
        if find "$p" -maxdepth 1 -printf '%s' >/dev/null 2>&1; then FOLDER_OK["$p"]=yes; else FOLDER_OK["$p"]=no; fi
    fi
    [[ "${FOLDER_OK["$p"]}" == no ]]
}

# Compare parbit/ with .parbit/. Fills:
#   NEW (unprotected) MOD (edited since protected) DEL (parity of vanished files)
#   DROP (parity of files still there but no longer protected: ignored, emptied,
#         replaced by a symlink, unsupported name)
#   HELD (parity of files that can't be seen because their folder can't be read)
#   MOV_FROM/MOV_TO (moved or renamed: a vanished and a new file with the same size+mtime)
#   STALE_R (protected with a different redundancy) BADNAME (names with a newline)
#   UNCH IGNORED EMPTY DATA_BYTES
scan() {
    NEW=() MOD=() DEL=() DROP=() HELD=() MOV_FROM=() MOV_TO=() STALE_R=() BADNAME=()
    UNCH=0 IGNORED=0 EMPTY=0 DATA_BYTES=0
    local -A seen=() newst=()
    local rec rel size t k incomplete=0 keep
    load_ignore
    drive_ignores_case
    # a single find for the whole tree (one stat per file would mean two forks
    # per file); "-type f" already leaves out symlinks. Sorted by path.
    while IFS= read -r -d '' rec; do
        size="${rec%% *}"; rec="${rec#* }"; t="${rec%% *}"; rel="${rec#* }"
        if is_ignored "$rel"; then ((IGNORED++)); continue; fi
        ((size)) || { ((EMPTY++)); continue; }
        if [[ "$rel" == *$'\n'* ]]; then BADNAME+=("$rel"); continue; fi
        seen["$rel"]="$rel"; ((NOCASE)) && seen["${rel,,}"]="$rel"
        fmt_state "$size" "$t"
        DATA_BYTES=$(( DATA_BYTES + size ))
        if ! meta_get "$STORE/$rel"; then NEW+=("$rel"); newst["$rel"]="$ST"
        elif ! same_time "$M_STATE" "$ST"; then MOD+=("$rel")
        else
            ((UNCH++))
            [[ "$M_R" != "$REDUNDANCY" ]] && STALE_R+=("$rel")
        fi
    done < <(find "$DATA" -ignore_readdir_race -type f -printf '%s %T@ %P\0' | sort -z -t ' ' -k3)
    wait "$!" || incomplete=1   # find could not read everything
    while IFS= read -r -d '' rel; do
        [[ "${seen["$rel"]-}" == "$rel" ]] && continue   # (under a key in lower case there is the name with its real case)
        if [[ -e "$DATA/$rel" || -L "$DATA/$rel" ]]; then
            if ((NOCASE)); then   # exFAT, FAT: the same file (and parity folder), whose name changed only in case?
                k="${seen["${rel,,}"]-}"; [[ -z "$k" ]] || { AS_STORED["$k"]="$rel"; continue; }
                # (the shell may not know both cases of a letter, but the drive has found the file)
                [[ -f "$DATA/$rel" && -s "$DATA/$rel" && ! -L "$DATA/$rel" ]] && ! is_ignored "$rel" && continue
            fi
            DROP+=("$rel")
        elif ((incomplete)) && out_of_reach "$rel"; then HELD+=("$rel")
        else DEL+=("$rel"); fi
    done < <(list_protected)

    # moves: pair vanished and new files by what they have in common, only when unambiguous.
    # First with the same name (it tells apart equal files in a renamed folder), then under
    # any name, then with a time that only looks different (time zone, other system).
    local pass
    for pass in same_name any_name any_zone; do
        ((${#DEL[@]} && ${#NEW[@]})) || return 0
        local -A delkey=() dcount=() ncount=() gone=() came=()
        for rel in "${DEL[@]}"; do
            meta_get "$STORE/$rel" && move_key $pass "$M_STATE" "$rel" || continue
            delkey["$KEY"]="$rel"; dcount["$KEY"]=$(( ${dcount["$KEY"]:-0} + 1 ))
        done
        for rel in "${NEW[@]}"; do
            move_key $pass "${newst["$rel"]}" "$rel" && ncount["$KEY"]=$(( ${ncount["$KEY"]:-0} + 1 ))
        done
        for rel in "${NEW[@]}"; do
            move_key $pass "${newst["$rel"]}" "$rel" || continue
            [[ -n "${delkey["$KEY"]+x}" && "${dcount["$KEY"]}" == 1 && "${ncount["$KEY"]}" == 1 ]] || continue
            k="${delkey["$KEY"]}"
            [[ $pass != any_zone ]] || { meta_get "$STORE/$k" && clock_shift "$M_STATE" "${newst["$rel"]}"; } || continue
            MOV_FROM+=("$k"); MOV_TO+=("$rel"); gone["$k"]=1; came["$rel"]=1
        done
        keep=(); for rel in "${NEW[@]}"; do [[ -n "${came["$rel"]+x}" ]] || keep+=("$rel"); done; NEW=("${keep[@]}")
        keep=(); for rel in "${DEL[@]}"; do [[ -n "${gone["$rel"]+x}" ]] || keep+=("$rel"); done; DEL=("${keep[@]}")
    done
    return 0
}
move_key() { # pass state rel -> KEY
    case $1 in
        same_name) KEY="$2/${3##*/}" ;;
        any_name)  KEY="$2" ;;
        any_zone)  [[ "$2" =~ ^([0-9]+)\ ([0-9]+)\. ]] || return 1     # the even second within a quarter of an hour
                   KEY="${BASH_REMATCH[1]} $(( 10#${BASH_REMATCH[2]} % 900 / 2 ))" ;;
    esac
}

print_list() { # color symbol limit items...
    local c="$1" s="$2" lim="$3" n=0 r; shift 3
    for r in "$@"; do
        if ((lim && n >= lim)); then printf '    %s… and %d more (use -v to list all)%s\n' "$D" $(($# - n)) "$N"; break; fi
        printf '    %s%s%s %s\n' "$c" "$s" "$N" "$r"; ((n++))
    done
}

print_held() { # limit
    ((${#HELD[@]})) || return 0
    warn "${RED}$(plural ${#HELD[@]} "protected file") out of reach${N}: the folder can't be read (permissions or disk error), and the parity is kept:"
    print_list "$RED" '!' "$1" "${HELD[@]}"
}

print_plan() { # show what update would do
    local lim=10; ((VERBOSE)) && lim=0
    if (( ${#BADNAME[@]} )); then
        warn "${YEL}$(plural ${#BADNAME[@]} file) not protected: the name contains a line break${N} (rename to protect):"
        print_list "$YEL" '!' "$lim" "${BADNAME[@]}"
    fi
    print_held "$lim"
    if (( ${#NEW[@]} + ${#MOD[@]} + ${#DEL[@]} + ${#DROP[@]} + ${#MOV_TO[@]} == 0 )); then
        ((${#HELD[@]})) || say "${GRN}Everything is up to date${N} ($UNCH files protected)."
        ((${#STALE_R[@]})) && say "${YEL}${#STALE_R[@]} files use a different redundancy than ${REDUNDANCY}%${N} — 'update --rebuild' to redo them."
        return 0
    fi
    ((${#NEW[@]})) && { say "${B}${#NEW[@]} new${N} $(noun ${#NEW[@]} file) to protect:"; print_list "$GRN" + "$lim" "${NEW[@]}"; }
    ((${#MOD[@]})) && { say "${B}${#MOD[@]} modified${N} $(noun ${#MOD[@]} file) to refresh:"; print_list "$YEL" '~' "$lim" "${MOD[@]}"; }
    ((${#DEL[@]})) && { say "${B}${#DEL[@]} deleted${N} $(noun ${#DEL[@]} file), parity to remove:"; print_list "$RED" - "$lim" "${DEL[@]}"; }
    ((${#DROP[@]})) && { say "${B}${#DROP[@]} no longer protected${N} (now ignored, empty or a link), parity to remove:"; print_list "$RED" - "$lim" "${DROP[@]}"; }
    if ((${#MOV_TO[@]})); then
        local mv=() j
        for j in "${!MOV_TO[@]}"; do mv+=("${MOV_FROM[j]}  →  ${MOV_TO[j]}"); done
        say "${B}${#MOV_TO[@]} moved/renamed${N} $(noun ${#MOV_TO[@]} file), parity follows them (nothing to recompute):"
        print_list "$CYN" '→' "$lim" "${mv[@]}"
    fi
    return 0
}

# ---------------------------------------------------------------- update

cmd_update() { # [--rebuild]
    local rebuild=0 rel d f i=0 errors=0 added=0 refreshed=0 removed=0 t0=$SECONDS skip_del=0
    [[ "${1:-}" == --rebuild ]] && rebuild=1
    scan

    if ((DRY_RUN)); then
        say "${CYN}Dry run — nothing will be changed.${N}"; print_plan
        ((rebuild && ${#STALE_R[@]})) && say "$(plural ${#STALE_R[@]} file) would be rebuilt at ${REDUNDANCY}%."
        return 0
    fi
    if ((${#BADNAME[@]} && ! IN_MENU)); then
        warn "${YEL}$(plural ${#BADNAME[@]} file) not protected: the name contains a line break${N} (rename to protect):"
        print_list "$YEL" '!' 10 "${BADNAME[@]}"
    fi
    ((IN_MENU)) || print_held 10
    if ((IN_MENU)); then
        print_plan
        (( ${#NEW[@]} + ${#MOD[@]} + ${#DEL[@]} + ${#DROP[@]} + ${#MOV_TO[@]} + (rebuild ? ${#STALE_R[@]} : 0) == 0 )) && return 0
        ask "Proceed?" y || { say "Cancelled."; return 0; }
    fi

    mkdir -p "$STORE"

    # moved/renamed files: move their parity folder, remember the name inside the set
    local moved=0 j from to dst name; local -A shifted=()   # shifted: moved, and with another time
    for j in "${!MOV_TO[@]}"; do
        from="${MOV_FROM[j]}" to="${MOV_TO[j]}" dst="$STORE/${MOV_TO[j]}"
        if [[ -e "$dst" ]]; then NEW+=("$to"); DEL+=("$from"); continue; fi   # mirror path busy: treat as new + deleted
        meta_get "$STORE/$from"
        if (( M_ALIAS )); then name="$M_NAME"; else name="${M_NAME:-$from}"; fi
        # the name goes in first: if the run stops here, both the old and the new place make sense
        if ! { meta_write "$STORE/$from" "$M_STATE" "$M_R" "$M_ALIAS" "$name" &&
               mkdir -p -- "${dst%/*}" && mv -T -- "$STORE/$from" "$dst"; }; then
            warn "${RED}! ERROR${N} moving the parity of $from"; log "ERROR moving parity: $from -> $to"
            ((errors++)); continue
        fi
        say "${CYN}→${N} moved: $from → $to"; log "moved: $from -> $to"
        ((moved++)); file_state "$DATA/$to" && [[ "$ST" != "$M_STATE" ]] && shifted["$to"]=1
    done

    # 0) same size but new timestamp: check the content before rebuilding, so a
    #    time-zone shift or a "touch" doesn't bake existing damage into new parity
    local mod=() suspect=() restamped=0 old st rc n=0
    for rel in "${MOD[@]}" "${!shifted[@]}"; do
        ((n++))
        file_state "$DATA/$rel" || continue
        st="$ST"; meta_get "$STORE/$rel"; old="$M_STATE"
        if [[ "${st%% *}" == "${old%% *}" ]]; then
            progress "$n" "$((${#MOD[@]} + ${#shifted[@]}))" "checking $rel"
            par2_check "$rel"; rc=$?
            if ((rc == 0)); then
                meta_restamp "$STORE/$rel" "$st"
                say "${D}= timestamp changed, content intact: $rel${N}"; log "restamped: $rel"
                ((restamped++)); continue
            fi
            if ((rc == 9)); then
                warn "${RED}! not checked, $CHECK_OUT${N} (parity kept): $rel"
                log "ERROR not checked, $CHECK_OUT, parity kept: $rel"; ((errors++)); continue
            fi
            if ((UNREADABLE)); then
                warn "${RED}✘ DAMAGED${N} (unreadable sectors, parity kept): $rel"
                log "damaged, unreadable sectors, parity kept: $rel"
                suspect+=("$rel"); continue
            fi
            # (a "moved" file with nothing in common is another file, after all)
            if ((rc == 1 || rc == 2)) && clock_shift "$old" "$st" && ! ((rc == 2 && ${shifted["$rel"]:-0})); then
                warn "${RED}✘ DAMAGED${N} (its time only moved as by a time zone or another file system, parity kept): $rel"
                log "damaged after a time-zone or file-system change, parity kept: $rel"
                suspect+=("$rel"); continue
            fi
        fi
        mod+=("$rel")
    done
    local todo=("${NEW[@]}" "${mod[@]}")

    # --rebuild: these files were not edited, so new parity must come from intact
    # content; a damaged one keeps its old parity (so it stays repairable)
    if ((rebuild)); then
        n=0
        for rel in "${STALE_R[@]}"; do
            progress "$((++n))" "${#STALE_R[@]}" "checking $rel"
            par2_check "$rel"; rc=$?
            if ((rc == 0)); then todo+=("$rel"); continue; fi
            if ((rc > 2)); then
                warn "${RED}! could not be checked${N} (not rebuilt; try 'repair'): $rel"; par2_errors "$CHECK_OUT"
                log "ERROR checking before a rebuild ($rc): $rel"; ((errors++)); continue
            fi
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
        local total=$(( UNCH + ${#MOD[@]} + ${#DEL[@]} + ${#DROP[@]} + ${#HELD[@]} + moved )) pct
        pct=$(( ${#DEL[@]} * 100 / total ))
        if (( pct == 100 || (total >= 5 && pct >= DELETE_GUARD) )); then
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
    local had
    for rel in "${todo[@]}"; do
        ((i++)); progress "$i" "${#todo[@]}" "$rel"
        [[ -f "$DATA/$rel" ]] || continue
        had=0; [[ -f "$STORE/$rel/$META" ]] && had=1
        if make_parity "$rel"; then
            if ((had)); then say "${YEL}~${N} refreshed: $rel"; log "refreshed: $rel"; ((refreshed++))
            else             say "${GRN}+${N} protected: $rel"; log "protected: $rel"; ((added++)); fi
        else
            warn "${RED}! ERROR${N} on $rel:"; par2_errors "$CHECK_OUT"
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
    ((${#HELD[@]})) && summary+=", ${#HELD[@]} out of reach"
    say "${B}Update:${N} $summary ($((SECONDS - t0))s)."
    if ((${#suspect[@]})); then
        warn "${YEL}Run 'repair' to fix the damaged $(noun ${#suspect[@]} file) listed above.${N}"
        notify problem "parbit: $(plural ${#suspect[@]} "damaged file")" "Found during update, repairable with 'parbit.sh repair':
$(short_list "${suspect[@]}")"
    fi
    state_set last_update "$(date '+%F %T')"
    state_set last_update_result "$summary"
    [[ -n "$(state_get first_update || true)" ]] || state_set first_update "$(date '+%F %T')"
    verify_overdue && say "${YEL}Reminder:${N} no full verify for $VERIFY_DAYS days. Run 'verify' (or 'repair')."
    if ((${#HELD[@]})); then
        log "out of reach (folder can't be read), parity kept: $(plural ${#HELD[@]} file)"
        notify problem "parbit: $(plural ${#HELD[@]} file) out of reach" "The folder can't be read (permissions or disk error); parity was kept.
$(short_list "${HELD[@]}")"
    fi
    ((errors)) && notify problem "parbit: update errors" "$(plural $errors file) could not be protected, see $LOG"
    (( errors + ${#HELD[@]} )) && return 2
    ((${#suspect[@]})) && return 1
    (( added + refreshed + removed + moved )) && notify info "parbit: update done" "$summary"
    return 0
}

# ---------------------------------------------------------------- verify / repair

# What the last check saw, for the repair that may follow (also later, after a question)
declare -A CHECKED=() BAD_SECTORS=()   # rel -> state; rel -> 1 if parts of it can't be read
AUTO=0                                 # 1 in scheduled runs
REPAIRING="$SCRIPT_DIR/.parbit.repairing"

# Write the repaired copy over the file, in place: same inode, owner, ACLs and hard links
# (and a drive replaces a bad sector when it is written). The file is not emptied first,
# and REPAIRING says which one is being written and its time: if the power goes or the
# drive is unplugged half way, what is left still counts as damaged, not as edited, and
# "repair" can finish the job. Runs in a subshell, where Ctrl+C waits for the end.
write_back() { # rel repaired-copy
    trap '' INT TERM HUP
    local f="$DATA/$1" mt mode rc=0
    mt="$(stat -c %.9Y -- "$f")" && mode="$(stat -c %a -- "$f")" &&
        printf '%s\0%s\0%s\0' "$1" "$mt" "$mode" >"$REPAIRING" && sync -- "$REPAIRING" || return 1
    [[ -w "$f" ]] || chmod -- u+w "$f"
    cat -- "$2" 1<>"$f" && sync -- "$f" && cmp -- "$2" "$f" || rc=1
    touch -m -d "@$mt" -- "$f"; chmod -- "$mode" "$f" 2>/dev/null
    rm -f -- "$REPAIRING"
    return $rc
}
recover_repair() { # after a run that stopped while writing: give the file its old time and mode back
    [[ -f "$REPAIRING" ]] || return 0
    local rel='' mt='' mode=''
    { IFS= read -r -d '' rel; IFS= read -r -d '' mt; IFS= read -r -d '' mode; } <"$REPAIRING"
    meta_get "$STORE/$rel"
    # ours is a file of the same size, last written not long after the marker (1 MB/s at worst):
    # otherwise it was edited or replaced since then, and it must stay as it is
    if [[ -n "$mt" && -f "$DATA/$rel" ]] && file_state "$DATA/$rel" && [[ "${ST%% *}" == "${M_STATE%% *}" ]] &&
       (( $(stat -c %Y -- "$DATA/$rel") <= $(stat -c %Y -- "$REPAIRING") + 60 + ${ST%% *} / 1000000 )); then
        touch -m -d "@$mt" -- "$DATA/$rel" || return 0   # try again next time
        [[ -z "$mode" ]] || chmod -- "$mode" "$DATA/$rel" 2>/dev/null
        warn "${YEL}The repair of $rel was interrupted:${N} run 'repair' to finish it."
        log "interrupted repair: $rel"
    fi
    rm -f -- "$REPAIRING"
}

# par2 writes a repaired file as a brand-new file (new inode, default
# permissions, hard links broken). So par2 repairs a scratch link to the file
# instead (a copy, for a file with bad sectors), and write_back does the rest.
# The reason of a failure is in REPAIR_OUT.
REPAIR_OUT=''
repair_one() { # rel -> 0 repaired, 1 failed, 2 not done and still repairable
    local rel="$1" f="$DATA/$1" d="$STORE/$1" fixed keep=0
    local q; q="$QUAR/$(date +%Y%m%d-%H%M%S)/$rel"
    set_name "$rel"; fixed="$ALIAS_DIR/$SET_NAME"
    if [[ -n "${BAD_SECTORS["$rel"]-}" ]]; then REPAIR_OUT="$(salvage_copy "$f" "$SET_NAME" 2>&1)"
    else REPAIR_OUT="$(make_alias "$f" "$SET_NAME" 2>&1)"; fi || {
        REPAIR_OUT="no space for a scratch copy of the file. $REPAIR_OUT"
        rm -rf -- "$ALIAS_DIR"; log "repair not done (scratch copy): $rel"; return 2; }

    # (one -q, not two: with two, par2 0.8 spells the odd names of set_name in another way)
    if ! REPAIR_OUT="$(par2_in "$d" repair -q -B "$ALIAS_DIR" "$PAR" 2>&1)" || [[ ! -f "$fixed" ]]; then
        rm -rf -- "$ALIAS_DIR"; log "repair failed: $rel"; return 1
    fi
    if [[ ! "$fixed" -ef "$f" ]]; then   # still the same inode = par2 changed nothing
        # the file may be in use: never write old content over something newer than the check
        if ! file_state "$f" || [[ "$ST" != "${CHECKED["$rel"]-}" ]]; then
            REPAIR_OUT="the file was modified in the meantime: run 'update'"
            rm -rf -- "$ALIAS_DIR"; log "repair not done (modified in the meantime): $rel"; return 2
        fi
        # nobody is watching a scheduled run, and what looks like damage may be an edit by a program
        # that keeps the file's time: always keep what is replaced
        [[ "$KEEP_DAMAGED" == yes ]] || ((AUTO)) && keep=1
        if ((keep)) && ! { mkdir -p -- "${q%/*}" && if [[ -n "${BAD_SECTORS["$rel"]-}" ]]
                then mv -f -- "$fixed.1" "$q.damaged"; else cp -p -- "$f" "$q.damaged"; fi; } 2>/dev/null; then
            REPAIR_OUT="could not keep a copy of the damaged file in $QUAR (disk full?)"
            rm -rf -- "$ALIAS_DIR"; rm -f -- "$q.damaged"; log "repair not done (no copy of the damaged file): $rel"; return 2
        fi
        if ! REPAIR_OUT="$(write_back "$rel" "$fixed" 2>&1)"; then
            # e.g. no permission: keep the repaired copy, the parity is still there too
            mkdir -p -- "${q%/*}" && mv -f -- "$fixed" "$q.repaired" &&
                REPAIR_OUT="could not write the repaired file over $f; repaired copy saved as $q.repaired"$'\n'"$REPAIR_OUT"
            rm -rf -- "$ALIAS_DIR"; log "repair failed (write): $rel"; return 1
        fi
    fi
    rm -rf -- "$ALIAS_DIR"
    file_state "$f" && meta_restamp "$d" "$ST"
    log "repaired: $rel"; REPAIR_OUT=''
    return 0
}

# With JOBS > 1, verify in parallel the files par2 can check where they are
# (protected under their current name, no alias) and keep the exit codes.
declare -A PRE_RC=() PRE_BLOCKS=()
precheck() { # rels...
    PRE_RC=() PRE_BLOCKS=()
    ((JOBS > 1)) || return 0
    local rel rc blocks list=() i=0
    for rel in "$@"; do
        [[ -f "$DATA/$rel" && -r "$DATA/$rel" ]] && meta_get "$STORE/$rel" || continue
        (( ! M_ALIAS )) && [[ "${M_NAME:-$rel}" == "$rel" && -z "${AS_STORED["$rel"]-}" ]] && ! needs_alias "$rel" && list+=("$rel")
    done
    ((${#list[@]} > 1)) || return 0
    while IFS=: read -r -d '' rc blocks rel; do
        PRE_RC["$rel"]="$rc"; PRE_BLOCKS["$rel"]="$blocks"; progress "$((++i))" "${#list[@]}" "$rel"
    done < <(export -f run_verify; export NOCASE; printf '%s\0' "${list[@]}" | xargs -0 -n1 -P "$JOBS" bash -c '
        run_verify "$1/$3" "$2" "$2/$3"; printf "%s:%s:%s\0" "$CHECK_RC" "$CHECK_BLOCKS" "$3"' _ "$STORE" "$DATA")
    clear_progress
}

# Turn command-line paths into prefixes relative to parbit/
FILTERS=() FILTER_USED=()
set_filters() {
    local a abs
    FILTERS=() FILTER_USED=()
    for a in "$@"; do
        abs="$(realpath -m -- "$a")"
        if [[ "$abs" == "$DATA" ]]; then FILTERS=(); return
        elif [[ "$abs" == "$DATA"/* ]]; then FILTERS+=("${abs#"$DATA"/}")
        else a="${a#./}"; a="${a#parbit/}"; FILTERS+=("${a%/}"); fi
    done
}
matches_filter() { # rel
    local j p rel="$1" found=1
    ((${#FILTERS[@]})) || return 0
    ((NOCASE)) && rel="${rel,,}"
    for j in "${!FILTERS[@]}"; do
        p="${FILTERS[j]}"; ((NOCASE)) && p="${p,,}"
        [[ "$rel" == "$p" || "$rel" == "$p"/* ]] && { FILTER_USED[j]=1; found=0; }
    done
    return $found
}

# Repair one damaged file, or redo its damaged parity, and say how it went.
# (these work on the lists of cmd_verify: repaired, damaged, lost, redone, bad_parity, unchecked)
do_repair() { # rel
    repair_one "$1"
    case $? in
        0) warn "${GRN}✓ REPAIRED:${N} $1"; repaired+=("$1") ;;
        2) warn "${YEL}✘ DAMAGED, not repaired now:${N} $1"; damaged+=("$1") ;;
        *) warn "${RED}✘ repair FAILED:${N} $1"; lost+=("$1") ;;
    esac
    [[ -z "$REPAIR_OUT" ]] || par2_errors "$REPAIR_OUT"
}
do_parity() { # rel
    if ! file_state "$DATA/$1" || [[ "$ST" != "${CHECKED["$1"]-}" ]]; then
        warn "${YEL}! parity not redone, the file was modified in the meantime (run update):${N} $1"; bad_parity+=("$1")
    elif make_parity "$1"; then
        warn "${GRN}✓ PARITY REBUILT:${N} $1"; log "parity rebuilt: $1"; redone+=("$1")
    else
        warn "${RED}! ERROR${N} rebuilding the parity of $1:"; par2_errors "$CHECK_OUT"; log "ERROR creating parity: $1"; bad_parity+=("$1")
    fi
}

not_checked() { # rel why
    warn "${RED}! NOT CHECKED, $2:${N} $1"; log "not checked, $2: $1"; unchecked+=("$1")
}

cmd_verify() { # mode(0 verify, 1 repair) [paths...]
    local fix="$1"; shift
    local ok=0 repaired=() damaged=() lost=() redone=() bad_parity=() unchecked=() stale=0 missing=0
    local rel d f st old rc why i=0 j t0=$SECONDS bytes=0 targets=() all=() again=()
    CHECKED=() BAD_SECTORS=()
    [[ -d "$STORE" ]] || { say "No parity yet: run 'update' first."; return 0; }
    drive_ignores_case
    set_filters "$@"
    mapfile -d '' all < <(list_protected)
    if ((NOCASE)); then   # call the files as they are called now, if only the case has changed
        local -A now=()
        while IFS= read -r -d '' rel; do now["${rel,,}"]="$rel"; done < <(find "$DATA" -type f -printf '%P\0' 2>/dev/null)
        for j in "${!all[@]}"; do
            rel="${all[j]}"; f="${now["${rel,,}"]-$rel}"
            [[ "$f" == "$rel" || ! -e "$DATA/$rel" ]] || { AS_STORED["$f"]="$rel"; all[j]="$f"; }
        done
    fi
    for rel in "${all[@]}"; do matches_filter "$rel" && targets+=("$rel"); done
    for j in "${!FILTERS[@]}"; do
        [[ -n "${FILTER_USED[j]-}" ]] || warn "${YEL}No protected file matches:${N} ${FILTERS[j]}"
    done
    if ((! ${#targets[@]})); then
        ((${#FILTERS[@]})) && return 3
        say "No protected files."; return 0
    fi
    precheck "${targets[@]}"

    for rel in "${targets[@]}"; do
        ((i++)); progress "$i" "${#targets[@]}" "$rel"
        d="$STORE/$rel"; f="$DATA/$rel"
        if ! file_state "$f"; then
            if out_of_reach "$rel"; then not_checked "$rel" "its folder can't be read"
            else say "${D}? deleted or moved (run update): $rel${N}"; ((missing++)); fi
            continue
        fi
        st="$ST"; CHECKED["$rel"]="$st"
        meta_get "$d"; old="$M_STATE"
        if [[ "${st%% *}" != "${old%% *}" ]]; then
            # size changed = intentional edit, not corruption
            say "${D}~ modified since protected (run update): $rel${N}"; ((stale++)); continue
        fi
        rc="${PRE_RC["$rel"]-}" UNREADABLE=0
        if [[ "$rc" == [012] ]]; then CHECK_BLOCKS="${PRE_BLOCKS["$rel"]}"
        else par2_check "$rel"; rc=$?; fi
        if ((rc)) && { ! file_state "$f" || [[ "$ST" != "$st" ]]; }; then
            say "${D}~ modified during the check (run update): $rel${N}"; ((stale++)); continue
        fi
        why=''; if ((UNREADABLE)); then BAD_SECTORS["$rel"]=1; why=" (parts of it can't be read: the drive may be failing)"; fi

        if ((rc != 9)) && ! same_time "$old" "$st"; then
            # same size, new timestamp: time-zone shift, "touch", or a same-size edit
            if ((rc == 0)); then
                meta_restamp "$d" "$st"; log "restamped: $rel"
                say "${D}= timestamp changed, content intact: $rel${N}"
            elif ((! UNREADABLE)) && ! clock_shift "$old" "$st"; then
                say "${D}~ modified since protected (run update): $rel${N}"; ((stale++)); continue
            fi
            # only its time moved, and it is damaged: real damage, handled below
        fi
        bytes=$(( bytes + ${st%% *} ))

        case $rc in
            0)  ((ok++))
                if parity_damaged "$d" "$CHECK_BLOCKS"; then
                    warn "${YEL}✘ PARITY DAMAGED (the file is intact):${N} $rel"; log "parity damaged, file intact: $rel"
                    if ((fix)); then do_parity "$rel"; else bad_parity+=("$rel"); fi
                fi ;;
            1)  if ((fix)); then
                    [[ -z "$why" ]] || warn "${YEL}✘ DAMAGED${N}$why: $rel"
                    do_repair "$rel"
                else
                    warn "${YEL}✘ DAMAGED (repairable):${N} $rel$why"; log "damaged (repairable): $rel$why"
                    damaged+=("$rel")
                fi ;;
            2)  warn "${RED}✘ DAMAGED (NOT repairable, too much damage):${N} $rel$why"; log "damaged, NOT repairable: $rel$why"
                lost+=("$rel") ;;
            9)  not_checked "$rel" "$CHECK_OUT" ;;
            *)  if ((rc == 4)) && cat -- "$d"/data*.par2 >/dev/null 2>&1; then
                    # par2 found nothing to work with (e.g. the power went while it was being written):
                    # the file can't be checked, and only new parity can protect it from now on
                    warn "${YEL}✘ PARITY UNUSABLE (the file can't be checked: open it to see if it is fine):${N} $rel"
                    log "parity unusable, file not checked: $rel"
                    if ((fix)); then do_parity "$rel"; else bad_parity+=("$rel"); fi
                else
                    warn "${RED}! par2 error ($rc)${N} on $rel:"; par2_errors "$CHECK_OUT"; log "par2 error ($rc): $rel"
                    lost+=("$rel")
                fi ;;
        esac
    done
    clear_progress
    local elapsed=$((SECONDS - t0))   # before the question below, which waits for an answer

    # verify found damage in a terminal: offer to repair right away
    if ((! fix && ${#damaged[@]} + ${#bad_parity[@]} && IS_TTY && ! ASSUME_YES)) &&
       ask "$(plural $((${#damaged[@]} + ${#bad_parity[@]})) "damaged file") can be repaired. Repair now?" y; then
        again=("${damaged[@]}"); damaged=(); for rel in "${again[@]}"; do do_repair "$rel"; done
        again=("${bad_parity[@]}"); bad_parity=(); for rel in "${again[@]}"; do do_parity "$rel"; done
    fi

    local summary="${ok} intact, ${#repaired[@]} repaired, ${#damaged[@]} damaged, ${#lost[@]} unrecoverable" extra=''
    ((${#redone[@]})) && extra+=", ${#redone[@]} with parity rebuilt"
    ((${#bad_parity[@]})) && extra+=", ${#bad_parity[@]} with damaged parity"
    ((${#unchecked[@]})) && extra+=", ${#unchecked[@]} not checked"
    summary+="$extra"
    say ""
    say "${B}Checked${N} $(plural ${#targets[@]} file) ($(human "$bytes")) in ${elapsed}s:" \
        "${GRN}$ok intact${N}, ${GRN}${#repaired[@]} repaired${N}," \
        "${YEL}${#damaged[@]} damaged${N}, ${RED}${#lost[@]} unrecoverable${N}${YEL}$extra${N}"
    if ((! ${#FILTERS[@]})); then
        scan
        (( stale + missing + ${#NEW[@]} )) &&
            say "${D}Out of date: $stale modified, $missing deleted/moved, ${#NEW[@]} unprotected → run 'update'${N}"
        # if every file was missing or edited, nothing was verified
        if (( stale + missing + ${#unchecked[@]} < ${#targets[@]} )); then
            state_set last_verify "$(date '+%F %T')"; state_set last_verify_result "$summary"
        fi
    fi
    log "verify: $summary"

    extra=''; ((AUTO)) && extra=$'\n'"The versions they replaced are in .parbit-quarantine/"
    ((${#repaired[@]})) && notify problem "parbit: $(plural ${#repaired[@]} file) repaired" "$(short_list "${repaired[@]}")$extra"
    ((${#redone[@]}))   && notify problem "parbit: parity rebuilt" "$(short_list "${redone[@]}")"
    ((${#damaged[@]} + ${#bad_parity[@]})) &&
        notify problem "parbit: $(plural $((${#damaged[@]} + ${#bad_parity[@]})) "damaged file")" "Repairable with 'parbit.sh repair':
$(short_list "${damaged[@]}" "${bad_parity[@]}")"
    ((${#lost[@]}))     && notify problem "parbit: $(plural ${#lost[@]} "UNRECOVERABLE file")" "$(short_list "${lost[@]}")"
    ((${#unchecked[@]})) && notify problem "parbit: $(plural ${#unchecked[@]} file) not checked" "No permission, disk error or no space (see 'parbit.sh log'):
$(short_list "${unchecked[@]}")"
    (( ${#repaired[@]} + ${#redone[@]} + ${#damaged[@]} + ${#bad_parity[@]} + ${#lost[@]} + ${#unchecked[@]} == 0 )) &&
        notify info "parbit: all files intact" "$(plural "$ok" file) checked"

    (( ${#lost[@]} + ${#unchecked[@]} )) && return 2
    (( ${#damaged[@]} + ${#bad_parity[@]} )) && return 1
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
    local prot=$(( UNCH + ${#MOD[@]} + ${#MOV_TO[@]} + ${#HELD[@]} )) pbytes qbytes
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
    ((${#HELD[@]})) && say "  ${RED}Out of reach      ${#HELD[@]} files: their folder can't be read${N}"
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
    warn "This deletes the parity of $(plural $n file) ($(human "$(dir_bytes "$STORE")")). Your data is not touched."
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
    AUTO=1
    cmd_update; rc1=$?
    if [[ "$AUTO_REPAIR" == yes ]]; then cmd_verify 1; else cmd_verify 0; fi; rc2=$?
    ((rc1 == 1)) && rc1=0   # damage seen by update: the full check has just seen it too, and tells how it ended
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
    # systemd refuses a program whose path has quotes or wildcards (even "/media/L'archivio"),
    # so the script is an argument of bash; there, these are special: \ " % $
    local exe="$SCRIPT" ch
    for ch in '\' '"'; do exe="${exe//"$ch"/"\\$ch"}"; done
    exe="${exe//%/%%}"; exe="${exe//\$/\$\$}"
    mkdir -p "$UNIT_DIR"
    cat >"$UNIT_DIR/$UNIT.service" <<EOF
[Unit]
Description=parbit: protect and check files in ${SCRIPT_DIR//%/%%}/parbit
# skip quietly (no failure) while the drive is not mounted
ConditionPathIsDirectory=${DATA//%/%%}

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash "$exe" auto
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
    printf -v "$k" '%s' "$v"; [[ "$k" == REDUNDANCY ]] && SAVED_REDUNDANCY="$v"
    save_config 2>/dev/null || { warn "${RED}Not saved:${N} can't write $CONF (disk full or read-only?)"; return 3; }
    log "config: $k=$v"; say "$k = $v"
    if [[ "$k" == REDUNDANCY ]]; then
        say "Existing parity keeps its old redundancy; new and edited files use ${v}%."
        if ask "Rebuild all existing parity at ${v}% now?" n; then
            ((LOCKED)) || start_run update
            local IN_MENU=0; cmd_update --rebuild
            return
        fi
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
        local ed; read -ra ed <<<"${VISUAL:-${EDITOR:-nano}}"          # may have options: "code --wait"
        "${ed[@]}" "$IGNORE_FILE" </dev/tty 9>&- || warn "To edit the list: $IGNORE_FILE"   # 9: the lock, not for the editor to keep
        scan
        say "Ignored files now: $IGNORED.  Pending: ${#NEW[@]} new, ${#MOD[@]} modified, $(( ${#DEL[@]} + ${#DROP[@]} )) to drop."
    else
        cat "$IGNORE_FILE"
    fi
    return 0
}

cmd_log() { # [lines]
    [[ -f "$LOG" || -f "$LOG.1" ]] || { say "Log is empty."; return 0; }
    local n="${1:-40}"
    [[ "$n" =~ ^[0-9]+$ ]] || die "log: lines must be a number"
    cat -- "$LOG.1" "$LOG" 2>/dev/null | tail -n "$n" | sed -E \
        -e "s/(ERROR|FAILED|NOT repairable|UNRECOVERABLE|damaged)/${RED}\1${N}/" \
        -e "s/(repaired|protected)/${GRN}\1${N}/" -e "s/^([0-9-]+ [0-9:]+)/${D}\1${N}/"
    return 0
}

# ---------------------------------------------------------------- menu

# One key -> KEY. The keys that send several characters (arrows, F1…) are dropped: their
# first one is the same as Esc.
read_key() { # prompt
    local rest
    read -rsn1 -p "$1" KEY </dev/tty || exit 0   # the terminal is gone
    if [[ "$KEY" == $'\e' ]] && read -rsn1 -t 0.05 rest </dev/tty; then
        while read -rsn1 -t 0.01 rest </dev/tty; do :; done; KEY=''
    fi
    echo
}

menu_header() {
    scan
    local prot=$(( UNCH + ${#MOD[@]} + ${#MOV_TO[@]} + ${#HELD[@]} )) pend=$(( ${#NEW[@]} + ${#MOD[@]} + ${#DEL[@]} + ${#DROP[@]} + ${#MOV_TO[@]} ))
    printf '\e[H\e[2J'
    say "${B}${CYN}parbit${N} $VERSION  ${D}$SCRIPT_DIR${N}"
    say "  ${B}$prot${N} files protected ($(human "$DATA_BYTES")), redundancy ${REDUNDANCY}%"
    if ((pend)); then say "  ${YEL}Pending: ${#NEW[@]} new, ${#MOD[@]} modified, ${#DEL[@]} deleted, ${#MOV_TO[@]} moved${N}"
    elif ((! ${#HELD[@]})); then say "  ${GRN}Parity up to date${N}"; fi
    ((${#HELD[@]})) && say "  ${RED}${#HELD[@]} files out of reach: their folder can't be read${N}"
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
        read_key "› "
        case "$KEY" in
            1) cmd_update; pause ;;
            2) cmd_verify 0; pause ;;
            3) cmd_verify 1; pause ;;
            4) VERBOSE=1 cmd_status; pause ;;
            5) local p; read -r -e -p "Path inside parbit/: " p </dev/tty
               if [[ -n "$p" && -e "$DATA/$p" ]]; then cmd_verify 0 "$DATA/$p"
               elif [[ -n "$p" && -e "$p" ]]; then cmd_verify 0 "$p"
               elif [[ -n "$p" ]]; then warn "Not found: $p"; fi
               pause ;;
            6) menu_settings ;;
            7) cmd_ignore; pause ;;
            8) ( cmd_schedule ); pause ;;      # in a subshell: an error must not close the menu
            9) cmd_log 40; pause ;;
            0) cmd_reset; pause ;;
            h|H|\?) usage; pause ;;
            q|Q|$'\e') printf '\e[H\e[2J'; exit 0 ;;
        esac
    done
}

new_value() { # key question
    local v; read -r -p "$2 [${!1}]: " v </dev/tty || return 0
    [[ -n "$v" ]] || return 0
    if valid "$1" "$v"; then cmd_config "$1" "$v"; else warn "Not a valid value: $v"; fi
    pause
}

menu_settings() {
    local v
    while :; do
        printf '\e[H\e[2J'
        say "${B}Settings${N}  ${D}($CONF)${N}"
        say ""
        say "  ${B}1${N}  Redundancy            ${CYN}${REDUNDANCY}%${N}   ${D}recovery data per file; damage up to ~this % is fixable${N}"
        say "  ${B}2${N}  Notifications         ${CYN}$NOTIFY${N}   ${D}all / problems / off${N}"
        say "  ${B}3${N}  Keep damaged copies   ${CYN}$KEEP_DAMAGED${N}   ${D}in .parbit-quarantine, after a repair (scheduled runs: always)${N}"
        say "  ${B}4${N}  Scheduled runs repair ${CYN}$AUTO_REPAIR${N}   ${D}no = scheduled runs only verify and notify${N}"
        say "  ${B}5${N}  Mass-deletion guard   ${CYN}${DELETE_GUARD}%${N}   ${D}ask before dropping parity if this many files vanish${N}"
        say "  ${B}6${N}  Verify reminder       ${CYN}${VERIFY_REMIND} days${N}   ${D}warn when the last full verify is older (0 = off)${N}"
        say "  ${B}7${N}  Parallel verify jobs  ${CYN}${JOBS}${N}   ${D}files checked at once (SSD: try $(nproc 2>/dev/null || echo 4); HDD: 1)${N}"
        say "  ${B}b${N}  Back"
        read_key "› "
        case "$KEY" in
            1) new_value REDUNDANCY "Redundancy % (1-100)" ;;
            2) case "$NOTIFY" in all) v=problems ;; problems) v=off ;; *) v=all ;; esac; cmd_config NOTIFY "$v" >/dev/null ;;
            3) [[ "$KEEP_DAMAGED" == yes ]] && v=no || v=yes; cmd_config KEEP_DAMAGED "$v" >/dev/null ;;
            4) [[ "$AUTO_REPAIR" == yes ]] && v=no || v=yes; cmd_config AUTO_REPAIR "$v" >/dev/null ;;
            5) new_value DELETE_GUARD "Guard % (1-100)" ;;
            6) new_value VERIFY_REMIND "Remind after how many days (0 = off)" ;;
            7) new_value JOBS "Parallel jobs (1-64)" ;;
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
  -n, --dry-run   show what 'update' would do without changing anything (update only)
  -v, --verbose   list every file (status, dry run)
  -q, --quiet     only print problems
      --no-color  disable colors (also NO_COLOR=1)
  -V, --version   print the version

${B}Exit codes:${N} 0 ok, 1 damaged but repairable, 2 unrecoverable/errors, 3 usage error
${B}Environment:${N} PARBIT_REDUNDANCY overrides the redundancy setting
EOF
}

cleanup() { clear_progress; [[ "$ATTACH_MODE" == renamed ]] && detach; rm -rf -- "$TMP" "$ALIAS_DIR"; }
trap 'cleanup; printf "\nInterrupted.\n" >&2; exit 130' INT TERM HUP

ARGS=() OPTIONS=1
for a in "$@"; do
    if ((! OPTIONS)); then ARGS+=("$a"); continue; fi
    case "$a" in
        -y|--yes)      ASSUME_YES=1 ;;
        -n|--dry-run)  DRY_RUN=1 ;;
        -v|--verbose)  VERBOSE=1 ;;
        -q|--quiet)    QUIET=1 ;;
        --no-color)    COLOR=0 ;;
        -V|--version)  echo "parbit $VERSION"; exit 0 ;;
        -h|--help)     ARGS=(help) ; break ;;
        --rebuild)     ARGS+=("$a") ;;
        --)            OPTIONS=0 ;;       # what follows are paths, even if they start with "-"
        -?*)           COLOR=0; init_colors; die "unknown option '$a' (see 'help')" ;;
        *)             ARGS+=("$a") ;;
    esac
done
set -- "${ARGS[@]}"
init_colors
load_config

if (($# == 0)); then
    if ((IS_TTY && ! DRY_RUN)); then set -- menu; else set -- update; fi
fi
cmd="$1"; shift

# a mistyped argument must not be ignored: "update --rebiuld" would look done, "-n repair" would repair
max=0
case "$cmd" in
    update) [[ $# == 0 || ( $# == 1 && "$1" == --rebuild ) ]] || die "update: unexpected argument '${*: -1}' (only --rebuild)" ; max=1 ;;
    verify|repair) max=$# ;;
    config) max=2 ;;
    schedule|log) max=1 ;;
    menu|status|auto|ignore|reset|help) ;;
    *) usage >&2; exit 3 ;;
esac
(($# <= max)) || die "$cmd: unexpected argument '${!#}'"
if ((DRY_RUN)) && [[ "$cmd" != @(update|status|log|help) ]]; then die "-n works only with 'update'"; fi

LOCKED=0
start_run() { # command: what every command that reads or changes the parity needs first
    command -v par2 >/dev/null || die "par2 not found. Install it with: sudo pacman -S par2cmdline (Arch), sudo apt install par2 (Debian, Ubuntu), sudo dnf install par2cmdline (Fedora)"
    if [[ ! -d "$DATA" && "$1" != menu && "$1" != schedule ]]; then
        say "No 'parbit' folder next to the script ($SCRIPT_DIR): nothing to do."; exit 0
    fi
    if ! { exec 9>"$LOCK"; } 2>/dev/null; then
        [[ "$1" == auto ]] && notify problem "parbit: can't write in $SCRIPT_DIR" "The scheduled check could not run: is the drive read-only (it may be failing), or are the files of another user?"
        die "can't write in $SCRIPT_DIR: is the drive read-only, or .parbit.lock of another user?"
    fi
    if ! flock -n 9; then
        [[ "$1" == auto ]] && { log "auto: skipped, another instance is running"; exit 0; }
        die "another instance is already running."
    fi
    LOCKED=1
    rotate_log
    rm -rf -- "$TMP" "$ALIAS_DIR"   # left by an interrupted run
    [[ -d "$DATA" ]] && { recover_journal; recover_repair; }
    return 0
}

case "$cmd" in
    help) usage; exit 0 ;;
    log)  cmd_log "$@"; exit ;;
    config) cmd_config "$@"; exit ;;
esac

start_run "$cmd"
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
esac
