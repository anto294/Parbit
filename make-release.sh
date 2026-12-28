#!/usr/bin/env bash
# make-release.sh — build the release assets in dist/. Linux and Windows are
# released separately (tags v<version> and v<version>-windows):
#   Parbit-<version>-linux.tar.gz          parbit.sh + docs
#   Parbit-<version>-windows.zip           parbit.bat, parbit.ps1, bin/par2.exe + docs
#   par2cmdline-2.0.0-source.tar.gz        source of the bundled par2.exe (GPL-2.0)
#   SHA256SUMS, notes-linux.md, notes-windows.md
# Both packages unpack into a "Parbit" folder, so unpacking both in the same place
# gives a drive usable from both systems.
# Runs the Linux tests first; refuses to build from uncommitted changes.
set -euo pipefail
cd "$(dirname "$0")"
v="$(sed -n 's/^VERSION="\(.*\)"$/\1/p' parbit.sh)"
pv="$(tr -d '\r' <parbit.ps1 | sed -n "s/^\$VERSION *= *'\(.*\)'\$/\1/p")"
[[ "$v" == "$pv" ]] || { echo "version mismatch: parbit.sh $v, parbit.ps1 $pv"; exit 1; }
changes="$(sed -n "/^## ${v//./\\.} /,/^## /p" CHANGELOG.md)"   # this version's section, with its title
[[ -n "$changes" && "${changes%%$'\n'*}" != *unreleased* ]] || { echo "CHANGELOG.md: give version $v a section with a date"; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "commit your changes first"; exit 1; }
./tests.sh >/dev/null || { echo "tests failed: run ./tests.sh"; exit 1; }

common=(README.md CHANGELOG.md LICENSE docs)
rm -rf dist; mkdir -p dist/linux/Parbit/parbit dist/windows/Parbit/parbit
git archive HEAD parbit.sh "${common[@]}" | tar -x -C dist/linux/Parbit
git archive HEAD parbit.bat parbit.ps1 bin "${common[@]}" | tar -x -C dist/windows/Parbit

# Linux: tar.gz keeps the executable bit; fixed owner and times for reproducibility
tar -C dist/linux --owner=0 --group=0 --numeric-owner --sort=name \
    --mtime="@$(git log -1 --format=%ct)" -czf "dist/Parbit-$v-linux.tar.gz" Parbit

# Windows: zip, keeping the empty parbit\ folder
python3 - "dist/windows" "dist/Parbit-$v-windows.zip" <<'PY'
import os, sys, zipfile
src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for root, dirs, files in os.walk(src):
        dirs.sort()
        rel = os.path.relpath(root, src)
        if not files and not dirs:
            zi = zipfile.ZipInfo(rel + "/"); zi.external_attr = (0o40755 << 16) | 0x10; z.writestr(zi, "")
        for f in sorted(files):
            path = os.path.join(root, f)
            zi = zipfile.ZipInfo.from_file(path, os.path.join(rel, f))
            zi.compress_type = zipfile.ZIP_DEFLATED; zi.external_attr = 0o100644 << 16
            with open(path, "rb") as fh: z.writestr(zi, fh.read())
PY
curl -fsSL -o dist/par2cmdline-2.0.0-source.tar.gz \
    https://github.com/Parchive/par2cmdline/archive/refs/tags/v2.0.0.tar.gz
rm -rf dist/linux dist/windows
(cd dist && sha256sum Parbit-"$v"-linux.tar.gz Parbit-"$v"-windows.zip par2cmdline-2.0.0-source.tar.gz >SHA256SUMS)

# release notes: intro + this version's CHANGELOG section
changes="$(sed '1d;$d' <<<"$changes")"
cat >dist/notes-linux.md <<EOF
Protects your files against bit rot and bad sectors with per-file par2 parity.

**Install:** download \`Parbit-$v-linux.tar.gz\`, unpack it (\`tar xzf Parbit-$v-linux.tar.gz\`),
install par2 (\`sudo pacman -S par2cmdline\`, \`sudo apt install par2\`, \`sudo dnf install par2cmdline\`),
put your files in \`Parbit/parbit/\` and run \`./parbit.sh\`. See the [user guide](https://github.com/anto294/Parbit/blob/v$v/docs/guide.md).

Using the same drive on Windows too? Get the *for Windows* release as well and unpack both in the same place.

$changes
EOF
cat >dist/notes-windows.md <<EOF
Protects your files against bit rot and bad sectors with per-file par2 parity.

Tested on Windows 11 with Windows PowerShell 5.1. Please report problems in the [issues](https://github.com/anto294/Parbit/issues).

**Install:** download \`Parbit-$v-windows.zip\`, unpack it, put your files in \`Parbit\\parbit\\\` and double-click \`parbit.bat\`. Nothing else to install: \`par2.exe\` is included. See the [Windows guide](https://github.com/anto294/Parbit/blob/v$v/docs/windows.md).

Same commands and on-disk format as the Linux version: a drive protected on one system can be checked and repaired on the other.

$changes

---
\`par2cmdline-2.0.0-source.tar.gz\` is the source code of the bundled \`bin/par2.exe\` ([par2cmdline](https://github.com/Parchive/par2cmdline) 2.0.0, GPL-2.0).
EOF

echo "dist/ ready for v$v:"; ls -l dist
cat <<EOF

Publish (after tests.ps1 passes on Windows):
  git tag -a v$v -m "Parbit $v" && git tag -a v$v-windows -m "Parbit $v for Windows"
  git push origin main v$v v$v-windows
  gh release create v$v --title "Parbit $v for Linux" --notes-file dist/notes-linux.md --latest \\
      dist/Parbit-$v-linux.tar.gz dist/SHA256SUMS
  gh release create v$v-windows --title "Parbit $v for Windows" --notes-file dist/notes-windows.md \\
      --latest=false dist/Parbit-$v-windows.zip dist/par2cmdline-2.0.0-source.tar.gz dist/SHA256SUMS
EOF
