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
# the parity file with the recovery blocks of a protected file
function Vol([string]$rel) { return @(Get-ChildItem -LiteralPath (Full ".parbit\$rel") -Filter 'data.vol*' -Force)[0].FullName.Substring((Get-Location).Path.Length + 1) }
function Check([string]$desc, [bool]$cond) { if (-not $cond) { $script:CUR += "    FAIL: $desc" } }
function Has([string]$out, [string]$text) { return $out.Contains($text) }

function Run-Test([string]$name, [scriptblock]$body) {
    if ($Filter -and $name -notlike "*$Filter*") { return }
    $script:CUR = @()
    [Console]::Write($name.PadRight(44))
    try { & $body | Out-Null } catch { $script:CUR += "    EXCEPTION: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" }
    Set-Location $ROOT; [Environment]::CurrentDirectory = $ROOT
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
    Check 'rotated' (Test-Path '.parbit.log.1'); Check 'new log small' ((Get-Item '.parbit.log' -Force).Length -lt 10000)
    $o = Pb log 5; Check 'shows recent entries' (Has $o 'protected: a')
}

Run-Test 'config_validation' {
    Setup 'config_validation'
    Pb config REDUNDANCY 0 | Out-Null; Check 'invalid rejected' ($RC -eq 3)
    Pb config JOBS 65 | Out-Null; Check 'JOBS max 64' ($RC -eq 3)
    Pb config jobs 8 | Out-Null; Check 'saved' ([bool]((Get-Content '.parbit.conf') -match '^JOBS=8'))
}

Run-Test 'hidden_files' { # someone hid the .parbit* files
    Setup 'hidden_files'
    Rnd 'parbit\a.bin' 1000; Pb config NOTIFY off | Out-Null; Pb update | Out-Null
    foreach ($n in '.parbit.log', '.parbit.state', '.parbit.conf', '.parbit\a.bin\.parbit-meta') { [IO.File]::SetAttributes((Full $n), 'Hidden') }
    (Get-Item 'parbit\a.bin').LastWriteTime = (Get-Date).AddMinutes(1)
    $o = Pb update; Check 'update works' ($RC -eq 0); Check 're-dated' (Has $o '1 re-dated')
    Pb config NOTIFY all | Out-Null; Check 'config works' ($RC -eq 0)
}

Run-Test 'moved_keeps_attributes' { # checking a moved file goes through a hard link
    Setup 'moved_keeps_attributes'
    Rnd 'parbit\a.bin' 100000; Copy-Item 'parbit\a.bin' 'ref'; Pb update | Out-Null
    Move-Item 'parbit\a.bin' 'parbit\b.bin'; Pb update | Out-Null
    (Get-Item 'parbit\b.bin').IsReadOnly = $true
    $o = Pb verify; Check 'intact' (Has $o '1 intact'); Check 'still read-only' ((Get-Item 'parbit\b.bin').IsReadOnly)
    (Get-Item 'parbit\b.bin').IsReadOnly = $false; Rot 'parbit\b.bin' 500; (Get-Item 'parbit\b.bin').IsReadOnly = $true
    Pb repair | Out-Null; Check 'repaired' (Same 'parbit\b.bin' 'ref'); Check 'read-only after the repair' ((Get-Item 'parbit\b.bin').IsReadOnly)
    (Get-Item 'parbit\b.bin').IsReadOnly = $false
}

Run-Test 'brackets_in_names' { # PowerShell takes "foto[1].jpg" for a pattern that means "foto1.jpg"
    Setup 'brackets_in_names'
    foreach ($n in 'foto[1].jpg', 'foto1.jpg', 'a[b].bin', 'ab.bin') { Rnd "parbit\$n" 50000 }
    [IO.File]::Copy((Full 'parbit\foto[1].jpg'), (Full 'ref1')); [IO.File]::Copy((Full 'parbit\a[b].bin'), (Full 'ref2')); Pb update | Out-Null
    Rot 'parbit\foto[1].jpg' 9000; $o = Pb repair; Check 'repaired' (Same 'parbit\foto[1].jpg' 'ref1'); Check 'rc 0' ($RC -eq 0)
    [void][IO.Directory]::CreateDirectory((Full 'parbit\new [x]')); [IO.File]::Move((Full 'parbit\a[b].bin'), (Full 'parbit\new [x]\a[b].bin')); Pb update | Out-Null
    $o = Pb verify; Check 'moved, and intact' (Has $o '4 intact')
    Rot 'parbit\new [x]\a[b].bin' 9000; Pb repair | Out-Null; Check 'moved, and repaired' (Same 'parbit\new [x]\a[b].bin' 'ref2')
}

