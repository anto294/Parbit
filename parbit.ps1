# parbit.ps1 — Windows twin of parbit.sh: protect the files in the "parbit" folder
# next to this script with par2. Start it with parbit.bat (double-click = menu).
#
# Same on-disk format as parbit.sh, so one drive can be used from Linux and Windows:
#   parbit\photos\a.jpg  ->  .parbit\photos\a.jpg\data.par2, data.vol*.par2, .parbit-meta
# and the same .parbit.conf, .parbitignore, .parbit.log, .parbit.state, .parbit.journal.
#
# Exit codes: 0 all good, 1 damaged but repairable files found,
#             2 unrecoverable files or par2 errors, 3 usage/setup error.
#
# Works with Windows PowerShell 5.1 (built into Windows 10/11) and PowerShell 7.

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch {}

$VERSION    = '2.1.2'
$SCRIPT_DIR = $PSScriptRoot
$DATA       = Join-Path $SCRIPT_DIR 'parbit'
$STORE      = Join-Path $SCRIPT_DIR '.parbit'
$TMP        = Join-Path $SCRIPT_DIR '.parbit.tmp'
$LOG        = Join-Path $SCRIPT_DIR '.parbit.log'
$LOCK       = Join-Path $SCRIPT_DIR '.parbit.lock'
$CONF       = Join-Path $SCRIPT_DIR '.parbit.conf'
$IGNORE_FILE= Join-Path $SCRIPT_DIR '.parbitignore'
$STATE      = Join-Path $SCRIPT_DIR '.parbit.state'
$QUAR       = Join-Path $SCRIPT_DIR '.parbit-quarantine'
$JOURNAL    = Join-Path $SCRIPT_DIR '.parbit.journal'
$ALIAS_DIR  = Join-Path $SCRIPT_DIR '.parbit.alias'
$META       = '.parbit-meta'
$PAR        = 'data.par2'
$UTF8       = New-Object Text.UTF8Encoding $false
$EPOCH      = 621355968000000000   # ticks of 1970-01-01 UTC

