# tests.ps1 — end-to-end tests for parbit.ps1 (Windows), with the bundled par2.exe
# and simulated bit rot. Mirrors tests.sh.
#
#   powershell -ExecutionPolicy Bypass -File tests.ps1            run all tests
#   powershell -ExecutionPolicy Bypass -File tests.ps1 rename     only tests matching "rename"
#   powershell -ExecutionPolicy Bypass -File tests.ps1 -Export    also write tests\fixture-windows
#                                                                 (parity made on Windows, checked by tests.sh on Linux)
#
# Every test works in its own temporary folder: your real data is never touched.

param([string]$Filter = '', [switch]$Export)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$HERE = $PSScriptRoot
$PS = (Get-Process -Id $PID).Path
$ROOT = Join-Path ([IO.Path]::GetTempPath()) ('parbit-tests-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
[void][IO.Directory]::CreateDirectory($ROOT)
$env:NO_COLOR = '1'
$script:PASS = 0; $script:FAIL = 0; $script:FAILED = @(); $script:CUR = @()

# ---------------------------------------------------------------- helpers

function Setup([string]$name) {
    $t = Join-Path $ROOT $name
    [void][IO.Directory]::CreateDirectory((Join-Path $t 'parbit'))
    Copy-Item (Join-Path $HERE 'parbit.ps1') $t
    Copy-Item (Join-Path $HERE 'bin') (Join-Path $t 'bin') -Recurse
    Set-Location $t
    [Environment]::CurrentDirectory = $t
}
# run parbit.ps1 (output redirected = never a terminal: no menu, no prompts)
function Pb {
    $ErrorActionPreference = 'Continue'   # stderr of a native command must not throw (PS 5.1)
    $out = & $PS -NoProfile -ExecutionPolicy Bypass -File .\parbit.ps1 @args 2>&1 | Out-String
    $script:RC = $LASTEXITCODE
    return $out
}
function Rnd([string]$path, [int]$size) {
    $b = New-Object byte[] $size; (New-Object Random).NextBytes($b)
    $full = Join-Path (Get-Location) $path
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full))
    [IO.File]::WriteAllBytes($full, $b)
}
function Full([string]$p) { Join-Path (Get-Location) $p }
# overwrite bytes keeping size and mtime (= bit rot)
function Rot([string]$path, [long]$offset, [int]$count = 16) {
    $f = Full $path; $mt = [IO.File]::GetLastWriteTimeUtc($f)
    $b = New-Object byte[] $count; (New-Object Random).NextBytes($b)
    $s = [IO.File]::OpenWrite($f); try { [void]$s.Seek($offset, 'Begin'); $s.Write($b, 0, $count) } finally { $s.Dispose() }
    [IO.File]::SetLastWriteTimeUtc($f, $mt)
}
function Same([string]$a, [string]$b) {
    $x = [IO.File]::ReadAllBytes((Full $a)); $y = [IO.File]::ReadAllBytes((Full $b))
    if ($x.Length -ne $y.Length) { return $false }
    for ($i = 0; $i -lt $x.Length; $i++) { if ($x[$i] -ne $y[$i]) { return $false } }
    return $true
}
function Check([string]$desc, [bool]$cond) { if (-not $cond) { $script:CUR += "    FAIL: $desc" } }
function Has([string]$out, [string]$text) { return $out.Contains($text) }

function Run-Test([string]$name, [scriptblock]$body) {
    if ($Filter -and $name -notlike "*$Filter*") { return }
    $script:CUR = @()
    [Console]::Write($name.PadRight(44))
    try { & $body | Out-Null } catch { $script:CUR += "    EXCEPTION: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" }
    Set-Location $ROOT
    if ($script:CUR.Count) { 'FAIL'; $script:CUR | ForEach-Object { "  | $_" }; $script:FAIL++; $script:FAILED += $name }
    else { 'ok'; $script:PASS++ }
}

# ---------------------------------------------------------------- tests

