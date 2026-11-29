#!/usr/bin/env bash
# make-release.sh — build the release assets in dist/:
#   Parbit-<version>.zip                 everything needed on a drive (Linux + Windows)
#   par2cmdline-2.0.0-source.tar.gz      source of the bundled par2.exe (GPL-2.0)
#   SHA256SUMS
# Runs the Linux tests first; refuses to build from uncommitted changes.
set -euo pipefail
cd "$(dirname "$0")"
v="$(sed -n 's/^VERSION="\(.*\)"$/\1/p' parbit.sh)"
pv="$(tr -d '\r' <parbit.ps1 | sed -n "s/^\$VERSION *= *'\(.*\)'\$/\1/p")"
[[ "$v" == "$pv" ]] || { echo "version mismatch: parbit.sh $v, parbit.ps1 $pv"; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "commit your changes first"; exit 1; }
./tests.sh >/dev/null || { echo "tests failed: run ./tests.sh"; exit 1; }

rm -rf dist; mkdir -p dist/stage/Parbit
git archive HEAD parbit.sh parbit.bat parbit.ps1 bin README.md CHANGELOG.md LICENSE | tar -x -C dist/stage/Parbit
mkdir dist/stage/Parbit/parbit                      # the folder to fill with files to protect
# zip with fixed permissions (the scripts stay executable when unpacked on Linux)
python3 - "$v" <<'PY'
import os, sys, zipfile
out = f"dist/Parbit-{sys.argv[1]}.zip"
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for root, dirs, files in os.walk("dist/stage"):
        dirs.sort()
        rel = os.path.relpath(root, "dist/stage")
        if not files and not dirs:                       # keep the empty parbit/ folder
            zi = zipfile.ZipInfo(rel + "/"); zi.external_attr = (0o40755 << 16) | 0x10; z.writestr(zi, "")
        for f in sorted(files):
            path = os.path.join(root, f); arc = os.path.join(rel, f)
            zi = zipfile.ZipInfo.from_file(path, arc); zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = ((0o100755 if f.endswith(".sh") else 0o100644) << 16)
            with open(path, "rb") as fh: z.writestr(zi, fh.read())
PY
curl -fsSL -o dist/par2cmdline-2.0.0-source.tar.gz \
    https://github.com/Parchive/par2cmdline/archive/refs/tags/v2.0.0.tar.gz
rm -rf dist/stage
(cd dist && sha256sum Parbit-"$v".zip par2cmdline-2.0.0-source.tar.gz >SHA256SUMS)
echo "dist/ ready for v$v:"; ls -l dist