Run-Test 'odd_paths' { # paths after --, and accented names
    Setup 'odd_paths'
    Rnd 'parbit\-n' 1000; Rnd ('parbit\citt' + [char]0xE0 + '\perch' + [char]0xE9 + ' no.bin') 20000; Pb update | Out-Null
    $o = Pb verify '--' 'parbit\-n'; Check 'a name that starts with a dash' (Has $o '1 intact')
    $o = Pb verify ('parbit\citt' + [char]0xE0); Check 'accented folder by path' (Has $o '1 intact')
}

Run-Test 'old_name_blocked' { # the folder a file came from is now a file
    Setup 'old_name_blocked'
    Rnd 'parbit\x\a.bin' 50000; Pb update | Out-Null
    Move-Item 'parbit\x\a.bin' 'parbit\b.bin'; Remove-Item 'parbit\x'; Rnd 'parbit\x' 500; Pb update | Out-Null
    $o = Pb verify; Check 'both intact' (Has $o '2 intact')
}

Run-Test 'moved_equal_files' { # same size and time: the name tells them apart
    Setup 'moved_equal_files'
    1..3 | ForEach-Object { Rnd "parbit\old\$_.wav" 30000; [IO.File]::SetLastWriteTimeUtc((Full "parbit\old\$_.wav"), [datetime]'2020-01-01') }
    Pb update | Out-Null; Move-Item 'parbit\old' 'parbit\new'
    $o = Pb update; Check 'all three moved' (Has $o '0 new, 0 refreshed, 0 removed, 0 errors, 3 moved')
}

Run-Test 'moved_and_time_zone' { # renamed on a computer in another time zone, and damaged meanwhile
    Setup 'moved_and_time_zone'
    # (different sizes: two files written one after the other can get the same time)
    Rnd 'parbit\a.bin' 50000; Rnd 'parbit\b.bin' 40000; Copy-Item 'parbit\a.bin' 'ref'; Pb update | Out-Null
    Rot 'parbit\a.bin' 9000; [void][IO.Directory]::CreateDirectory((Full 'parbit\new')); Move-Item 'parbit\a.bin' 'parbit\new\x.bin'; Move-Item 'parbit\b.bin' 'parbit\new\y.bin'
    foreach ($n in 'parbit\new\x.bin', 'parbit\new\y.bin') { [IO.File]::SetLastWriteTimeUtc((Full $n), [IO.File]::GetLastWriteTimeUtc((Full $n)).AddHours(-9)) }
    $o = Pb update; Check 'moved, not new; the damage is seen' (Has $o '0 new, 0 refreshed, 0 removed, 0 errors, 2 moved, 1 re-dated, 1 damaged')
    Pb repair | Out-Null; Check 'repaired with the old parity' (Same 'parbit\new\x.bin' 'ref')
}

Run-Test 'case_rename' { # a new case in a name is still the same file (on a drive that ignores case)
    Setup 'case_rename'
    Rnd 'parbit\Foto\IMG1.JPG' 20000; Rnd 'parbit\Foto\IMG2.JPG' 20000; Pb update | Out-Null
    if (-not (Test-Path 'PARBIT\foto\img1.jpg')) { return }
    Rename-Item 'parbit\Foto' 'tmp'; Rename-Item 'parbit\tmp' 'foto'
    $o = Pb update; Check 'nothing removed' (Has $o '0 new, 0 refreshed, 0 removed, 0 errors'); $o = Pb verify; Check 'intact' (Has $o '2 intact')
    # moved, then a new case: on exFAT the check renames the file, and must give it back its present name
    Move-Item 'parbit\foto\IMG2.JPG' 'parbit\moved.jpg'; Pb update | Out-Null; Rename-Item 'parbit\moved.jpg' 'tmp'; Rename-Item 'parbit\tmp' 'MOVED.jpg'
    $o = Pb verify; Check 'still intact' (Has $o '2 intact'); Check 'the new case stays' (@(Get-ChildItem 'parbit' -File | ForEach-Object { $_.Name }) -ccontains 'MOVED.jpg')
}

