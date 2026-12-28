# Changelog

## 2.2 — 2026-12-28

A full review of both versions, with every defect reproduced before fixing it.
**Updating is recommended: some of these defects could lose data.** Just replace Parbit's
files with the new ones: your parity, settings and schedule stay as they are.

### Fixed: cases where data or parity could be lost
- **An interrupted repair could destroy the file.** Ctrl+C, a power cut or an unplugged
  drive while the repaired content was being written left the file cut short, and the next
  `update` took it for an edit. The file is no longer emptied first, Ctrl+C waits for the
  end of the write, and after a power cut `repair` finishes the job.
- **A file saved while Parbit was checking it could be put back to its old content** by a
  scheduled run. A file that changed during the check or the repair is now left alone.
- Files in a folder that can't be read (permissions, disk error) counted as deleted, and
  `update` removed their parity.
- exFAT and FAT drives: on Linux, changing only the case of a name (`Foto` → `foto`) removed
  the parity of the file, or of everything in the folder. On both systems, checking a file
  that had been moved could undo such a change.
- **Windows: a file name could be run as a command.** Notifications passed file names to
  PowerShell in a way that a typographic apostrophe (`Don’t stop.mp3`) could break, and a
  specially made name could exploit.
- Damage could end up in new parity when the files had been copied to a drive with coarser
  timestamps (NTFS, exFAT, FAT), when an exFAT drive went from one system to the other, or
  when a file was moved and shifted by a time zone between two updates.
- On a full disk, `.parbit.state` and `.parbit.conf` could be emptied.

### Fixed: files that were not really protected
- **Bad sectors.** par2 gives up on a file with an unreadable sector, and Parbit called it
  unrecoverable. Now the readable parts are copied and the rest is rebuilt from the parity.
- Linux: names with `\`, control characters or an encoding other than UTF-8, and folders
  whose name ends in `..` (`Album...`), were reported as damaged and could not be repaired.
  Parity already made for them works again.
- Linux: read-only files could not be repaired.
- Moved files could be reported as "NOT repairable" when their old folder's name was taken
  by a file, or their new folder was read-only.
- Linux: a schedule never ran if the path contained quotes or an apostrophe
  (`/media/L'archivio`). If that's your case, run `schedule <freq>` again.
- Linux: `parbit/` or `.parbit/` being a link to another folder made Parbit find nothing.
- A file that can't be opened (no permission, in use by another program) was reported as
  damaged. It is now `NOT CHECKED`, with the reason.
- Windows: a file with brackets in its name (`photo[1].jpg`) could not be repaired if there
  was one without them (`photo1.jpg`) next to it.
- Windows: for 10 seconds after a notification the Parbit folder was in use, so an external
  drive could not be ejected.
- Windows: hidden `.parbit*` files stopped every run with an error; a problem with one file
  no longer stops the check of the others.

### New
- On exFAT and FAT drives, Linux reads the files from the drive when it checks them, even if
  they are still in memory because they were just copied.
- **`verify` checks the parity too.** Damaged recovery data is reported, and `repair`
  rebuilds it. Parity that can't be used at all is replaced as well, with a warning.
- Scheduled runs always keep what a repair replaces in `.parbit-quarantine/`, because
  nobody is watching them.
- Moved files with the same size and time are told apart by their name.

### Changed
- `-n` works only with `update`: before, `-n repair` really repaired.
- Unknown options and unexpected arguments are refused, and `verify` with a path that
  matches nothing returns 3 instead of 0.
- `-q` also shows repairable damage and what was repaired.
- On an exFAT or FAT drive used with both systems, two times that differ only because
  Windows and Linux store them with a different precision count as the same time, so
  `update` doesn't read those files again.
- If all protected files are gone, `update` always asks before removing their parity, even
  with fewer than 5 files.
- Ignore list: parentheses are ordinary characters, so `*(1).jpg` works on Linux too. Both
  systems now read all patterns in the same way.
- Linux: par2 0.8 (Debian, Ubuntu) is many times faster while the computer is busy.
- Smaller fixes: `log` returned 1; `PARBIT_REDUNDANCY` ended up in the settings; Ctrl+D
  counted as yes; an invalid setting or an arrow key closed the menu; `$EDITOR` can have
  options.

## 2.1.2 — 2026-11-29

The Windows version is no longer a beta: it passed the full test suite, a manual run of
the menu and cross-system checks (parity made on Linux repaired on Windows, and the
other way round) on Windows 11.

### Fixed
- Windows: desktop notifications no longer pause the run for 6 seconds (a key pressed
  meanwhile was taken as the answer to the next "Press any key").
- Windows: the menu clears the screen again in Windows Terminal.
- Windows: `log` coloured "error" inside "0 errors".
- The time shown after a verify no longer includes the wait for the "Repair now?" answer.
- "1 file" instead of "1 files"; ✓ instead of ✔, which Windows Terminal drew as an emoji.
- The log marks notifications that were not shown (`NOTIFY (not shown)`), and
  `.parbit.conf` names both `parbit.sh` and `parbit.bat`.

## 2.1.1 — 2026-11-29

### Fixed
- Windows: every `update` failed ("REDUNDANCY" not found).
- Windows: `.parbit.lock` was left behind after a run.

## 2.1 — 2026-11-29

### New
- **Windows version (beta):** `parbit.bat` + `parbit.ps1`, with par2cmdline 2.0.0
  bundled in `bin\`. Same commands, menu and on-disk format as `parbit.sh`, so one
  drive works from both systems. Needs only the built-in Windows PowerShell 5.1.
- `JOBS` setting: verify several files in parallel (useful on SSDs).
- `tests.sh` / `tests.ps1`: end-to-end tests with real par2 and simulated bit rot,
  including cross-system checks of parity made on the other OS.

### Fixed
- `update --rebuild` could bake existing damage into the new parity: each file is now
  verified first, and a damaged one keeps its old parity.
- `repair` replaced the file with a new one, losing its permissions and hard links:
  the repaired content is now written in place.
- When the repair offered after `verify` failed, par2's message was not shown.

### Changed
- The scan uses a single `find` instead of a `stat` per file: about 6× faster
  (3000 files: 6.3 s → 0.95 s for `status`).
- Parity of files that became ignored, empty or a symlink is dropped without
  triggering the mass-deletion guard (which now only counts files that vanished).
- Files with a line break in the name are reported and not protected.
- The systemd service skips quietly while the drive is not mounted
  (run `schedule <freq>` again to update an existing timer).
- `.parbit.log` is rotated to `.parbit.log.1` above 1 MB.

## 2.0

First version: per-file par2 parity in `.parbit/`, move/rename detection,
time-zone-shift handling, mass-deletion guard, interactive menu, systemd timer.