$md5 = [Security.Cryptography.MD5]::Create()
$TASK = 'parbit-' + (($md5.ComputeHash($UTF8.GetBytes($SCRIPT_DIR)) | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 8)

$PAR2 = Join-Path $SCRIPT_DIR 'bin\par2.exe'
if (-not (Test-Path -LiteralPath $PAR2)) {
    $c = Get-Command par2.exe -ErrorAction SilentlyContinue
    $PAR2 = if ($c) { $c.Source } else { $null }
}

# rel paths use "/" like parbit.sh; these turn them into Windows paths
function DPath([string]$rel) { Join-Path $DATA  ($rel -replace '/', '\') }
function SPath([string]$rel) { Join-Path $STORE ($rel -replace '/', '\') }

# ---------------------------------------------------------------- settings

$CFG = @{ REDUNDANCY = 20; NOTIFY = 'problems'; KEEP_DAMAGED = 'no'; AUTO_REPAIR = 'yes'
        DELETE_GUARD = 50; VERIFY_REMIND = 180; JOBS = 1 }
$CONF_KEYS = @('REDUNDANCY', 'NOTIFY', 'KEEP_DAMAGED', 'AUTO_REPAIR', 'DELETE_GUARD', 'VERIFY_REMIND', 'JOBS')
$LOG_MAX = 1048576

function Test-Setting([string]$k, [string]$v) {
    $n = 0
    switch ($k) {
        'REDUNDANCY'    { return ([int]::TryParse($v, [ref]$n) -and $v -match '^\d+$' -and $n -ge 1 -and $n -le 100) }
        'DELETE_GUARD'  { return ([int]::TryParse($v, [ref]$n) -and $v -match '^\d+$' -and $n -ge 1 -and $n -le 100) }
        'VERIFY_REMIND' { return ([int]::TryParse($v, [ref]$n) -and $v -match '^\d+$' -and $n -le 3650) }
        'JOBS'          { return ([int]::TryParse($v, [ref]$n) -and $v -match '^\d+$' -and $n -ge 1 -and $n -le 64) }
        'NOTIFY'        { return ($v -ceq 'all' -or $v -ceq 'problems' -or $v -ceq 'off') }
        'KEEP_DAMAGED'  { return ($v -ceq 'yes' -or $v -ceq 'no') }
        'AUTO_REPAIR'   { return ($v -ceq 'yes' -or $v -ceq 'no') }
    }
    return $false
}

function Load-Config {
    if (Test-Path -LiteralPath $CONF) {
        foreach ($line in [IO.File]::ReadAllLines($CONF, $UTF8)) {
            $i = $line.IndexOf('='); if ($i -lt 0) { continue }
            $k = ($line.Substring(0, $i) -replace '\s', '').ToUpper()
            $v = $line.Substring($i + 1); $h = $v.IndexOf('#'); if ($h -ge 0) { $v = $v.Substring(0, $h) }
            $v = $v -replace '\s', ''
            if ($k -eq '' -or $k.StartsWith('#')) { continue }
            if ($CONF_KEYS -contains $k -and (Test-Setting $k $v)) { $CFG[$k] = $v }
        }
    }
    $e = $env:PARBIT_REDUNDANCY
    if ($e -and (Test-Setting 'REDUNDANCY' $e)) { $CFG.REDUNDANCY = $e }
    foreach ($k in 'REDUNDANCY', 'DELETE_GUARD', 'VERIFY_REMIND', 'JOBS') { $CFG[$k] = [int]$CFG[$k] }
}

function Save-Config {
    $t = "# parbit settings — edit with: parbit.sh / parbit.bat config <key> <value>`n" +
         "REDUNDANCY=$($CFG.REDUNDANCY)      # % recovery data per file (1-100)`n" +
         "NOTIFY=$($CFG.NOTIFY)              # all | problems | off`n" +
         "KEEP_DAMAGED=$($CFG.KEEP_DAMAGED)  # yes | no`n" +
         "AUTO_REPAIR=$($CFG.AUTO_REPAIR)    # yes | no (scheduled runs)`n" +
         "DELETE_GUARD=$($CFG.DELETE_GUARD)  # % of vanished files that triggers the guard`n" +
         "VERIFY_REMIND=$($CFG.VERIFY_REMIND)  # days between full verifies before a reminder (0 = off)`n" +
         "JOBS=$($CFG.JOBS)                  # files verified in parallel (1-64)`n"
    [IO.File]::WriteAllText($CONF, $t, $UTF8)
}

$IGNORES = @()
function Load-Ignore {
    $script:IGNORES = @()
    if (-not (Test-Path -LiteralPath $IGNORE_FILE)) { return }
    $list = New-Object Collections.Generic.List[string]
    foreach ($line in [IO.File]::ReadAllLines($IGNORE_FILE, $UTF8)) {
        $l = $line.Trim(); if ($l -eq '' -or $l.StartsWith('#')) { continue }
        $list.Add($l.TrimEnd('/'))
    }
    $script:IGNORES = $list.ToArray()
}

# gitignore-like, case-sensitive like parbit.sh (so both protect the same files):
# "*.tmp" matches the name at any depth, "cache" also everything below a folder
# called cache, "a/b/*.iso" the full path.
function Test-Ignored([string]$rel) {
    $name = $rel.Substring($rel.LastIndexOf('/') + 1)
    foreach ($p in $IGNORES) {
        if ($rel -clike $p -or $rel -clike "$p/*" -or $name -clike $p -or $rel -clike "*/$p/*") { return $true }
    }
    return $false
}

# ---------------------------------------------------------------- output helpers

$ASSUME_YES = $false; $DRY_RUN = $false; $QUIET = $false; $VERBOSE = $false; $COLOR = $true; $IN_MENU = $false
$IS_TTY = -not ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected)

function Init-Colors {
    $e = [char]27
    if ($COLOR -and -not [Console]::IsOutputRedirected -and -not $env:NO_COLOR) {
        $script:BOLD = "$e[1m"; $script:DIM = "$e[2m"; $script:RED = "$e[31m"; $script:GRN = "$e[32m"
        $script:YEL = "$e[33m"; $script:CYN = "$e[36m"; $script:RST = "$e[0m"
    } else {
        $script:BOLD = ''; $script:DIM = ''; $script:RED = ''; $script:GRN = ''; $script:YEL = ''; $script:CYN = ''; $script:RST = ''
    }
}

$PROGRESS_ON = $false
function Clear-Progress { if ($script:PROGRESS_ON) { [Console]::Write("`r$([char]27)[K") }; $script:PROGRESS_ON = $false }
function Progress([int]$i, [int]$n, [string]$label) {
    if ($QUIET -or [Console]::IsOutputRedirected) { return }
    $cols = 80; try { $cols = [Console]::WindowWidth } catch {}
    $w = 20; $fill = [int][math]::Floor($i * $w / [math]::Max($n, 1))
    $head = '[{0}] {1}/{2} ' -f (('#' * $fill).PadRight($w)), $i, $n
    $room = [math]::Max($cols - $head.Length - 1, 5)
    if ($label.Length -gt $room) { $label = [char]0x2026 + $label.Substring($label.Length - $room + 1) }
    [Console]::Write("`r$([char]27)[K${DIM}$head$label${RST}")
    $script:PROGRESS_ON = $true
}

function Say([string]$m)  { Clear-Progress; if (-not $QUIET) { [Console]::WriteLine($m) } }
function Warn([string]$m) { Clear-Progress; [Console]::WriteLine($m) }   # always shown
function Log([string]$m)  { [IO.File]::AppendAllText($LOG, ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) + "`n", $UTF8) }
function Die([string]$m)  { Clear-Progress; [Console]::Error.WriteLine("${RED}parbit:${RST} $m"); throw (New-Object ParbitExit 3) }

Add-Type -TypeDefinition 'public class ParbitExit : System.Exception { public int Code; public ParbitExit(int c) { Code = c; } }'

function Rotate-Log {
    if ((Test-Path -LiteralPath $LOG) -and (Get-Item -LiteralPath $LOG).Length -gt $LOG_MAX) {
        Move-Item -LiteralPath $LOG -Destination "$LOG.1" -Force
    }
}

function Ask([string]$q, [string]$def = 'n') {
    if ($ASSUME_YES) { return $true }
    if (-not $IS_TTY) { return ($def -eq 'y') }
    Clear-Progress
    if ($def -eq 'y') { $r = Read-Host "$q [Y/n]"; return ($r -eq '' -or $r -match '^[yYsS]') }
    $r = Read-Host "$q [y/N]"; return ($r -match '^[yYsS]')
}

function Wait-Key {
    if ($IN_MENU) { [Console]::Write("`n${DIM}Press any key to continue…${RST}"); [void][Console]::ReadKey($true); [Console]::WriteLine() }
}

function Plural([long]$n, [string]$word) { if ($n -eq 1) { return "1 $word" }; return "$n ${word}s" }
function Clear-Screen { if (-not [Console]::IsOutputRedirected) { [Console]::Write("$([char]27)[H$([char]27)[2J$([char]27)[3J") } }

function Human([long]$n) {
    $u = 'B', 'KB', 'MB', 'GB', 'TB', 'PB'; $x = [double]$n; $i = 0
    while ($x -ge 1024 -and $i -lt $u.Count - 1) { $x /= 1024; $i++ }
    if ($i -eq 0) { return "${n}B" }
    return ('{0:0.0}{1}' -f $x, $u[$i]).Replace(',', '.')
}
function Dir-Bytes([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) { return [long]0 }
    $t = [long]0
    foreach ($f in [IO.Directory]::EnumerateFiles($p, '*', 'AllDirectories')) { $t += (New-Object IO.FileInfo $f).Length }
    return $t
}

function Notify([string]$kind, [string]$title, [string]$body) {
    $line = "$title — " + ($body -replace "`n", ' | ')
    if ($CFG.NOTIFY -eq 'off' -or ($CFG.NOTIFY -eq 'problems' -and $kind -eq 'info')) { Log "NOTIFY (not shown): $line"; return }
    Log "NOTIFY: $line"
    # the balloon lives in a hidden process of its own: showing it must not block
    # (a key pressed meanwhile would be eaten by the next "Press any key")
    try {
        $icon = 'Information'; if ($kind -eq 'problem') { $icon = 'Warning' }
        $t = "'" + ($title -replace "'", "''") + "'"; $b = "'" + ($body -replace "'", "''") + "'"
        $code = 'Add-Type -AssemblyName System.Windows.Forms, System.Drawing; ' +
                '$ni = New-Object Windows.Forms.NotifyIcon; $ni.Icon = [Drawing.SystemIcons]::' + $icon + '; $ni.Visible = $true; ' +
                '$ni.ShowBalloonTip(10000, ' + $t + ', ' + $b + ', [Windows.Forms.ToolTipIcon]::None); Start-Sleep -Seconds 10; $ni.Dispose()'
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
        Start-Process -FilePath (Get-Process -Id $PID).Path -WindowStyle Hidden `
            -ArgumentList '-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-EncodedCommand', $enc
    } catch {}
}

function Short-List([string[]]$items) {
    $o = @(); $n = 0
    foreach ($r in $items) { if ($n++ -lt 5) { $o += [string][char]0x2022 + " $r" } }
    if ($items.Count -gt 5) { $o += [string][char]0x2026 + " and $($items.Count - 5) more" }
    return ($o -join "`n")
}

function State-Set([string]$k, [string]$v) {
    $lines = @(); if (Test-Path -LiteralPath $STATE) { $lines = @([IO.File]::ReadAllLines($STATE, $UTF8) | Where-Object { -not $_.StartsWith("$k=") }) }
    $lines += "$k=$v"
    [IO.File]::WriteAllText("$STATE.new", (($lines -join "`n") + "`n"), $UTF8)
    Move-Item -LiteralPath "$STATE.new" -Destination $STATE -Force
}
function State-Get([string]$k) {
    if (-not (Test-Path -LiteralPath $STATE)) { return '' }
    foreach ($l in [IO.File]::ReadAllLines($STATE, $UTF8)) { if ($l.StartsWith("$k=")) { return $l.Substring($k.Length + 1) } }
    return ''
}
function Days-Since([string]$ts) {
    $d = [datetime]::ParseExact($ts, 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    return [int][math]::Floor(((Get-Date) - $d).TotalDays)
}

$VERIFY_DAYS = 0
function Verify-Overdue {
    if (-not $CFG.VERIFY_REMIND -or -not (Test-Path -LiteralPath $STORE)) { return $false }
    $ref = State-Get 'last_verify'; if (-not $ref) { $ref = State-Get 'first_update' }
    if (-not $ref) { return $false }
    $script:VERIFY_DAYS = Days-Since $ref
    return ($script:VERIFY_DAYS -ge $CFG.VERIFY_REMIND)
}
function Verify-Age {
    $lv = State-Get 'last_verify'
    if (-not $lv) { if (Verify-Overdue) { return "${YEL}never — time for a verify${RST}" }; return 'never' }
    $days = Days-Since $lv
    if ($CFG.VERIFY_REMIND -and $days -ge $CFG.VERIFY_REMIND) { return "${YEL}$lv ($days days ago) — time for a verify${RST}" }
    return "$lv ($days days ago)"
}

# ---------------------------------------------------------------- par2

# Windows command-line quoting (CommandLineToArgvW rules)
function Quote-Arg([string]$a) {
    if ($a -ne '' -and $a -notmatch '[\s"]') { return $a }
    return '"' + (($a -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}
function New-Par2([string]$dir, [string[]]$argv) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $PAR2
    $psi.Arguments = ($argv | ForEach-Object { Quote-Arg $_ }) -join ' '
    $psi.WorkingDirectory = $dir
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
    $p = [Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    return @{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}
# par2 always runs from inside the parity folder with the relative name "data.par2"
$P2_OUT = ''
function Par2-In([string]$dir, [string[]]$argv) {
    $j = New-Par2 $dir $argv
    $j.P.WaitForExit()
    $script:P2_OUT = ($j.Out.Result + $j.Err.Result).Trim()
    return $j.P.ExitCode
}

# A scratch hard link (or copy, if hard links are not supported, e.g. on exFAT)
function Make-Alias([string]$file, [string]$name) {
    $p = Join-Path $ALIAS_DIR ($name -replace '/', '\')
    Remove-Tree $ALIAS_DIR
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($p))
    try { [void](New-Item -ItemType HardLink -Path $p -Target $file -ErrorAction Stop); return $true }
    catch { [IO.File]::Copy($file, $p); return $false }
}
function Remove-Tree([string]$p) {
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
}

# A parity set remembers the name its file had when it was protected (see
# parbit.sh). To verify, par2 must find the file under that name: it is renamed
# back for the check and returned right after; the journal puts it back if the
# run is interrupted. If the old name is taken, a scratch link/copy is used.
$ATTACH_MODE = ''; $ATTACH_REL = ''; $ATTACH_DIRS = @(); $P2_BASE = ''; $P2_TARGET = ''
function Attach([string]$rel) {
    $f = DPath $rel
    $m = Meta-Get (SPath $rel)
    $script:ATTACH_REL = $rel; $script:ATTACH_DIRS = @()
    if ($m.Alias) {
        $name = if ($m.Name) { $m.Name } else { 'file' }
        [void](Make-Alias $f $name)
        $script:P2_BASE = $ALIAS_DIR; $script:P2_TARGET = Join-Path $ALIAS_DIR ($name -replace '/', '\'); $script:ATTACH_MODE = 'alias'; return
    }
    $name = if ($m.Name) { $m.Name } else { $rel }
    $dst = DPath $name
    if ($name -ceq $rel) {
        $script:P2_BASE = $DATA; $script:P2_TARGET = $f; $script:ATTACH_MODE = 'direct'
    } elseif (-not (Test-Path -LiteralPath $dst)) {
        $p = [IO.Path]::GetDirectoryName($dst); $dirs = @()
        while (-not (Test-Path -LiteralPath $p)) { $dirs += $p; $p = [IO.Path]::GetDirectoryName($p) }   # deepest first
        $script:ATTACH_DIRS = $dirs
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dst))
        [IO.File]::WriteAllBytes($JOURNAL, $UTF8.GetBytes("$name`0$rel`0"))
        [IO.File]::Move($f, $dst)
        $script:P2_BASE = $DATA; $script:P2_TARGET = $dst; $script:ATTACH_MODE = 'renamed'
    } else {
        [void](Make-Alias $f $name)
        $script:P2_BASE = $ALIAS_DIR; $script:P2_TARGET = Join-Path $ALIAS_DIR ($name -replace '/', '\'); $script:ATTACH_MODE = 'alias'
    }
}
function Detach {
    switch ($script:ATTACH_MODE) {
        'renamed' {
            [IO.File]::Move($script:P2_TARGET, (DPath $script:ATTACH_REL))
            foreach ($d in $script:ATTACH_DIRS) { try { [IO.Directory]::Delete($d) } catch {} }
            Remove-Item -LiteralPath $JOURNAL -Force -ErrorAction SilentlyContinue
        }
        'alias' { Remove-Tree $ALIAS_DIR }
    }
    $script:ATTACH_MODE = ''
}
# Put back a file left under its old name by an interrupted run (either OS).
function Recover-Journal {
    if (-not (Test-Path -LiteralPath $JOURNAL)) { return }
    $parts = $UTF8.GetString([IO.File]::ReadAllBytes($JOURNAL)).Split([char]0)
    for ($i = 0; $i + 1 -lt $parts.Count; $i += 2) {
        $name = $parts[$i]; $rel = $parts[$i + 1]
        if ($name -eq '' -or $rel -eq '') { continue }
        $src = DPath $name; $dst = DPath $rel
        if ((Test-Path -LiteralPath $src) -and -not (Test-Path -LiteralPath $dst)) {
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dst))
            [IO.File]::Move($src, $dst)
            $p = [IO.Path]::GetDirectoryName($src)
            while ($p -ne $DATA) { try { [IO.Directory]::Delete($p) } catch { break }; $p = [IO.Path]::GetDirectoryName($p) }
            Warn "${YEL}Restored${RST} $rel (left under its old name by an interrupted run)."
            Log "journal: restored $rel"
        }
    }
    Remove-Item -LiteralPath $JOURNAL -Force
}

# 4 KiB blocks (at least 10 per file) up to ~8 MB files, 2000 blocks above
function Par2-Sizing([long]$s) {
    $bs = [long][math]::Floor(($s + 1999) / 2000)
    $small = [long][math]::Floor(($s + 9) / 10); if ($small -gt 4096) { $small = 4096 }
    if ($bs -lt $small) { $bs = $small }
    $bs = [long][math]::Floor(($bs + 3) / 4) * 4; if ($bs -lt 4) { $bs = 4 }
    $blocks = [long][math]::Floor(($s + $bs - 1) / $bs)
    $rc = [long][math]::Floor(($blocks * $CFG.REDUNDANCY + 99) / 100); if ($rc -lt 1) { $rc = 1 }
    return @("-s$bs", "-c$rc", '-n1')
}

# "size mtime" exactly as parbit.sh writes it: mtime in Unix seconds, 9 decimals
function Format-State([long]$len, [datetime]$utc) {
    $t = $utc.Ticks - $EPOCH
    $sec = [long][math]::Floor([decimal]$t / 10000000)
    $frac = $t - $sec * 10000000
    return '{0} {1}.{2:D7}00' -f $len, $sec, $frac
}
function File-State([string]$path) {
    $fi = New-Object IO.FileInfo $path
    if (-not $fi.Exists) { return $null }
    return Format-State $fi.Length $fi.LastWriteTimeUtc
}

# .parbit-meta: "size mtime", "r=<redundancy>", "alias=0|1", optional "name=<name in the parity set>"
function Meta-Get([string]$dir) {
    $p = Join-Path $dir $META
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    $l = @([IO.File]::ReadAllLines($p, $UTF8)) + @('', '', '', '')
    $a = $l[2] -replace '^alias=', ''; if ($a -eq '') { $a = '0' }
    return @{ State = $l[0]; R = ($l[1] -replace '^r=', ''); Alias = ($a -eq '1'); Name = ($l[3] -replace '^name=', '') }
}
function Meta-Write([string]$dir, [string]$st, [string]$r, [bool]$alias, [string]$name = '') {
    $t = "$st`nr=$r`nalias=$([int]$alias)`n"; if ($name) { $t += "name=$name`n" }
    [IO.File]::WriteAllText((Join-Path $dir $META), $t, $UTF8)
}
function Meta-Restamp([string]$dir, [string]$st) {
    $m = Meta-Get $dir; Meta-Write $dir $st $m.R $m.Alias $m.Name
}

# same size, mtime moved by a whole number of quarter hours, same sub-second part
function Test-TzShift([string]$old, [string]$cur) {
    $o = $old.Split(' '); $n = $cur.Split(' ')
    if ($o[0] -ne $n[0]) { return $false }
    $ot = $o[1].Split('.'); $nt = $n[1].Split('.')
    if ($ot[1] -ne $nt[1]) { return $false }
    $d = [math]::Abs([long]$nt[0] - [long]$ot[0])
    return ($d -gt 0 -and $d % 900 -eq 0 -and $d -le 26 * 3600)
}

$CHECK_OUT = ''
function Par2-Check([string]$rel) {
    Attach $rel
    try { $rc = Par2-In (SPath $rel) @('verify', '-q', '-q', '-B', $script:P2_BASE, $PAR) }
    finally { Detach }
    $script:CHECK_OUT = $script:P2_OUT
    return $rc
}

function List-Protected {
    $o = New-Object Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $STORE)) { return ,$o }
    foreach ($m in [IO.Directory]::EnumerateFiles($STORE, $META, 'AllDirectories')) {
        $d = [IO.Path]::GetDirectoryName($m)
        $o.Add(($d.Substring($STORE.Length + 1) -replace '\\', '/'))
    }
    $o.Sort([StringComparer]::Ordinal)
    return ,$o
}

# all regular files under parbit\ (links/junctions are skipped, like find -type f)
function Get-DataFiles {
    $o = New-Object Collections.Generic.List[IO.FileInfo]
    $stack = New-Object Collections.Generic.Stack[IO.DirectoryInfo]
    $stack.Push((New-Object IO.DirectoryInfo $DATA))
    while ($stack.Count) {
        $d = $stack.Pop()
        try { $items = $d.GetFileSystemInfos() } catch { Warn "${YEL}cannot read${RST} $($d.FullName)"; continue }
        foreach ($i in $items) {
            if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($i -is [IO.DirectoryInfo]) { $stack.Push($i) } else { $o.Add($i) }
        }
    }
    return ,$o
}

function New-List { return ,(New-Object Collections.Generic.List[string]) }

# Compare parbit\ with .parbit\ (same lists as parbit.sh's scan)
function Scan {
    foreach ($v in 'NEW', 'MOD', 'DEL', 'DROP', 'MOV_FROM', 'MOV_TO', 'STALE_R', 'BADNAME') { Set-Variable -Scope Script -Name $v -Value (New-List) }
    $script:UNCH = 0; $script:IGNORED = 0; $script:EMPTY = 0; $script:DATA_BYTES = [long]0
    $seen = @{}; $newst = @{}
    Load-Ignore
    foreach ($fi in (Get-DataFiles)) {
        $rel = $fi.FullName.Substring($DATA.Length + 1) -replace '\\', '/'
        if (Test-Ignored $rel) { $script:IGNORED++; continue }
        if ($fi.Length -eq 0) { $script:EMPTY++; continue }
        if ($rel.Contains("`n")) { $script:BADNAME.Add($rel); continue }
        $seen[$rel] = 1
        $st = Format-State $fi.Length $fi.LastWriteTimeUtc
        $script:DATA_BYTES += $fi.Length
        $m = Meta-Get (SPath $rel)
        if (-not $m) { $script:NEW.Add($rel); $newst[$rel] = $st }
        elseif ($st -ne $m.State) { $script:MOD.Add($rel) }
        else { $script:UNCH++; if ($m.R -ne [string]$CFG.REDUNDANCY) { $script:STALE_R.Add($rel) } }
    }
    foreach ($rel in (List-Protected)) {
        if ($seen.ContainsKey($rel)) { continue }
        if (Test-Path -LiteralPath (DPath $rel)) { $script:DROP.Add($rel) } else { $script:DEL.Add($rel) }
    }

    # moves: pair vanished and new files by size+mtime, only when unambiguous
    if (-not ($script:DEL.Count -and $script:NEW.Count)) { return }
    $delkey = @{}; $dcount = @{}; $ncount = @{}; $gone = @{}; $came = @{}
    foreach ($rel in $script:DEL) {
        $m = Meta-Get (SPath $rel); if (-not $m) { continue }
        $delkey[$m.State] = $rel; $dcount[$m.State] = 1 + [int]$dcount[$m.State]
    }
    foreach ($rel in $script:NEW) { $k = $newst[$rel]; $ncount[$k] = 1 + [int]$ncount[$k] }
    foreach ($rel in $script:NEW) {
        $k = $newst[$rel]
        if (-not ($delkey.ContainsKey($k) -and $dcount[$k] -eq 1 -and $ncount[$k] -eq 1)) { continue }
        $script:MOV_FROM.Add($delkey[$k]); $script:MOV_TO.Add($rel)
        $gone[$delkey[$k]] = 1; $came[$rel] = 1
    }
    if (-not $script:MOV_TO.Count) { return }
    $keep = New-List; foreach ($rel in $script:NEW) { if (-not $came.ContainsKey($rel)) { $keep.Add($rel) } }; $script:NEW = $keep
    $keep = New-List; foreach ($rel in $script:DEL) { if (-not $gone.ContainsKey($rel)) { $keep.Add($rel) } }; $script:DEL = $keep
}

function Print-List([string]$c, [string]$sym, [int]$lim, $items) {
    $n = 0
    foreach ($r in $items) {
        if ($lim -and $n -ge $lim) { Say "    ${DIM}… and $($items.Count - $n) more (use -v to list all)${RST}"; break }
        Say "    $c$sym${RST} $r"; $n++
    }
}

function Print-BadNames([int]$lim) {
    if ($script:BADNAME.Count) {
        Warn "${YEL}$($script:BADNAME.Count) file(s) not protected: the name contains a line break${RST} (rename to protect):"
        Print-List ${YEL} '!' $lim $script:BADNAME
    }
}

function Pending-Count { return $script:NEW.Count + $script:MOD.Count + $script:DEL.Count + $script:DROP.Count + $script:MOV_TO.Count }

function Print-Plan {
    $lim = 10; if ($VERBOSE) { $lim = 0 }
    Print-BadNames $lim
    if ((Pending-Count) -eq 0) {
        Say "${GRN}Everything is up to date${RST} ($($script:UNCH) files protected)."
        if ($script:STALE_R.Count) { Say "${YEL}$($script:STALE_R.Count) files use a different redundancy than $($CFG.REDUNDANCY)%${RST} — 'update --rebuild' to redo them." }
        return
    }
    if ($script:NEW.Count)  { Say "${BOLD}$($script:NEW.Count) new${RST} file(s) to protect:"; Print-List ${GRN} '+' $lim $script:NEW }
    if ($script:MOD.Count)  { Say "${BOLD}$($script:MOD.Count) modified${RST} file(s) to refresh:"; Print-List ${YEL} '~' $lim $script:MOD }
    if ($script:DEL.Count)  { Say "${BOLD}$($script:DEL.Count) deleted${RST} file(s), parity to remove:"; Print-List ${RED} '-' $lim $script:DEL }
    if ($script:DROP.Count) { Say "${BOLD}$($script:DROP.Count) no longer protected${RST} (now ignored, empty or a link), parity to remove:"; Print-List ${RED} '-' $lim $script:DROP }
    if ($script:MOV_TO.Count) {
        $mv = @(); for ($j = 0; $j -lt $script:MOV_TO.Count; $j++) { $mv += "$($script:MOV_FROM[$j])  →  $($script:MOV_TO[$j])" }
        Say "${BOLD}$($script:MOV_TO.Count) moved/renamed${RST} file(s), parity follows them (nothing to recompute):"
        Print-List ${CYN} '→' $lim $mv
    }
}

# ---------------------------------------------------------------- update

function Cmd-Update([bool]$rebuild = $false) {
    $t0 = Get-Date; $errors = 0; $added = 0; $refreshed = 0; $removed = 0; $skipDel = $false
    Scan

    if ($DRY_RUN) {
        Say "${CYN}Dry run — nothing will be changed.${RST}"; Print-Plan
        if ($rebuild -and $script:STALE_R.Count) { Say "$($script:STALE_R.Count) file(s) would be rebuilt at $($CFG.REDUNDANCY)%." }
        return 0
    }
    if ($script:BADNAME.Count -and -not $IN_MENU) { Print-BadNames 10 }
    if ($IN_MENU) {
        Print-Plan
        $extra = 0; if ($rebuild) { $extra = $script:STALE_R.Count }
        if ((Pending-Count) + $extra -eq 0) { return 0 }
        if (-not (Ask 'Proceed?' 'y')) { Say 'Cancelled.'; return 0 }
    }

    [void][IO.Directory]::CreateDirectory($STORE)

    # moved/renamed files: move their parity folder, remember the name inside the set
    $moved = 0
    for ($j = 0; $j -lt $script:MOV_TO.Count; $j++) {
        $from = $script:MOV_FROM[$j]; $to = $script:MOV_TO[$j]; $dst = SPath $to
        if (Test-Path -LiteralPath $dst) { $script:NEW.Add($to); $script:DEL.Add($from); continue }
        $m = Meta-Get (SPath $from)
        if ($m.Alias) { $name = $m.Name }
        else { $name = if ($m.Name) { $m.Name } else { $from }; if ($name -ceq $to) { $name = '' } }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dst))
        [IO.Directory]::Move((SPath $from), $dst)
        Meta-Write $dst $m.State $m.R $m.Alias $name
        Say "${CYN}→${RST} moved: $from → $to"; Log "moved: $from -> $to"
        $moved++
    }

    # 0) same size but new timestamp: check the content before rebuilding
    $edited = New-List; $suspect = New-List; $restamped = 0
    foreach ($rel in $script:MOD) {
        $st = File-State (DPath $rel); if (-not $st) { continue }
        $old = (Meta-Get (SPath $rel)).State
        if ($st.Split(' ')[0] -eq $old.Split(' ')[0]) {
            Progress ($restamped + $suspect.Count + 1) $script:MOD.Count "checking $rel"
            $rc = Par2-Check $rel
            if ($rc -eq 0) {
                Meta-Restamp (SPath $rel) $st
                Say "${DIM}= timestamp changed, content intact: $rel${RST}"; Log "restamped: $rel"
                $restamped++; continue
            }
            if (($rc -eq 1 -or $rc -eq 2) -and (Test-TzShift $old $st)) {
                Warn "${RED}✘ DAMAGED${RST} (timestamp shifted by a time zone, parity kept): $rel"
                Log "damaged after time-zone shift, parity kept: $rel"
                $suspect.Add($rel); continue
            }
        }
        $edited.Add($rel)
    }
    $todo = New-List
    foreach ($r in $script:NEW) { $todo.Add($r) }; foreach ($r in $edited) { $todo.Add($r) }

    # --rebuild: new parity must come from intact content
    if ($rebuild) {
        $n = 0
        foreach ($rel in $script:STALE_R) {
            $n++; Progress $n $script:STALE_R.Count "checking $rel"
            $rc = Par2-Check $rel
            if ($rc -eq 0) { $todo.Add($rel); continue }
            Warn "${RED}✘ DAMAGED${RST} (not rebuilt, old parity kept): $rel"
            Log "damaged, not rebuilt, parity kept: $rel"
            $suspect.Add($rel)
        }
        Clear-Progress
    }

    # 1a) parity of files that are still there but no longer protected
    foreach ($rel in $script:DROP) {
        Remove-Tree (SPath $rel)
        Say "${RED}-${RST} removed parity (no longer protected): $rel"; Log "removed parity (no longer protected): $rel"
        $removed++
    }

    # 1b) parity of vanished files, with a guard against e.g. a missing drive
    if ($script:DEL.Count) {
        $total = $script:UNCH + $script:MOD.Count + $script:DEL.Count + $script:DROP.Count + $moved
        $pct = [int][math]::Floor($script:DEL.Count * 100 / $total)
        if ($total -ge 5 -and $pct -ge $CFG.DELETE_GUARD) {
            Warn "${RED}${BOLD}Warning:${RST} $($script:DEL.Count) of $total protected files ($pct%) are missing from parbit\."
            Warn 'Is the folder/drive connected correctly?'
            if (-not (Ask 'Remove their parity anyway?' 'n')) {
                $skipDel = $true
                Warn "Parity of missing files kept. Run 'update -y' to remove it anyway."
                Notify 'problem' "parbit: $($script:DEL.Count) files missing" "$pct% of protected files vanished; parity was kept.`nRun 'parbit.bat update -y' if the deletion was intended."
            }
        }
        if (-not $skipDel) {
            foreach ($rel in $script:DEL) {
                Remove-Tree (SPath $rel)
                Say "${RED}-${RST} removed parity: $rel"; Log "removed parity: $rel"
                $removed++
            }
        }
    }

    # leftovers of interrupted runs (parity without meta) and empty folders
    foreach ($f in @([IO.Directory]::EnumerateFiles($STORE, $PAR, 'AllDirectories'))) {
        $d = [IO.Path]::GetDirectoryName($f); if (-not (Test-Path -LiteralPath (Join-Path $d $META))) { Remove-Tree $d }
    }
    foreach ($d in @([IO.Directory]::EnumerateDirectories($STORE, '*', 'AllDirectories') | Sort-Object { $_.Length } -Descending)) {
        if (@([IO.Directory]::GetFileSystemEntries($d)).Count -eq 0) { try { [IO.Directory]::Delete($d) } catch {} }
    }

    # 2) create parity for new / modified (/ rebuilt) files
    $i = 0
    foreach ($rel in $todo) {
        $i++; Progress $i $todo.Count $rel
        $f = DPath $rel; $d = SPath $rel
        $st = File-State $f; if (-not $st) { continue }
        $had = Test-Path -LiteralPath (Join-Path $d $META)

        # build in a temp folder, then swap in: an interrupted run never leaves half a set
        Remove-Tree $TMP; [void][IO.Directory]::CreateDirectory($TMP)
        $opts = Par2-Sizing ([long]$st.Split(' ')[0])
        $rc = Par2-In $TMP (@('create', '-q', '-q') + $opts + @('-B', $DATA, $PAR, $f))
        if ($rc -eq 0) {
            Meta-Write $TMP $st ([string]$CFG.REDUNDANCY) $false
            Remove-Tree $d; [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($d))
            [IO.Directory]::Move($TMP, $d)
            if ($had) { Say "${YEL}~${RST} refreshed: $rel"; Log "refreshed: $rel"; $refreshed++ }
            else      { Say "${GRN}+${RST} protected: $rel"; Log "protected: $rel"; $added++ }
        } else {
            Warn "${RED}! ERROR${RST} on ${rel}:"; Warn (($script:P2_OUT -split "`n" | ForEach-Object { "    $_" }) -join "`n")
            Log "ERROR creating parity: $rel"
            $errors++
        }
    }
    Clear-Progress
    Remove-Tree $TMP; Remove-Tree $ALIAS_DIR

    $summary = "$added new, $refreshed refreshed, $removed removed, $errors errors"
    if ($moved) { $summary += ", $moved moved" }
    if ($restamped) { $summary += ", $restamped re-dated" }
    if ($suspect.Count) { $summary += ", $($suspect.Count) damaged" }
    Say "${BOLD}Update:${RST} $summary ($([int]((Get-Date) - $t0).TotalSeconds)s)."
    if ($suspect.Count) {
        Warn "${YEL}Run 'repair' to fix the damaged file(s) listed above.${RST}"
        Notify 'problem' "parbit: $($suspect.Count) damaged file(s)" ("Found during update, repairable with 'parbit.bat repair':`n" + (Short-List $suspect))
    }
    State-Set 'last_update' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    State-Set 'last_update_result' $summary
    if (-not (State-Get 'first_update')) { State-Set 'first_update' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
    if (Verify-Overdue) { Say "${YEL}Reminder:${RST} no full verify for $($script:VERIFY_DAYS) days. Run 'verify' (or 'repair')." }
    if ($errors) { Notify 'problem' 'parbit: update errors' "$errors file(s) could not be protected, see $LOG"; return 2 }
    if ($suspect.Count) { return 1 }
    if ($added + $refreshed + $removed + $moved) { Notify 'info' 'parbit: update done' $summary }
    return 0
}

# ---------------------------------------------------------------- verify / repair

# par2 writes a repaired file as a brand-new file. So par2 repairs a scratch
# link/copy, and the result is written over the real file in place: ACLs,
# attributes and hard links stay as they were.
$REPAIR_OUT = ''
function Repair-One([string]$rel) {
    $f = DPath $rel; $d = SPath $rel
    $q = Join-Path $QUAR ((Get-Date -Format 'yyyyMMdd-HHmmss') + '\' + ($rel -replace '/', '\'))
    $fi = New-Object IO.FileInfo $f
    $mtime = $fi.LastWriteTimeUtc
    $m = Meta-Get $d
    if ($m.Alias) { $name = if ($m.Name) { $m.Name } else { 'file' } } else { $name = if ($m.Name) { $m.Name } else { $rel } }
    $linked = Make-Alias $f $name
    $fixed = Join-Path $ALIAS_DIR ($name -replace '/', '\')
    $ro = $fi.IsReadOnly; if ($ro) { $fi.IsReadOnly = $false }   # also needed to set the time
    try {
        $rc = Par2-In $d @('repair', '-q', '-q', '-B', $ALIAS_DIR, $PAR)
        $script:REPAIR_OUT = $script:P2_OUT
        if ($rc -ne 0 -or -not (Test-Path -LiteralPath $fixed)) { Log "repair failed: $rel"; return $false }
        # par2 keeps the damaged copy as "name.1": no such file = it changed nothing
        $replaced = @(Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($fixed)) -Force |
                      Where-Object { $_.Name -match ('^' + [regex]::Escape([IO.Path]::GetFileName($fixed)) + '\.\d+$') }).Count -gt 0
        if ($replaced -or -not $linked) {
            if ($CFG.KEEP_DAMAGED -eq 'yes') { [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($q)); [IO.File]::Copy($f, "$q.damaged", $true) }
            try {
                $in = [IO.File]::OpenRead($fixed)
                try {
                    $out = New-Object IO.FileStream($f, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
                    try { $in.CopyTo($out); $out.SetLength($in.Length) } finally { $out.Dispose() }
                } finally { $in.Dispose() }
            } catch {
                # e.g. disk full: keep the repaired copy, the parity is still there too
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($q)); [IO.File]::Copy($fixed, "$q.repaired", $true)
                $script:REPAIR_OUT = "could not write the repaired file over $f ($($_.Exception.Message)); repaired copy saved as $q.repaired"
                Log "repair failed (write): $rel"; return $false
            }
        }
        [IO.File]::SetLastWriteTimeUtc($f, $mtime)   # keep the mtime, so the next update has nothing to redo
    } finally {
        Remove-Tree $ALIAS_DIR
        if ($ro) { $fi.Refresh(); $fi.IsReadOnly = $true }
    }
    Meta-Restamp $d (File-State $f)
    Log "repaired: $rel"
    return $true
}

# With JOBS > 1, verify in parallel the files par2 can check where they are
$PRE_RC = @{}
function Precheck($rels) {
    $script:PRE_RC = @{}
    if ($CFG.JOBS -le 1) { return }
    $list = New-Object Collections.Generic.Queue[string]
    foreach ($rel in $rels) {
        if (-not (Test-Path -LiteralPath (DPath $rel))) { continue }
        $m = Meta-Get (SPath $rel); if (-not $m -or $m.Alias -or $m.Name) { continue }
        $list.Enqueue($rel)
    }
    $total = $list.Count; if ($total -le 1) { return }
    $running = @{}; $done = 0
    while ($list.Count -or $running.Count) {
        while ($list.Count -and $running.Count -lt $CFG.JOBS) {
            $rel = $list.Dequeue()
            $running[$rel] = New-Par2 (SPath $rel) @('verify', '-q', '-q', '-B', $DATA, $PAR)
        }
        foreach ($rel in @($running.Keys)) {
            $j = $running[$rel]
            if ($j.P.HasExited) {
                $j.P.WaitForExit(); $script:PRE_RC[$rel] = $j.P.ExitCode; $running.Remove($rel)
                $done++; Progress $done $total $rel
            }
        }
        Start-Sleep -Milliseconds 20
    }
    Clear-Progress
}

# command-line paths -> prefixes relative to parbit\
$FILTERS = @()
function Set-Filters($paths) {
    $script:FILTERS = @()
    foreach ($a in $paths) {
        $abs = [IO.Path]::GetFullPath($a).TrimEnd('\')
        if ($abs -eq $DATA) { $script:FILTERS = @(); return }
        if ($abs.StartsWith("$DATA\", [StringComparison]::OrdinalIgnoreCase)) { $script:FILTERS += ($abs.Substring($DATA.Length + 1) -replace '\\', '/') }
        else { $a = ($a -replace '\\', '/') -replace '^\./', '' -replace '^parbit/', ''; $script:FILTERS += $a.TrimEnd('/') }
    }
}
function Test-Filter([string]$rel) {
    if (-not $script:FILTERS.Count) { return $true }
    foreach ($p in $script:FILTERS) { if ($rel -eq $p -or $rel.StartsWith("$p/", [StringComparison]::OrdinalIgnoreCase)) { return $true } }
    return $false
}

function Cmd-Verify([bool]$doRepair, $paths) {
    $ok = 0; $repaired = New-List; $damaged = New-List; $lost = New-List; $stale = 0; $missing = 0
    $t0 = Get-Date; $bytes = [long]0; $i = 0
    if (-not (Test-Path -LiteralPath $STORE)) { Say "No parity yet: run 'update' first."; return 0 }
    Set-Filters $paths
    $targets = New-List; foreach ($rel in (List-Protected)) { if (Test-Filter $rel) { $targets.Add($rel) } }
    if (-not $targets.Count) { Say 'No protected files match.'; return 0 }
    Precheck $targets

    foreach ($rel in $targets) {
        $i++; Progress $i $targets.Count $rel
        $d = SPath $rel; $f = DPath $rel
        if (-not (Test-Path -LiteralPath $f)) { Say "${DIM}? deleted or moved (run update): $rel${RST}"; $missing++; continue }
        $st = File-State $f; $old = (Meta-Get $d).State
        $size = [long]$st.Split(' ')[0]
        if ($st.Split(' ')[0] -ne $old.Split(' ')[0]) { Say "${DIM}~ modified since protected (run update): $rel${RST}"; $stale++; continue }
        $bytes += $size
        if ($script:PRE_RC.ContainsKey($rel) -and $script:PRE_RC[$rel] -le 2) { $rc = $script:PRE_RC[$rel]; $out = '' }
        else { $rc = Par2-Check $rel; $out = $script:CHECK_OUT }

        if ($st -ne $old) {
            if ($rc -eq 0) {
                Meta-Restamp $d $st; Log "restamped: $rel"
                Say "${DIM}= timestamp changed, content intact: $rel${RST}"; $ok++; continue
            } elseif (-not (Test-TzShift $old $st)) {
                Say "${DIM}~ modified since protected (run update): $rel${RST}"; $stale++; $bytes -= $size; continue
            }
        }

        switch ($rc) {
            0 { $ok++ }
            1 {
                if ($doRepair) {
                    if (Repair-One $rel) { Say "${GRN}✓ REPAIRED:${RST} $rel"; $repaired.Add($rel) }
                    else { Warn "${RED}✘ repair FAILED:${RST} $rel"; Warn "    $($script:REPAIR_OUT)"; $lost.Add($rel) }
                } else {
                    Say "${YEL}✘ DAMAGED (repairable):${RST} $rel"; Log "damaged (repairable): $rel"; $damaged.Add($rel)
                }
            }
            2 { Warn "${RED}✘ DAMAGED (NOT repairable, too much damage):${RST} $rel"; Log "damaged, NOT repairable: $rel"; $lost.Add($rel) }
            default { Warn "${RED}! par2 error ($rc)${RST} on ${rel}:"; Warn "    $out"; Log "par2 error ($rc): $rel"; $lost.Add($rel) }
        }
    }
    Clear-Progress
    $elapsed = [int]((Get-Date) - $t0).TotalSeconds   # before the question below, which waits for an answer

    # verify found damage in a terminal: offer to repair right away
    if (-not $doRepair -and $damaged.Count -and $IS_TTY -and -not $ASSUME_YES -and
        (Ask "$($damaged.Count) damaged file(s) can be repaired. Repair now?" 'y')) {
        foreach ($rel in $damaged) {
            if (Repair-One $rel) { Say "${GRN}✓ REPAIRED:${RST} $rel"; $repaired.Add($rel) }
            else { Warn "${RED}✘ repair FAILED:${RST} $rel"; Warn "    $($script:REPAIR_OUT)"; $lost.Add($rel) }
        }
        $damaged = New-List
    }

    $summary = "$ok intact, $($repaired.Count) repaired, $($damaged.Count) damaged, $($lost.Count) unrecoverable"
    Say ''
    Say ("${BOLD}Checked${RST} $(Plural $targets.Count 'file') ($(Human $bytes)) in ${elapsed}s: " +
         "${GRN}$ok intact${RST}, ${GRN}$($repaired.Count) repaired${RST}, ${YEL}$($damaged.Count) damaged${RST}, ${RED}$($lost.Count) unrecoverable${RST}")
    if (-not $script:FILTERS.Count) {
        Scan
        if ($stale + $missing + $script:NEW.Count) { Say "${DIM}Out of date: $stale modified, $missing deleted/moved, $($script:NEW.Count) unprotected → run 'update'${RST}" }
        State-Set 'last_verify' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); State-Set 'last_verify_result' $summary
    }
    Log "verify: $summary"

    if ($repaired.Count) { Notify 'problem' "parbit: $($repaired.Count) file(s) repaired" (Short-List $repaired) }
    if ($damaged.Count)  { Notify 'problem' "parbit: $($damaged.Count) damaged file(s)" ("Repairable with 'parbit.bat repair':`n" + (Short-List $damaged)) }
    if ($lost.Count)     { Notify 'problem' 'parbit: UNRECOVERABLE file(s)' (Short-List $lost) }
    if ($repaired.Count + $damaged.Count + $lost.Count -eq 0) { Notify 'info' 'parbit: all files intact' "$(Plural $ok 'file') checked" }

    if ($lost.Count) { return 2 }
    if ($damaged.Count) { return 1 }
    return 0
}

# ---------------------------------------------------------------- status

function Fmt-Time($t) { if ($t) { return ([datetime]$t).ToString('yyyy-MM-dd HH:mm') }; return '—' }

function Task-State {
    $t = Get-ScheduledTask -TaskName $TASK -ErrorAction SilentlyContinue
    if (-not $t) { return 'off' }
    $desc = $t.Description -replace '^parbit: ', '' -replace ' check.*$', ''
    if ($t.State -eq 'Disabled') { return "$desc (disabled)" }
    return $desc
}

function Cmd-Status {
    Scan
    $prot = $script:UNCH + $script:MOD.Count + $script:MOV_TO.Count
    $pbytes = Dir-Bytes $STORE; $qbytes = Dir-Bytes $QUAR
    Say "${BOLD}parbit $VERSION${RST}  ${DIM}$SCRIPT_DIR${RST}"
    Say ''
    Say "  Protected files   $prot  ($(Human $script:DATA_BYTES) of data)"
    if ($script:DATA_BYTES -gt 0) { Say "  Parity size       $(Human $pbytes)  ($([int][math]::Floor($pbytes * 100 / $script:DATA_BYTES))% of data)" }
    else { Say "  Parity size       $(Human $pbytes)" }
    Say "  Pending           $($script:NEW.Count) new, $($script:MOD.Count) modified, $($script:DEL.Count) deleted, $($script:MOV_TO.Count) moved, $($script:DROP.Count) to drop"
    $bad = ''; if ($script:BADNAME.Count) { $bad = ", ${YEL}$($script:BADNAME.Count) with a line break in the name${RST}" }
    Say "  Not protected     $($script:IGNORED) ignored, $($script:EMPTY) empty$bad"
    if ($script:STALE_R.Count) { Say "  ${YEL}Other redundancy  $($script:STALE_R.Count) files (not $($CFG.REDUNDANCY)%) → update --rebuild${RST}" }
    $lu = State-Get 'last_update'; if (-not $lu) { $lu = 'never' }
    Say "  Last update       $lu  ${DIM}$(State-Get 'last_update_result')${RST}"
    Say "  Last verify       $(Verify-Age)  ${DIM}$(State-Get 'last_verify_result')${RST}"
    Say "  Schedule          $(Task-State)"
    Say "  Settings          redundancy $($CFG.REDUNDANCY)%, notify $($CFG.NOTIFY), keep damaged $($CFG.KEEP_DAMAGED), auto-repair $($CFG.AUTO_REPAIR), guard $($CFG.DELETE_GUARD)%, remind $($CFG.VERIFY_REMIND)d, jobs $($CFG.JOBS)"
    if ($qbytes) { Say "  Quarantine        $(Human $qbytes) in .parbit-quarantine\" }
    if ($VERBOSE) { Say ''; Print-Plan }
    return 0
}

# ---------------------------------------------------------------- reset / auto

function Cmd-Reset {
    if (-not (Test-Path -LiteralPath $STORE)) { Say 'Nothing to reset.'; return 0 }
    $n = @([IO.Directory]::EnumerateFiles($STORE, $META, 'AllDirectories')).Count
    Warn "This deletes the parity of $n file(s) ($(Human (Dir-Bytes $STORE))). Your data is not touched."
    if (-not $ASSUME_YES) {
        if (-not $IS_TTY) { Die "refusing to reset without a terminal; use 'reset -y'." }
        if (-not (Ask 'Delete ALL parity files?' 'n')) { Say 'Cancelled.'; return 0 }
    }
    Remove-Tree $STORE; Remove-Tree $TMP
    Log 'all parity deleted'
    Say "Parity deleted. Run 'update' to rebuild it."
    if ($IN_MENU -and (Ask 'Rebuild it now?' 'n')) { $script:IN_MENU = $false; [void](Cmd-Update); $script:IN_MENU = $true }
    return 0
}

function Cmd-Auto {
    $rc1 = Cmd-Update
    $rc2 = Cmd-Verify ($CFG.AUTO_REPAIR -eq 'yes') @()
    return [math]::Max($rc1, $rc2)
}

# ---------------------------------------------------------------- schedule (Task Scheduler)

function Cmd-Schedule([string]$freq) {
    if (-not (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) { Die 'Task Scheduler cmdlets not available on this system.' }
    if (-not $freq) {
        Say "Scheduled check: ${BOLD}$(Task-State)${RST}"
        $what = 'verify'; if ($CFG.AUTO_REPAIR -eq 'yes') { $what = 'repair' }
        Say "A scheduled run does 'update' then $what, and notifies you."
        if (-not $IS_TTY) { return 0 }
        Say '  1) daily   2) weekly   3) monthly   4) off   other) keep'
        [Console]::Write('Choice: '); $r = [Console]::ReadKey($true).KeyChar; [Console]::WriteLine($r)
        switch ($r) { '1' { $freq = 'daily' } '2' { $freq = 'weekly' } '3' { $freq = 'monthly' } '4' { $freq = 'off' } default { return 0 } }
    }
    switch ($freq) {
        'status' {
            $t = Get-ScheduledTask -TaskName $TASK -ErrorAction SilentlyContinue
            if (-not $t) { Say 'No scheduled task.'; return 0 }
            $info = Get-ScheduledTaskInfo -TaskName $TASK
            $last = 'never'
            if ($info.LastTaskResult -ne 267011 -and $info.LastRunTime -and $info.LastRunTime.Year -gt 2000) {
                $res = switch ($info.LastTaskResult) { 0 { 'ok' } 1 { 'damaged, repairable' } 2 { 'unrecoverable or errors' }
                                                       267009 { 'running' } default { 'code {0} (0x{0:X})' -f $info.LastTaskResult } }
                $last = "$(Fmt-Time $info.LastRunTime) ($res)"
            }
            Say "$TASK  $(Task-State)"
            Say "  last run  $last"
            Say "  next run  $(Fmt-Time $info.NextRunTime) (up to 15 min later)"
            return 0
        }
        'off' {
            Unregister-ScheduledTask -TaskName $TASK -Confirm:$false -ErrorAction SilentlyContinue
            Log 'schedule: off'; Say 'Schedule removed.'; return 0
        }
        { $_ -in 'daily', 'weekly', 'monthly' } { }
        default { Die "unknown frequency '$freq' (daily, weekly, monthly, off, status)" }
    }
    $at = (Get-Date).Date.AddHours(3)
    switch ($freq) {
        'daily'   { $trig = New-ScheduledTaskTrigger -Daily -At $at }
        'weekly'  { $trig = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At $at }
        'monthly' { $trig = New-ScheduledTaskTrigger -Weekly -WeeksInterval 4 -DaysOfWeek Sunday -At $at }
    }
    $trig.RandomDelay = 'PT15M'
    $ps = (Get-Process -Id $PID).Path
    $act = New-ScheduledTaskAction -Execute $ps -WorkingDirectory $SCRIPT_DIR `
        -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File ' + (Quote-Arg $PSCommandPath) + ' --batch auto')
    # run late if the PC was off; skip without error while the drive is not connected
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopIfGoingOnBatteries -AllowStartIfOnBatteries -Priority 7
    $desc = "parbit: $freq check of $DATA"
    try {
        Register-ScheduledTask -TaskName $TASK -Description $desc -Trigger $trig -Action $act -Settings $set -Force | Out-Null
    } catch { Die "could not create the scheduled task: $($_.Exception.Message)" }
    Log "schedule: $freq"
    Say "${GRN}Scheduled $freq${RST} ($TASK). Next run: $(Fmt-Time (Get-ScheduledTaskInfo -TaskName $TASK).NextRunTime) (up to 15 min later)"
    return 0
}

# ---------------------------------------------------------------- config / ignore / log

function Cmd-Config([string]$k, [string]$v) {
    if (-not $k) { foreach ($k in $CONF_KEYS) { Say ('{0,-13} {1}' -f $k, $CFG[$k]) }; return 0 }
    $key = ($k.ToUpper() -replace '-', '_')
    if ($CONF_KEYS -notcontains $key) { Die "unknown setting '$k' ($($CONF_KEYS -join ' '))" }
    if (-not $v) { Say ([string]$CFG[$key]); return 0 }
    if (-not (Test-Setting $key $v)) { Die "invalid value '$v' for $key" }
    $CFG[$key] = $v; if ($key -in 'REDUNDANCY', 'DELETE_GUARD', 'VERIFY_REMIND', 'JOBS') { $CFG[$key] = [int]$v }
    Save-Config
    Log "config: $key=$v"; Say "$key = $v"
    if ($key -eq 'REDUNDANCY') {
        Say "Existing parity keeps its old redundancy; new and edited files use $v%."
        if (Ask "Rebuild all existing parity at $v% now?" 'n') {
            $m = $script:IN_MENU; $script:IN_MENU = $false; [void](Cmd-Update $true); $script:IN_MENU = $m
        }
    }
    return 0
}

function Cmd-Ignore {
    if (-not (Test-Path -LiteralPath $IGNORE_FILE)) {
        $t = "# parbit ignore list — one pattern per line, relative to parbit/ (use / between folders)`n" +
             "#   *.tmp          files with this name at any depth`n" +
             "#   cache          a file or folder called `"cache`" at any depth`n" +
             "#   videos/*.mkv   a path pattern`n" +
             "# Patterns are case-sensitive. Ignored files that already have parity lose it at the next update.`n"
        [IO.File]::WriteAllText($IGNORE_FILE, $t, $UTF8)
    }
    if ($IS_TTY) {
        $ed = if ($env:VISUAL) { $env:VISUAL } elseif ($env:EDITOR) { $env:EDITOR } else { 'notepad.exe' }
        Start-Process -FilePath $ed -ArgumentList (Quote-Arg $IGNORE_FILE) -Wait
        Scan
        Say "Ignored files now: $($script:IGNORED).  Pending: $($script:NEW.Count) new, $($script:MOD.Count) modified, $($script:DEL.Count + $script:DROP.Count) to drop."
    } else {
        Say ([IO.File]::ReadAllText($IGNORE_FILE, $UTF8))
    }
    return 0
}

function Cmd-Log([string]$lines = '40') {
    if (-not ((Test-Path -LiteralPath $LOG) -or (Test-Path -LiteralPath "$LOG.1"))) { Say 'Log is empty.'; return 0 }
    if ($lines -notmatch '^\d+$') { Die 'log: lines must be a number' }
    $all = @(); foreach ($p in "$LOG.1", $LOG) { if (Test-Path -LiteralPath $p) { $all += [IO.File]::ReadAllLines($p, $UTF8) } }
    foreach ($l in ($all | Select-Object -Last ([int]$lines))) {
        $l = $l -creplace '(ERROR|FAILED|NOT repairable|UNRECOVERABLE|damaged)', "${RED}`$1${RST}"
        $l = $l -creplace '(repaired|protected)', "${GRN}`$1${RST}"
        $l = $l -replace '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)', "${DIM}`$1${RST}"
        Say $l
    }
    return 0
}

# ---------------------------------------------------------------- menu

function Menu-Header {
    Scan
    $prot = $script:UNCH + $script:MOD.Count + $script:MOV_TO.Count
    Clear-Screen
    Say "${BOLD}${CYN}parbit${RST} $VERSION  ${DIM}$SCRIPT_DIR${RST}"
    Say "  ${BOLD}$prot${RST} files protected ($(Human $script:DATA_BYTES)), redundancy $($CFG.REDUNDANCY)%"
    if (Pending-Count) { Say "  ${YEL}Pending: $($script:NEW.Count) new, $($script:MOD.Count) modified, $($script:DEL.Count) deleted, $($script:MOV_TO.Count) moved${RST}" }
    else { Say "  ${GRN}Parity up to date${RST}" }
    Say "  Last verify: $(Verify-Age) ${DIM}$(State-Get 'last_verify_result')${RST}"
    Say "  Schedule: $(Task-State)"
    Say ''
}

function Read-Key { [Console]::Write('› '); $k = [Console]::ReadKey($true); [Console]::WriteLine(); return $k }

function Menu {
    $script:IN_MENU = $true
    if (-not (Test-Path -LiteralPath $DATA)) {
        Say "There is no 'parbit' folder next to the script ($SCRIPT_DIR)."
        if (-not (Ask 'Create it now?' 'y')) { return 0 }
        [void][IO.Directory]::CreateDirectory($DATA); Say "Created $DATA — put the files to protect there."; Wait-Key
    }
    while ($true) {
        Menu-Header
        Say "  ${BOLD}1${RST}  Update parity        ${DIM}protect new/edited files, drop deleted${RST}"
        Say "  ${BOLD}2${RST}  Verify               ${DIM}check integrity (offers repair)${RST}"
        Say "  ${BOLD}3${RST}  Repair               ${DIM}verify and fix damaged files${RST}"
        Say "  ${BOLD}4${RST}  Status               ${DIM}details and pending changes${RST}"
        Say "  ${BOLD}5${RST}  Verify a path…       ${DIM}check only a file or folder${RST}"
        Say "  ${BOLD}6${RST}  Settings"
        Say "  ${BOLD}7${RST}  Ignore list"
        Say "  ${BOLD}8${RST}  Schedule automatic checks"
        Say "  ${BOLD}9${RST}  Activity log"
        Say "  ${BOLD}0${RST}  Reset (delete all parity)"
        Say "  ${BOLD}h${RST}  Help     ${BOLD}q${RST}  Quit"
        $k = Read-Key
        switch -CaseSensitive ([string]$k.KeyChar) {
            '1' { [void](Cmd-Update); Wait-Key }
            '2' { [void](Cmd-Verify $false @()); Wait-Key }
            '3' { [void](Cmd-Verify $true @()); Wait-Key }
            '4' { $script:VERBOSE = $true; [void](Cmd-Status); $script:VERBOSE = $false; Wait-Key }
            '5' {
                $p = Read-Host 'Path inside parbit\'
                if ($p) {
                    if ((Test-Path -LiteralPath (Join-Path $DATA $p)) -or (Test-Path -LiteralPath $p)) {
                        if (Test-Path -LiteralPath (Join-Path $DATA $p)) { $p = Join-Path $DATA $p }
                        [void](Cmd-Verify $false @($p))
                    } else { Warn "Not found: $p" }
                }
                Wait-Key
            }
            '6' { Menu-Settings }
            '7' { [void](Cmd-Ignore); Wait-Key }
            '8' { [void](Cmd-Schedule ''); Wait-Key }
            '9' { [void](Cmd-Log '40'); Wait-Key }
            '0' { [void](Cmd-Reset); Wait-Key }
            { $_ -in 'h', 'H', '?' } { Usage; Wait-Key }
            { $_ -in 'q', 'Q' } { Clear-Screen; return 0 }
            default { if ($k.Key -eq 'Escape') { Clear-Screen; return 0 } }
        }
    }
}

function Menu-Settings {
    while ($true) {
        Clear-Screen
        Say "${BOLD}Settings${RST}  ${DIM}($CONF)${RST}"
        Say ''
        Say "  ${BOLD}1${RST}  Redundancy            ${CYN}$($CFG.REDUNDANCY)%${RST}   ${DIM}recovery data per file; damage up to ~this % is fixable${RST}"
        Say "  ${BOLD}2${RST}  Notifications         ${CYN}$($CFG.NOTIFY)${RST}   ${DIM}all / problems / off${RST}"
        Say "  ${BOLD}3${RST}  Keep damaged copies   ${CYN}$($CFG.KEEP_DAMAGED)${RST}   ${DIM}move them to .parbit-quarantine after repair${RST}"
        Say "  ${BOLD}4${RST}  Scheduled runs repair ${CYN}$($CFG.AUTO_REPAIR)${RST}   ${DIM}no = scheduled runs only verify and notify${RST}"
        Say "  ${BOLD}5${RST}  Mass-deletion guard   ${CYN}$($CFG.DELETE_GUARD)%${RST}   ${DIM}ask before dropping parity if this many files vanish${RST}"
        Say "  ${BOLD}6${RST}  Verify reminder       ${CYN}$($CFG.VERIFY_REMIND) days${RST}   ${DIM}warn when the last full verify is older (0 = off)${RST}"
        Say "  ${BOLD}7${RST}  Parallel verify jobs  ${CYN}$($CFG.JOBS)${RST}   ${DIM}files checked at once (SSD: try $([Environment]::ProcessorCount); HDD: 1)${RST}"
        Say "  ${BOLD}b${RST}  Back"
        $k = Read-Key
        switch ([string]$k.KeyChar) {
            '1' { $v = Read-Host "Redundancy % (1-100) [$($CFG.REDUNDANCY)]"; if ($v) { Try-Config 'REDUNDANCY' $v; Wait-Key } }
            '2' { $v = switch ($CFG.NOTIFY) { 'all' { 'problems' } 'problems' { 'off' } default { 'all' } }; Try-Config 'NOTIFY' $v $true }
            '3' { $v = 'yes'; if ($CFG.KEEP_DAMAGED -eq 'yes') { $v = 'no' }; Try-Config 'KEEP_DAMAGED' $v $true }
            '4' { $v = 'yes'; if ($CFG.AUTO_REPAIR -eq 'yes') { $v = 'no' }; Try-Config 'AUTO_REPAIR' $v $true }
            '5' { $v = Read-Host "Guard % (1-100) [$($CFG.DELETE_GUARD)]"; if ($v) { Try-Config 'DELETE_GUARD' $v; Wait-Key } }
            '6' { $v = Read-Host "Remind after how many days (0 = off) [$($CFG.VERIFY_REMIND)]"; if ($v) { Try-Config 'VERIFY_REMIND' $v; Wait-Key } }
            '7' { $v = Read-Host "Parallel jobs (1-64) [$($CFG.JOBS)]"; if ($v) { Try-Config 'JOBS' $v; Wait-Key } }
            default { if ($k.KeyChar -in 'b', 'B', 'q', 'Q' -or $k.Key -eq 'Escape') { return } }
        }
    }
}
# in the menu an invalid value just prints the error instead of quitting
function Try-Config([string]$k, [string]$v, [bool]$silent = $false) {
    try {
        if ($silent) { $q = $script:QUIET; $script:QUIET = $true; try { [void](Cmd-Config $k $v) } finally { $script:QUIET = $q } }
        else { [void](Cmd-Config $k $v) }
    } catch [ParbitExit] {}
}

# ---------------------------------------------------------------- main

function Usage {
    Say @"
${BOLD}parbit $VERSION${RST} — protect the files in .\parbit with par2 (parity in .\.parbit)

${BOLD}Usage:${RST} parbit.bat [options] [command] [args]
       parbit.bat              interactive menu (double-click) / update (otherwise)

${BOLD}Commands:${RST}
  update [--rebuild]       protect new/modified files, drop parity of deleted files
                           --rebuild also redoes files made with another redundancy
  verify [path…]           check integrity (whole folder or just these paths);
                           in a terminal, offers to repair what it finds
  repair [path…]           verify and repair damaged files
  status                   overview: protected files, sizes, pending changes, last runs
  auto                     update + repair/verify, for scheduled runs
  schedule [daily|weekly|monthly|off|status]
                           run 'auto' periodically with the Windows Task Scheduler
  config [key [value]]     show or change settings ($($CONF_KEYS -join ' '))
  ignore                   edit the ignore list (.parbitignore)
  log [lines]              show the activity log
  reset                    delete all parity files
  menu                     interactive menu
  help                     this text

${BOLD}Options:${RST}
  -y, --yes       answer yes to every question (reset, deletion guard)
  -n, --dry-run   show what 'update' would do without changing anything
  -v, --verbose   list every file (status, dry run)
  -q, --quiet     only print problems
      --no-color  disable colors (also NO_COLOR=1)
  -V, --version   print the version

${BOLD}Exit codes:${RST} 0 ok, 1 damaged but repairable, 2 unrecoverable/errors, 3 usage error
${BOLD}Environment:${RST} PARBIT_REDUNDANCY overrides the redundancy setting
"@
}

function Cleanup {
    Clear-Progress
    if ($script:ATTACH_MODE -eq 'renamed') { try { Detach } catch {} }
    try { Remove-Tree $TMP; Remove-Tree $ALIAS_DIR } catch {}
}

function Main([string[]]$argv) {
    $rest = New-List
    foreach ($a in $argv) {
        switch -CaseSensitive ($a) {
            { $_ -in '-y', '--yes' }     { $script:ASSUME_YES = $true; continue }
            { $_ -in '-n', '--dry-run' } { $script:DRY_RUN = $true; continue }
            { $_ -in '-v', '--verbose' } { $script:VERBOSE = $true; continue }
            { $_ -in '-q', '--quiet' }   { $script:QUIET = $true; continue }
            '--no-color'                 { $script:COLOR = $false; continue }
            '--batch'                    { $script:IS_TTY = $false; continue }   # scheduled runs: never ask
            { $_ -in '-V', '--version' } { [Console]::WriteLine("parbit $VERSION"); return 0 }
            { $_ -in '-h', '--help', '/?' } { $rest = New-List; $rest.Add('help'); break }
            default                      { $rest.Add($a) }
        }
    }
    Init-Colors
    Load-Config

    if (-not $rest.Count) { if ($IS_TTY) { $rest.Add('menu') } else { $rest.Add('update') } }
    $cmd = $rest[0]; $args2 = @($rest | Select-Object -Skip 1)
    $a1 = ''; $a2 = ''; if ($args2.Count -ge 1) { $a1 = $args2[0] }; if ($args2.Count -ge 2) { $a2 = $args2[1] }

    switch ($cmd) {
        'help'   { Usage; return 0 }
        'log'    { if ($a1) { return Cmd-Log $a1 }; return Cmd-Log }
        'config' { return Cmd-Config $a1 $a2 }
    }

    if (-not $PAR2) { Die "par2.exe not found: put it in $SCRIPT_DIR\bin\ (it ships with parbit)." }
    if (-not (Test-Path -LiteralPath $DATA) -and $cmd -ne 'menu' -and $cmd -ne 'schedule') {
        Say "No 'parbit' folder next to the script ($SCRIPT_DIR): nothing to do."; return 0
    }

    try { $lockStream = [IO.File]::Open($LOCK, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch {
        if ($cmd -eq 'auto') { Log 'auto: skipped, another instance is running'; return 0 }
        Die 'another instance is already running.'
    }
    try {
        Rotate-Log
        if (Test-Path -LiteralPath $DATA) { Recover-Journal }
        switch ($cmd) {
            'menu'     { if (-not $IS_TTY) { Die 'the menu needs a console window' }; return Menu }
            'update'   { return Cmd-Update ($a1 -eq '--rebuild') }
            'verify'   { return Cmd-Verify $false $args2 }
            'repair'   { return Cmd-Verify $true $args2 }
            'status'   { return Cmd-Status }
            'auto'     { return Cmd-Auto }
            'schedule' { return Cmd-Schedule $a1 }
            'ignore'   { return Cmd-Ignore }
            'reset'    { return Cmd-Reset }
            default    { Usage; return 3 }
        }
    } finally {
        Cleanup
        $lockStream.Dispose()
        Remove-Item -LiteralPath $LOCK -Force -ErrorAction SilentlyContinue   # fails harmlessly if another run holds it
    }
}

$code = 0
try { $code = [int](@(Main $args)[-1]) }
catch [ParbitExit] { $code = $_.Exception.Code }
catch {
    $msg = "$($_.Exception.Message) (parbit.ps1 line $($_.InvocationInfo.ScriptLineNumber))"
    Cleanup; [Console]::Error.WriteLine("parbit: unexpected error: $msg")
    try { Log "ERROR (unexpected): $msg" } catch {}
    $code = 2
}
exit $code