Run-Test 'update_basic' {
    Setup 'update_basic'
    Rnd 'parbit\a.bin' 50000; Rnd 'parbit\sub dir\b c.bin' 3000000
    [IO.File]::WriteAllBytes((Full 'parbit\empty'), @())
    $o = Pb update; Check 'update rc 0' ($RC -eq 0)
    Check 'lock file removed' (-not (Test-Path '.parbit.lock'))
    Check 'a protected' (Test-Path '.parbit\a.bin\.parbit-meta')
    Check 'spaces protected' (Test-Path -LiteralPath '.parbit\sub dir\b c.bin\data.par2')
    Check 'empty not protected' (-not (Test-Path '.parbit\empty'))
    $meta = [IO.File]::ReadAllText((Full '.parbit\a.bin\.parbit-meta'))
    Check 'meta uses LF and Linux format' ($meta -match '^\d+ \d+\.\d{9}\nr=20\nalias=0\n$')
    $o = Pb update; Check 'second update is a no-op' (Has $o '0 new, 0 refreshed, 0 removed')
    $o = Pb status; Check 'status counts 2 files' (Has $o 'Protected files   2')
    $o = Pb verify; Check 'verify rc 0' ($RC -eq 0); Check '2 intact' (Has $o '2 intact')
}

Run-Test 'dry_run' {
    Setup 'dry_run'
    Rnd 'parbit\a' 1000
    $o = Pb -n update
    Check 'lists the new file' (Has $o '1 new'); Check 'nothing created' (-not (Test-Path '.parbit'))
}

Run-Test 'repair_restores_content' {
    Setup 'repair_restores_content'
    Rnd 'parbit\a' 400000; Copy-Item 'parbit\a' 'ref'; Pb update | Out-Null
    $mt = [IO.File]::GetLastWriteTimeUtc((Full 'parbit\a'))
    Rot 'parbit\a' 1000 64; Rot 'parbit\a' 300000 64
    $o = Pb verify; Check 'verify rc 1' ($RC -eq 1); Check 'reported damaged' (Has $o 'DAMAGED (repairable)')
    $o = Pb repair; Check 'repair rc 0' ($RC -eq 0); Check 'content restored' (Same 'parbit\a' 'ref')
    Check 'mtime kept' ([IO.File]::GetLastWriteTimeUtc((Full 'parbit\a')) -eq $mt)
    Check 'no leftovers' (@(Get-ChildItem parbit -Force).Count -eq 1)
    $o = Pb update; Check 'nothing to redo' (Has $o '0 new, 0 refreshed')
}

Run-Test 'repair_keeps_links_attributes' {
    Setup 'repair_keeps_links'
    Rnd 'parbit\a' 200000; Copy-Item 'parbit\a' 'ref'
    $hl = $true
    try { New-Item -ItemType HardLink -Path (Full 'hardlink') -Target (Full 'parbit\a') -ErrorAction Stop | Out-Null } catch { $hl = $false }
    Pb update | Out-Null
    Rot 'parbit\a' 5000
    (Get-Item 'parbit\a').IsReadOnly = $true
    Pb repair | Out-Null
    Check 'content restored' (Same 'parbit\a' 'ref')
    Check 'read-only kept' ((Get-Item 'parbit\a').IsReadOnly)
    if ($hl) { Check 'hard link repaired too' (Same 'hardlink' 'ref') }
    (Get-Item 'parbit\a').IsReadOnly = $false
}

Run-Test 'keep_damaged' {
    Setup 'keep_damaged'
    Rnd 'parbit\a' 100000; Pb update | Out-Null; Pb config KEEP_DAMAGED yes | Out-Null
    Rot 'parbit\a' 500; Copy-Item 'parbit\a' 'damaged'
    Pb repair | Out-Null
    $q = @(Get-ChildItem '.parbit-quarantine' -Recurse -Filter 'a.damaged' -ErrorAction SilentlyContinue)
    Check 'damaged copy quarantined' ($q.Count -eq 1)
    if ($q.Count) { Check 'it is the damaged one' (Same $q[0].FullName.Substring((Get-Location).Path.Length + 1) 'damaged') }
}

Run-Test 'unrecoverable' {
    Setup 'unrecoverable'
    Rnd 'parbit\a' 100000; Pb update | Out-Null
    Rot 'parbit\a' 0 60000
    Pb repair | Out-Null; Check 'repair rc 2' ($RC -eq 2)
}