Run-Test 'other_file_system' { # copied to a drive with coarser times: damage must not become "correct" parity
    Setup 'other_file_system'
    $day = (New-Object DateTime 2024, 5, 6, 7, 8, 1, ([DateTimeKind]::Utc))
    $set = @{ exfat = 1234567; fat = 1234567; edit = 1234567 }
    foreach ($n in $set.Keys) { Rnd "parbit\$n.bin" 50000; Copy-Item "parbit\$n.bin" "ref.$n"; [IO.File]::SetLastWriteTimeUtc((Full "parbit\$n.bin"), $day.AddTicks($set[$n])) }
    Pb update | Out-Null; foreach ($n in $set.Keys) { Rot "parbit\$n.bin" 9000 }
    [IO.File]::SetLastWriteTimeUtc((Full 'parbit\exfat.bin'), $day.AddHours(2).AddTicks(1200000))   # 10 ms, and two hours of time zone
    [IO.File]::SetLastWriteTimeUtc((Full 'parbit\fat.bin'), $day.AddSeconds(1))                     # 2 s, rounded up: counts as the same time
    [IO.File]::SetLastWriteTimeUtc((Full 'parbit\edit.bin'), $day.AddSeconds(103).AddTicks(5000000))  # a real edit
    $o = Pb update; Check 'one edit, one damaged' (Has $o '1 refreshed, 0 removed, 0 errors, 1 damaged'); Check 'the edit' (Has $o 'refreshed: edit.bin')
    Pb repair | Out-Null; Check 'exfat repaired' (Same 'parbit\exfat.bin' 'ref.exfat'); Check 'fat repaired' (Same 'parbit\fat.bin' 'ref.fat')
}

Run-Test 'two_systems' { # one exFAT drive: Windows stores even seconds, Linux hundredths; neither is an edit
    Setup 'two_systems'
    $day = New-Object DateTime 2024, 5, 6, 7, 8, 0, ([DateTimeKind]::Utc)
    $set = @{ windows = 2.0; linux = 4.63; moved = 7.63 }
    foreach ($n in $set.Keys) { Rnd "parbit\$n.bin" 50000; Copy-Item "parbit\$n.bin" "ref.$n"; [IO.File]::SetLastWriteTimeUtc((Full "parbit\$n.bin"), $day.AddMilliseconds(1000 * $set[$n])) }
    if ([IO.File]::GetLastWriteTimeUtc((Full 'parbit\linux.bin')) -ne $day.AddMilliseconds(4630)) { return }   # Windows can't store hundredths on exFAT
    Pb update | Out-Null; foreach ($n in $set.Keys) { Rot "parbit\$n.bin" 9000 }
    [IO.File]::SetLastWriteTimeUtc((Full 'parbit\windows.bin'), $day.AddMilliseconds(2630)); [IO.File]::SetLastWriteTimeUtc((Full 'parbit\linux.bin'), $day.AddSeconds(4))
    Move-Item 'parbit\moved.bin' 'parbit\new name.bin'; [IO.File]::SetLastWriteTimeUtc((Full 'parbit\new name.bin'), $day.AddSeconds(6))
    $o = Pb update; Check 'no edits, one move' (Has $o '0 new, 0 refreshed, 0 removed, 0 errors, 1 moved')
    Pb repair | Out-Null
    Check 'windows repaired' (Same 'parbit\windows.bin' 'ref.windows'); Check 'linux repaired' (Same 'parbit\linux.bin' 'ref.linux'); Check 'moved, and repaired' (Same 'parbit\new name.bin' 'ref.moved')
}

Run-Test 'parity_damaged' { # the parity can rot too
    Setup 'parity_damaged'
    Rnd 'parbit\a.bin' 100000; Copy-Item 'parbit\a.bin' 'ref'; Pb update | Out-Null
    Rot (Vol 'a.bin') 3000 64
    $o = Pb verify; Check 'verify rc 1' ($RC -eq 1); Check 'reported' (Has $o 'PARITY DAMAGED (the file is intact): a.bin')
    Pb config JOBS 4 | Out-Null; Rnd 'parbit\b.bin' 1000; Pb update | Out-Null
    $o = Pb verify; Check 'also with JOBS' (Has $o '1 with damaged parity')
    $o = Pb repair; Check 'rebuilt, rc 0' ($RC -eq 0); Check 'says so' (Has $o 'PARITY REBUILT: a.bin')
    $o = Pb verify; Check 'clean' ((Has $o '2 intact') -and -not (Has $o 'parity'))
    Rot 'parbit\a.bin' 100; Pb repair | Out-Null; Check 'the new parity works' (Same 'parbit\a.bin' 'ref')
}

