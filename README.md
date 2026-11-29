# Parbit

Protects the files in a `parbit/` folder against bit rot and bad sectors using
[par2](https://github.com/Parchive/par2cmdline). Parity is kept per file, so adding,
editing or deleting a file only touches its own parity.

Runs on **Linux** (`parbit.sh`) and **Windows** (`parbit.bat`, beta, see
[Windows](#windows)), with the same on-disk format: one drive can be protected and
checked from both.

## Download

Get `Parbit-<version>.zip` from the [latest release](https://github.com/anto294/Parbit/releases/latest)
and unpack it at the root of the drive (or anywhere): you get the scripts, the Windows
`par2.exe` and an empty `parbit/` folder for the files to protect.

- **Linux:** requires `par2` (Arch: `sudo pacman -S par2cmdline`, Debian/Ubuntu:
  `sudo apt install par2`). Optional: `notify-send` for desktop notifications,
  `systemctl --user` for scheduled checks.
- **Windows 10/11:** nothing to install, `par2.exe` is included.

## Quick start

Put `parbit.sh` next to a folder called `parbit/` and run it in a terminal:

```
./parbit.sh
```

That opens the interactive menu (it offers to create `parbit/` if missing):

```
parbit 2.1  /media/disk
  1520 files protected (212.4GB), redundancy 20%
  Pending: 3 new, 1 modified, 0 deleted
  Last verify: 2026-05-02 10:14:03 (208 days ago) — time for a verify
  Schedule: off

  1  Update parity        protect new/edited files, drop deleted
  2  Verify               check integrity (offers repair)
  3  Repair               verify and fix damaged files
  4  Status               details and pending changes
  5  Verify a path…       check only a file or folder
  6  Settings
  7  Ignore list
  8  Schedule automatic checks
  9  Activity log
  0  Reset (delete all parity)
  h  Help     q  Quit
```

Outside a terminal (cron, scripts) running it with no arguments does `update`.

## Commands

```
update [--rebuild]     protect new/modified files, drop parity of deleted files
                       --rebuild also redoes files made with another redundancy
verify [path…]         check integrity (all files, or just these paths);
                       in a terminal it offers to repair what it finds
repair [path…]         verify and repair damaged files
status                 protected files, sizes, pending changes, last runs
auto                   update + repair (or verify), for cron and timers
schedule [daily|weekly|monthly|off|status]
                       run 'auto' periodically with a systemd user timer
config [key [value]]   show or change settings
ignore                 edit the ignore list
log [lines]            show the activity log
reset                  delete all parity files (data is never touched)
menu | help
```

Options: `-y` yes to every question, `-n` dry run (preview `update`), `-v` list every
file, `-q` only print problems, `--no-color`, `-V` version.

Exit codes: `0` ok, `1` damaged but repairable, `2` unrecoverable or errors, `3` usage error.

## Settings

Stored in `.parbit.conf`, changed via the menu or `./parbit.sh config <key> <value>`.

| Key | Default | Meaning |
|---|---|---|
| `REDUNDANCY` | 20 | % of recovery data per file (`PARBIT_REDUNDANCY` env overrides) |
| `NOTIFY` | problems | desktop notifications: `all`, `problems`, `off` |
| `KEEP_DAMAGED` | no | `yes`: keep damaged copies in `.parbit-quarantine/` after a repair |
| `AUTO_REPAIR` | yes | `no`: scheduled runs only verify and notify |
| `DELETE_GUARD` | 50 | if this % of protected files vanished, ask before dropping their parity |
| `VERIFY_REMIND` | 180 | remind when the last full verify is older than this many days (0 = off) |
| `JOBS` | 1 | files verified in parallel; on an SSD with many small files try the CPU count, on a hard disk keep 1 |

Changing the redundancy only applies to new/edited files; `update --rebuild` (or the
prompt shown when you change it) redoes the existing ones. Each file is verified before
its parity is rebuilt: a damaged one keeps its old parity, so it can still be repaired.

## Ignore list

`.parbitignore`, one pattern per line (`./parbit.sh ignore` opens it in your editor):

```
*.tmp          files with this name at any depth
cache          a file or folder called "cache" at any depth
videos/*.mkv   a path pattern
```

Empty files and symlinks are never protected, nor are files whose name contains a line
break (they are listed with a warning). When a file that had parity becomes ignored,
empty or a symlink, its parity is dropped at the next `update` (this does not trigger
the mass-deletion guard).

## How it works

- Parity lives in the hidden folder `.parbit/`, which mirrors `parbit/`: each file gets
  its own folder, e.g. `parbit/photos/a.jpg` → `.parbit/photos/a.jpg/{data.par2, data.vol*.par2, .parbit-meta}`.
- `.parbit-meta` records size, modification time and redundancy at protection time:
  - size/mtime changed → you edited the file; `update` rebuilds its parity.
  - size/mtime unchanged but content differs → bit rot; `verify` reports it, `repair` fixes it.
- **Moved or renamed files** (a vanished and a new file with the same size and mtime,
  when the match is unambiguous) are not re-protected: `update` just moves their parity
  folder, which is instant and keeps the original parity, so earlier damage can't be
  baked in. The parity set keeps the old name (`name=` in `.parbit-meta`); during
  `verify`/`repair` the file is renamed back to it for the moment par2 needs, then
  returned. A journal (`.parbit.journal`) restores it at the next run if that is
  interrupted. If the old name is now taken by another file, a scratch link/copy is
  used instead.
- Same size but a new timestamp (time-zone/DST shift on exFAT/FAT drives used on
  Windows or macOS, or a `touch`) → the content is checked first: if intact only the
  timestamp is recorded; if damaged and the shift is a whole number of quarter hours,
  it is reported as damage and the old parity is kept for `repair`, never rebuilt.
- Block size is chosen per file (4 KiB blocks up to ~8 MB, 2000 blocks above), so a bad
  sector costs one block and small files don't get oversized parity.
- A repair runs par2 on a scratch link to the file, then writes the fixed content over
  the original in place: owner, permissions, ACLs and hard links are kept, the original
  mtime is restored (so the next `update` has nothing to redo), and with `KEEP_DAMAGED=yes`
  the damaged copy goes to `.parbit-quarantine/`. If the write fails (e.g. disk full) the
  repaired copy is saved there as `<name>.repaired`.
- Files whose path contains `*` or `?` (which par2 treats as wildcards) are processed
  through a temporary hard link; this is transparent.
- Parity is built in a temp folder and swapped in, so an interrupted run never leaves a
  half-written set. Only one instance runs at a time.
- **Mass-deletion guard:** if many protected files disappear at once (e.g. the drive is
  not mounted properly), their parity is kept until you confirm (`update -y`).
- Everything is logged to `.parbit.log` (rotated to `.parbit.log.1` above 1 MB); last
  runs are tracked in `.parbit.state`.

par2 protects against damage, not against losing the drive: the parity is on the same
disk as the data. Keep a separate backup of anything irreplaceable.

## Scheduling

`./parbit.sh schedule weekly` installs a systemd user timer (`~/.config/systemd/user/parbit-*.timer`)
that runs `auto` at low CPU/IO priority and notifies you of problems. While the drive is
not mounted the run is skipped quietly. Remove it with `schedule off`. For an external drive that isn't always connected, running the menu by
hand plus the verify reminder is usually more practical.

## Windows

> **Beta:** the Windows version is new and less tested than the Linux one. Please
> report problems in the [issues](https://github.com/anto294/Parbit/issues).

Copy `parbit.bat`, `parbit.ps1` and the `bin\` folder (`par2.exe`, par2cmdline 2.0.0
win-x64, GPL-2.0, license in `bin\COPYING-par2.txt`, source at
https://github.com/Parchive/par2cmdline) next to the `parbit\` folder, beside
`parbit.sh` if the drive is also used on Linux.

- Double-click `parbit.bat` for the same menu; from a terminal, `parbit.bat <command>`
  takes the same commands and options as `parbit.sh` (`parbit.bat help`).
- Needs only Windows PowerShell 5.1, built into Windows 10/11; nothing to install.
- `schedule` creates a Task Scheduler task (`parbit-xxxxxxxx`, Sunday 03:00 for
  weekly/monthly, runs late if the PC was off). Notifications are tray balloons.
- Same files as on Linux: `.parbit\`, `.parbit.conf`, `.parbitignore`, log, state and
  journal, so a run interrupted on one system is fixed by the next run on the other.
  Ignore patterns use `/` between folders and are case-sensitive on both systems.
- Repairs keep ACLs, attributes (read-only) and hard links. On exFAT/FAT drives,
  where hard links don't exist, par2 works on a scratch copy.
- A drive used by both systems with a different time zone setting: the time-zone
  shift handling described above applies.

## Tests

`./tests.sh` runs end-to-end tests with real par2 in temporary folders (simulated bit
rot, renames, time-zone shifts, wildcard names, guard, parallel verify, repair keeping
inode and permissions…). `./tests.sh rename` runs only the tests matching a word. Your
data is never touched.

On Windows: `powershell -ExecutionPolicy Bypass -File tests.ps1` runs the same tests for
`parbit.ps1`, plus a check of parity made on Linux (`tests/fixture-linux`). With
`-Export` it also writes `tests/fixture-windows`, which `./tests.sh fixture` then checks
on Linux: together they prove a drive works across both systems.

## License

MIT, see [LICENSE](LICENSE). The bundled `bin/par2.exe` is par2cmdline, GPL-2.0
([bin/README.txt](bin/README.txt)); its source is attached to every release.