Run-Test 'rebuild_skips_damaged' {
    Setup 'rebuild_skips_damaged'
    Rnd 'parbit\a' 200000; Rnd 'parbit\b' 200000; Copy-Item 'parbit\a' 'ref'
    Pb update | Out-Null
    Rot 'parbit\a' 7000
    Pb config REDUNDANCY 10 | Out-Null
    $o = Pb update --rebuild
    Check 'rc 1' ($RC -eq 1); Check 'damaged not rebuilt' (Has $o 'not rebuilt')
    Check 'b rebuilt at 10%' ((Get-Content '.parbit\b\.parbit-meta') -contains 'r=10')
    Check 'a keeps old parity' ((Get-Content '.parbit\a\.parbit-meta') -contains 'r=20')
    Pb repair | Out-Null; Check 'still repairable' (Same 'parbit\a' 'ref')
}

Run-Test 'edit_and_touch' {
    Setup 'edit_and_touch'
    Rnd 'parbit\a' 10000; Rnd 'parbit\b' 10000; Pb update | Out-Null
    [IO.File]::AppendAllText((Full 'parbit\a'), 'more')
    (Get-Item 'parbit\b').LastWriteTime = (Get-Date).AddMinutes(1).AddMilliseconds(123)
    $o = Pb update
    Check 'size change refreshed' (Has $o 'refreshed: a')
    Check 'touch only restamped' (Has $o 'content intact: b')
}

Run-Test 'tz_shift_damaged' {
    Setup 'tz_shift_damaged'
    Rnd 'parbit\a' 100000; Copy-Item 'parbit\a' 'ref'; Pb update | Out-Null
    Rot 'parbit\a' 2000
    $f = Full 'parbit\a'; [IO.File]::SetLastWriteTimeUtc($f, [IO.File]::GetLastWriteTimeUtc($f).AddHours(1))
    $o = Pb update; Check 'rc 1' ($RC -eq 1); Check 'reported as damage' (Has $o 'time zone')
    Pb repair | Out-Null; Check 'repaired' (Same 'parbit\a' 'ref')
}

Run-Test 'rename_moves_parity' {
    Setup 'rename_moves_parity'
    Rnd 'parbit\x\a' 100000; Copy-Item 'parbit\x\a' 'ref'; Pb update | Out-Null
    [void][IO.Directory]::CreateDirectory((Full 'parbit\y')); Move-Item 'parbit\x\a' 'parbit\y\renamed'
    $o = Pb update
    Check 'detected as move' (Has $o 'moved: x/a → y/renamed')
    Check 'old name recorded' ((Get-Content '.parbit\y\renamed\.parbit-meta') -contains 'name=x/a')
    Rot 'parbit\y\renamed' 4000
    Pb repair | Out-Null
    Check 'moved file repaired' (Same 'parbit\y\renamed' 'ref')
    Check 'old name not left behind' (-not (Test-Path 'parbit\x\a'))
    Check 'no journal left' (-not (Test-Path '.parbit.journal'))
}

Run-Test 'journal_recovery' {
    Setup 'journal_recovery'
    Rnd 'parbit\a' 1000; Pb update | Out-Null
    Move-Item 'parbit\a' 'parbit\old'
    [IO.File]::WriteAllBytes((Full '.parbit.journal'), [Text.Encoding]::UTF8.GetBytes("old`0a`0"))
    $o = Pb status
    Check 'file restored' (Test-Path 'parbit\a'); Check 'reported' (Has $o 'Restored')
}

Run-Test 'ignore_drops_without_guard' {
    Setup 'ignore_drops'
    1..6 | ForEach-Object { Rnd "parbit\f$_.tmp" 1000 }; Rnd 'parbit\keep' 1000
    Pb update | Out-Null
    [IO.File]::WriteAllText((Full '.parbitignore'), "*.tmp`n")
    $o = Pb update
    Check 'rc 0' ($RC -eq 0); Check 'no guard' (-not (Has $o 'missing from'))
    Check 'parity dropped' (-not (Test-Path '.parbit\f1.tmp')); Check 'keep protected' (Test-Path '.parbit\keep\.parbit-meta')
}

Run-Test 'delete_guard' {
    Setup 'delete_guard'
    1..6 | ForEach-Object { Rnd "parbit\f$_" 1000 }; Pb update | Out-Null
    1..4 | ForEach-Object { Remove-Item "parbit\f$_" }
    $o = Pb update; Check 'guard triggered' (Has $o 'missing from'); Check 'parity kept' (Test-Path '.parbit\f1')
    Pb -y update | Out-Null; Check '-y removes it' (-not (Test-Path '.parbit\f1'))
}