Run-Test 'parity_unusable' { # e.g. empty files after a power cut
    Setup 'parity_unusable'
    Rnd 'parbit\a.bin' 100000; Pb update | Out-Null
    [IO.File]::WriteAllBytes((Full (Vol 'a.bin')), (New-Object byte[] 0)); [IO.File]::WriteAllBytes((Full '.parbit\a.bin\data.par2'), (New-Object byte[] 0))
    $o = Pb verify; Check 'verify rc 1' ($RC -eq 1); Check 'reported' (Has $o 'PARITY UNUSABLE')
    Pb repair | Out-Null; Check 'rebuilt, rc 0' ($RC -eq 0); $o = Pb verify; Check 'protected again' (Has $o '1 intact')
    Remove-Item '.parbit\a.bin\data.par2'; Copy-Item 'parbit\a.bin' 'ref'; Rot 'parbit\a.bin' 100
    Pb repair | Out-Null; Check 'repaired without the index file' (Same 'parbit\a.bin' 'ref')
}

Run-Test 'file_in_use' { # held by another program: not checked, which is not "damaged"
    Setup 'file_in_use'
    Rnd 'parbit\a.bin' 50000; Rnd 'parbit\b.bin' 50000; Pb update | Out-Null
    $h = [IO.File]::Open((Full 'parbit\a.bin'), 'Open', 'ReadWrite', 'None')
    try { $o = Pb repair } finally { $h.Dispose() }
    Check 'rc 2' ($RC -eq 2); Check 'said so' (Has $o 'NOT CHECKED'); Check 'the other is checked, none damaged' (Has $o '1 intact, 0 repaired, 0 damaged, 0 unrecoverable, 1 not checked')
}

Run-Test 'interrupted_repair' { # stopped while writing the repaired file: not an edit, and repair can finish
    Setup 'interrupted_repair'
    Rnd 'parbit\a.bin' 300000; Copy-Item 'parbit\a.bin' 'ref'; Pb update | Out-Null
    $secs = ((Get-Content '.parbit\a.bin\.parbit-meta')[0] -split ' ')[1]
    Rot 'parbit\a.bin' 250000; [IO.File]::SetLastWriteTimeUtc((Full 'parbit\a.bin'), [datetime]::UtcNow)
    [IO.File]::WriteAllBytes((Full '.parbit.repairing'), [Text.Encoding]::UTF8.GetBytes("a.bin`0$secs`0444`0"))
    $o = Pb update; Check 'read-only again' ((Get-Item 'parbit\a.bin').IsReadOnly); Check 'reported' (Has $o 'was interrupted'); Check 'not taken for an edit' (Has $o '0 new, 0 refreshed')
    Pb repair | Out-Null; Check 'finished' (Same 'parbit\a.bin' 'ref'); Check 'marker removed' (-not (Test-Path '.parbit.repairing'))
    (Get-Item 'parbit\a.bin').IsReadOnly = $false
    # but a file edited since then is left alone
    Rnd 'parbit\a.bin' 300000; Copy-Item 'parbit\a.bin' 'new'
    [IO.File]::WriteAllBytes((Full '.parbit.repairing'), [Text.Encoding]::UTF8.GetBytes("a.bin`0$secs`0`0"))
    [IO.File]::SetLastWriteTimeUtc((Full '.parbit.repairing'), [datetime]::UtcNow.AddHours(-1))
    $o = Pb update; Check 'an edit is an edit' (Has $o 'refreshed: a.bin'); Pb repair | Out-Null; Check 'left as it is' (Same 'parbit\a.bin' 'new')
}

Run-Test 'auto' { # scheduled runs: protect, repair, and always keep what a repair replaces
    Setup 'auto'
    Rnd 'parbit\a.bin' 100000; Copy-Item 'parbit\a.bin' 'ref'; Pb update | Out-Null
    Rot 'parbit\a.bin' 500; Copy-Item 'parbit\a.bin' 'before'; Rnd 'parbit\c.bin' 1000
    $o = Pb --batch auto; Check 'rc 0' ($RC -eq 0); Check 'new file protected' (Has $o 'protected: c.bin'); Check 'repaired' (Same 'parbit\a.bin' 'ref')
    $q = @(Get-ChildItem '.parbit-quarantine' -Recurse -Filter 'a.bin.damaged' -ErrorAction SilentlyContinue)
    Check 'replaced version kept' ($q.Count -eq 1); if ($q.Count) { Check 'it is the damaged one' (Same $q[0].FullName.Substring((Get-Location).Path.Length + 1) 'before') }
    Rot 'parbit\a.bin' 500; $f = Full 'parbit\a.bin'; [IO.File]::SetLastWriteTimeUtc($f, [IO.File]::GetLastWriteTimeUtc($f).AddHours(2))
    Pb auto | Out-Null; Check 'damage found by update and then repaired: rc 0' ($RC -eq 0)
    Pb config AUTO_REPAIR no | Out-Null; Rot 'parbit\a.bin' 500; Pb auto | Out-Null; Check 'AUTO_REPAIR=no only reports: rc 1' ($RC -eq 1)
}

