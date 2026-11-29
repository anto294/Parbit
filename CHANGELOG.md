# Changelog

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