Run-Test 'parallel_verify' {
    Setup 'parallel_verify'
    1..12 | ForEach-Object { Rnd "parbit\f$_" 20000 }; Copy-Item 'parbit\f7' 'ref'
    Rnd 'parbit\m\x' 20000; Pb update | Out-Null
    Move-Item 'parbit\m\x' 'parbit\moved'; Pb update | Out-Null
    Pb config JOBS 4 | Out-Null
    $o = Pb verify; Check 'clean rc 0' ($RC -eq 0); Check '13 intact' (Has $o '13 intact')
    Rot 'parbit\f7' 100; Rot 'parbit\moved' 100
    $o = Pb verify; Check 'rc 1' ($RC -eq 1); Check '2 damaged' (Has $o '2 damaged')
    Pb repair | Out-Null; Check 'repaired' (Same 'parbit\f7' 'ref')
}

Run-Test 'verify_path' {
    Setup 'verify_path'
    Rnd 'parbit\d\a' 1000; Rnd 'parbit\b' 1000; Pb update | Out-Null
    $o = Pb verify 'parbit\d'; Check 'only 1 checked' (Has $o 'Checked 1 file (')
}

Run-Test 'log_rotation' {
    Setup 'log_rotation'
    Rnd 'parbit\a' 1000
    [IO.File]::WriteAllText((Full '.parbit.log'), ('x' * 1100000))
    Pb update | Out-Null
    Check 'rotated' (Test-Path '.parbit.log.1'); Check 'new log small' ((Get-Item '.parbit.log').Length -lt 10000)
    $o = Pb log 5; Check 'shows recent entries' (Has $o 'protected: a')
}

Run-Test 'config_validation' {
    Setup 'config_validation'
    Pb config REDUNDANCY 0 | Out-Null; Check 'invalid rejected' ($RC -eq 3)
    Pb config JOBS 65 | Out-Null; Check 'JOBS max 64' ($RC -eq 3)
    Pb config jobs 8 | Out-Null; Check 'saved' ([bool]((Get-Content '.parbit.conf') -match '^JOBS=8'))
}

# parity made by parbit.sh on Linux (tests\fixture-linux): includes a file in a
# folder with spaces and a file renamed after protection (name= in its meta)
Run-Test 'linux_parity_on_windows' {
    Setup 'linux_parity'
    Remove-Item parbit -Recurse
    Copy-Item (Join-Path $HERE 'tests\fixture-linux\parbit') . -Recurse
    Copy-Item (Join-Path $HERE 'tests\fixture-linux\.parbit') . -Recurse
    Copy-Item 'parbit\new\renamed.bin' 'ref1'; Copy-Item 'parbit\sub dir\a b.bin' 'ref2'
    $o = Pb verify; Check 'Linux parity verifies (3 intact)' (Has $o '3 intact')
    if (-not (Has $o '3 intact')) { $script:CUR += ($o -split "`n" | ForEach-Object { "      $_" }) }
    Rot 'parbit\new\renamed.bin' 300; Rot 'parbit\sub dir\a b.bin' 300
    $o = Pb repair
    Check 'renamed file repaired' (Same 'parbit\new\renamed.bin' 'ref1')
    Check 'subfolder file repaired' (Same 'parbit\sub dir\a b.bin' 'ref2')
    Check 'old name not left behind' (-not (Test-Path 'parbit\old'))
}

# ---------------------------------------------------------------- export for Linux

if ($Export) {
    Setup 'export'
    Rnd 'parbit\sub dir\a b.bin' 30000; Rnd 'parbit\c.bin' 12000; Rnd 'parbit\old\moved.bin' 20000
    Pb update | Out-Null
    [void][IO.Directory]::CreateDirectory((Full 'parbit\new')); Move-Item 'parbit\old\moved.bin' 'parbit\new\renamed.bin'; Remove-Item 'parbit\old'
    Pb update | Out-Null
    $dst = Join-Path $HERE 'tests\fixture-windows'
    if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
    [void][IO.Directory]::CreateDirectory($dst)
    Copy-Item 'parbit' $dst -Recurse; Copy-Item '.parbit' $dst -Recurse
    Set-Location $ROOT
    "Exported Windows-made parity to $dst (run ./tests.sh fixture on Linux)"
}

Set-Location $HERE
Remove-Item $ROOT -Recurse -Force -ErrorAction SilentlyContinue
''
"$($script:PASS) passed, $($script:FAIL) failed"
if ($script:FAIL) { $script:FAILED | ForEach-Object { "  $_" }; exit 1 }
exit 0