Run-Test 'guard_all_gone' { # an empty parbit\ is a missing drive, even with few files
    Setup 'guard_all_gone'
    Rnd 'parbit\a.bin' 1000; Rnd 'parbit\b.bin' 1000; Pb update | Out-Null; Remove-Item 'parbit\a.bin', 'parbit\b.bin'
    $o = Pb update; Check 'asks' (Has $o 'missing from'); Check 'parity kept' (Test-Path '.parbit\a.bin\.parbit-meta')
}

Run-Test 'quiet' {
    Setup 'quiet'
    Rnd 'parbit\a.bin' 100000; Pb update | Out-Null
    $o = Pb -q verify; Check 'silent when all is well' ($o.Trim() -eq '')
    Rot 'parbit\a.bin' 500; $o = Pb -q verify; Check 'damage is shown' (Has $o 'DAMAGED (repairable): a.bin')
    $o = Pb -q repair; Check 'so is a repair' (Has $o 'REPAIRED: a.bin')
}

Run-Test 'arguments' {
    Setup 'arguments'
    Rnd 'parbit\a.bin' 100000; Pb update | Out-Null; Rot 'parbit\a.bin' 500; Copy-Item 'parbit\a.bin' 'damaged'
    foreach ($c in '-n repair', '-n auto', '-n reset -y', 'update --rebiuld', 'update parbit', 'status now', '--foo', 'nonsense', 'reset all', 'verify parbit\nothing') {
        $words = $c -split ' '; Pb @words | Out-Null; Check "'$c' refused (rc $RC)" ($RC -eq 3)
    }
    Check 'nothing repaired' (Same 'parbit\a.bin' 'damaged')
    $o = Pb -n; Check '-n alone is a dry run' (Has $o 'Dry run')
    $env:PARBIT_REDUNDANCY = '77'; Pb config NOTIFY off | Out-Null; $env:PARBIT_REDUNDANCY = $null
    Check 'PARBIT_REDUNDANCY is not saved' ([bool]((Get-Content '.parbit.conf') -match '^REDUNDANCY=20 '))
    $h = [IO.File]::Open((Full '.parbit.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    try { $o = Pb -y config REDUNDANCY 40 } finally { $h.Dispose() }
    Check "a rebuild from 'config' waits for the lock" (Has $o 'another instance')
}

Run-Test 'ignore_patterns' { # the same as bash reads them
    Setup 'ignore_patterns'
    foreach ($n in 'foto(1).jpg', 'foto.jpg', 'a.tmp', 'cache\x', 'b1', 'b2', 'b3', '[x', 'sub\deep\k.iso', 'sub\k.iso', 'other\sub\k.iso') { Rnd "parbit\$n" 1000 }
    [IO.File]::WriteAllText((Full '.parbitignore'), "*(1).jpg`r`n*.tmp`r`ncache/`r`nb[!23]`r`n[x`r`n[z-a]`r`nsub/*.iso`r`n")
    Pb update | Out-Null; Check 'rc 0' ($RC -eq 0)
    $left = @(Get-ChildItem '.parbit' -Recurse -Force -Filter '.parbit-meta' | ForEach-Object { $_.Directory.Name } | Sort-Object) -join ' '
    Check "protects only the rest ($left)" ($left -eq 'b2 b3 foto.jpg k.iso')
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

Set-Location $HERE; [Environment]::CurrentDirectory = $HERE   # or the folder is in use, and can't be removed
Remove-Item $ROOT -Recurse -Force -ErrorAction SilentlyContinue
''
"$($script:PASS) passed, $($script:FAIL) failed"
if ($script:FAIL) { $script:FAILED | ForEach-Object { "  $_" }; exit 1 }
exit 0
