# FAQ & troubleshooting

## General

**What is bit rot, and is it real?**
Data on a drive can change without the drive reporting an error: weak magnetic or
flash cells, a sector going bad during years of storage, a faulty cable or controller.
It is rare, but over terabytes and years it happens, and most file systems (NTFS, exFAT,
ext4) cannot tell. You only find out when a file won't open.

**How is this different from a backup?**
A backup protects against losing the drive. Parbit protects against damage inside
files and repairs it from the same drive. They complement each other: a backup of
damaged files is a damaged backup, and Parbit can't help if the drive dies.

**How much space does it take?**
About `REDUNDANCY`% of your data (20% by default), plus a few KB per file. `status`
shows the exact figure. Collections of many very small files take relatively more.

**How long do update and verify take?**
Creating parity and verifying both read every file involved, so they take about as long
as reading the data (plus some CPU time). `update` only reads new and changed files;
`verify` reads everything.

**Do I need it on Btrfs or ZFS?**
Those file systems already checksum data, and with redundancy (RAID, `copies=2`) repair
it. Parbit is most useful on exFAT, NTFS, ext4 and FAT, on single external drives and
USB sticks, and for archives that move between systems.

**Can I open or use my files normally?**
Yes. They are ordinary files in an ordinary folder. Parbit never changes them except to
repair them.

**Does it work with macOS?**
No. The Linux script relies on GNU tools. It might be ported in the future.

## During use

**I edited files: will Parbit think they are damaged?**
No. A different size or modification time means an edit. Run `update` and the files get
fresh parity. `verify` reports them as `~ modified since protected` until then.

**I reorganised my folders. Will everything be recomputed?**
No. Moved and renamed files keep their parity: `update` moves it along, without reading
the files. Only if several files have the same size and timestamp, and also changed name,
Parbit can't tell them apart and protects them as new files.

**`update` says many files are missing and won't remove their parity.**
That's the mass-deletion guard: at least half of the protected files vanished at once,
which usually means a drive that's not mounted or a folder that was moved away. Check
that `parbit/` contains your files. If you really deleted them, run `update -y`.

**After plugging my drive into another computer, `update` says "timestamp changed,
content intact" for many files.**
The drive is exFAT/FAT and the other computer uses a different time zone. Parbit
checked the files: they're fine and only the new time was recorded.

**Parbit says a file is damaged, but I changed it myself.**
The program you used put the old modification time back, as VeraCrypt does for its
containers and some tag editors do as an option. To Parbit that looks like bit rot. Turn the
option off, or add the file to the ignore list. To protect the file as it is now, give it a
new time (save it again, or `touch file` on Linux) and run `update`. If a scheduled run
already put the old content back, your version is in `.parbit-quarantine/`.

**A file is "NOT CHECKED".**
Parbit could not open it. The line says why: often another program is using it (Windows), or
you have no permission to read it. It says nothing about the file being damaged.

**"PARITY DAMAGED" or "PARITY UNUSABLE"?**
The recovery data has gone bad, for example because the drive was unplugged while it was
being written. Run `repair`. If it was only *damaged*, the file was checked and is fine. If it
was *unusable*, the file could not be checked: open it before you trust it.

**A file is "DAMAGED (NOT repairable)". What now?**
More of it is damaged than the recovery data can cover. Restore it from a backup, then
run `update`. If this happens to many files, the drive may be failing: copy everything
off it and check its health (SMART: `smartctl -a`, or CrystalDiskInfo on Windows).

**Repair says "could not write the repaired file".**
You may not have permission to change it, or a program is using it. The repaired copy was
saved in `.parbit-quarantine/` as `<name>.repaired`. Copy it over the original, or fix the
problem and run `repair` again.

**The verify reminder is annoying.**
`config VERIFY_REMIND 365` for once a year, or `0` to turn it off.

**Can I run Parbit on several folders?**
Yes. Each copy of the script protects the `parbit/` folder next to it, with its own
settings and schedule.

**Can I change the folder name `parbit`?**
Not without editing the script (`DATA=` near the top). The fixed name is what makes the
script work by just being placed next to it.

## Problems

**"par2 not found"**
Install it: `sudo pacman -S par2cmdline`, `sudo apt install par2`, or
`sudo dnf install par2cmdline`. On Windows, `bin\par2.exe` must be next to `parbit.ps1`.

**"another instance is already running"**
Another Parbit run (perhaps a scheduled one, or a menu left open) is working on this folder.
Wait for it to end. The lock is released automatically when a run ends, even if it crashed.

**"can't write in …"**
The drive is mounted read-only, or the folder belongs to another user. If a drive became
read-only on its own, the system probably found errors on it: copy your files off it and
check its health.

**A run was interrupted (Ctrl+C, power loss, unplugged drive).**
Run the same command again. Half-built parity is discarded, and a file that was
temporarily renamed is put back automatically (the message `Restored …` says so). If the
run was writing a repaired file, the message `The repair of … was interrupted` tells you to
run `repair` again.

**Notifications don't appear (Linux).**
`notify-send` must be installed (package `libnotify`) and a desktop session running.
`config NOTIFY all` also notifies successful runs, which is handy for a test.

**The scheduled check never runs (Linux).**
`./parbit.sh schedule status` shows the timer. User timers run only while you're logged
in, unless lingering is enabled: `loginctl enable-linger $USER`. Logs:
`journalctl --user -u 'parbit-*'`.

For Windows-specific problems see [Windows → Troubleshooting](windows.md#troubleshooting).
