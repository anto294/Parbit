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

$VERSION    = '2.2'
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
$REPAIRING  = Join-Path $SCRIPT_DIR '.parbit.repairing'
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

# (Test-Path and Get-Item stumble on hidden files and on folders without permission)
function Exists([string]$p) { return ([IO.File]::Exists($p) -or [IO.Directory]::Exists($p)) }

# An antivirus may hold for a moment the files that were just written: try a few times
function Retry([scriptblock]$what) {
    for ($try = 1; ; $try++) {
        try { & $what; return } catch { if ($try -ge 5) { throw }; Start-Sleep -Milliseconds (100 * $try) }
    }
}
function Move-Over([string]$from, [string]$to) { # replaces $to, also if hidden or read-only
    Retry {
        if ([IO.File]::Exists($to)) { [IO.File]::SetAttributes($to, 'Normal'); [IO.File]::Delete($to) }
        [IO.File]::Move($from, $to)
    }
}
function Write-Text([string]$path, [string]$text) { # by way of a new file, so it is never left half written
    [IO.File]::WriteAllText("$path.new", $text, $UTF8)
    Move-Over "$path.new" $path
}
function Reason($err) { return $err.Exception.GetBaseException().Message }   # of an error caught

# ---------------------------------------------------------------- settings

$CFG = @{ REDUNDANCY = 20; NOTIFY = 'problems'; KEEP_DAMAGED = 'no'; AUTO_REPAIR = 'yes'
        DELETE_GUARD = 50; VERIFY_REMIND = 180; JOBS = 1 }
$CONF_KEYS = @('REDUNDANCY', 'NOTIFY', 'KEEP_DAMAGED', 'AUTO_REPAIR', 'DELETE_GUARD', 'VERIFY_REMIND', 'JOBS')
$LOG_MAX = 1048576
$SAVED_REDUNDANCY = 0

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
    if ([IO.File]::Exists($CONF)) {
        foreach ($line in [IO.File]::ReadAllLines($CONF, $UTF8)) {
            $i = $line.IndexOf('='); if ($i -lt 0) { continue }
            $k = ($line.Substring(0, $i) -replace '\s', '').ToUpper()
            $v = $line.Substring($i + 1); $h = $v.IndexOf('#'); if ($h -ge 0) { $v = $v.Substring(0, $h) }
            $v = $v -replace '\s', ''
            if ($k -eq '' -or $k.StartsWith('#')) { continue }
            if ($CONF_KEYS -contains $k -and (Test-Setting $k $v)) { $CFG[$k] = $v }
        }
    }
    foreach ($k in 'REDUNDANCY', 'DELETE_GUARD', 'VERIFY_REMIND', 'JOBS') { $CFG[$k] = [int]$CFG[$k] }
    $script:SAVED_REDUNDANCY = $CFG.REDUNDANCY   # the environment counts for one run: it must not end up in the file
    $e = $env:PARBIT_REDUNDANCY
    if ($e -and (Test-Setting 'REDUNDANCY' $e)) { $CFG.REDUNDANCY = [int]$e }
}

function Save-Config {
    $t = "# parbit settings — edit with: parbit.sh / parbit.bat config <key> <value>`n" +
         "REDUNDANCY=$($script:SAVED_REDUNDANCY)      # % recovery data per file (1-100)`n" +
         "NOTIFY=$($CFG.NOTIFY)              # all | problems | off`n" +
         "KEEP_DAMAGED=$($CFG.KEEP_DAMAGED)  # yes | no`n" +
         "AUTO_REPAIR=$($CFG.AUTO_REPAIR)    # yes | no (scheduled runs)`n" +
         "DELETE_GUARD=$($CFG.DELETE_GUARD)  # % of vanished files that triggers the guard`n" +
         "VERIFY_REMIND=$($CFG.VERIFY_REMIND)  # days between full verifies before a reminder (0 = off)`n" +
         "JOBS=$($CFG.JOBS)                  # files verified in parallel (1-64)`n"
    try { Write-Text $CONF $t } catch { Die "not saved: can't write ${CONF}: $(Reason $_)" }
}

# A shell pattern (*, ?, [abc], \x) as bash reads it -> regular expression
function Glob-Regex([string]$g) {
    $r = ''; $i = 0
    while ($i -lt $g.Length) {
        $ch = [string]$g[$i]
        if ($ch -eq '*') { $r += '.*' }
        elseif ($ch -eq '?') { $r += '.' }
        elseif ($ch -eq '\' -and $i + 1 -lt $g.Length) { $i++; $r += [regex]::Escape([string]$g[$i]) }
        elseif ($ch -eq '[' -and $g.Substring($i) -match '^\[([!^]?)(\]?[^\]]+)\]') {
            $not = ''; if ($Matches[1]) { $not = '^' }
            $r += '[' + $not + ($Matches[2] -replace '([\\\[\]^])', '\$1') + ']'; $i += $Matches[0].Length - 1
        }
        else { $r += [regex]::Escape($ch) }
        $i++
    }
    return $r
}

# gitignore-like, case-sensitive like parbit.sh (so both protect the same files):
# "*.tmp" matches the name at any depth, "cache" also everything below a folder
# called cache, "a/b/*.iso" the full path.
$IGNORES = @()
function Load-Ignore {
    $script:IGNORES = @()
    if (-not [IO.File]::Exists($IGNORE_FILE)) { return }
    $list = New-Object Collections.Generic.List[object]
    foreach ($line in [IO.File]::ReadAllLines($IGNORE_FILE, $UTF8)) {
        $l = $line.Trim(); if ($l -eq '' -or $l.StartsWith('#')) { continue }
        $l = $l.TrimEnd('/'); $opt = [Text.RegularExpressions.RegexOptions]'Singleline, CultureInvariant'
        foreach ($g in (Glob-Regex $l), [regex]::Escape($l)) {   # the second only if the first makes no sense ("[z-a]")
            try {
                $path = New-Object Text.RegularExpressions.Regex ('^(?:' + $g + '(?:/.*)?|.*/' + $g + '/.*)$'), $opt
                $list.Add(@{ Path = $path; Name = (New-Object Text.RegularExpressions.Regex ('^' + $g + '$'), $opt) }); break
            } catch {}
        }
    }
    $script:IGNORES = $list.ToArray()
}
function Test-Ignored([string]$rel) {
    $name = $rel.Substring($rel.LastIndexOf('/') + 1)
    foreach ($p in $IGNORES) { if ($p.Path.IsMatch($rel) -or $p.Name.IsMatch($name)) { return $true } }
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
function Log([string]$m)  { # (a log that can't be written must not stop a check)
    try { [IO.File]::AppendAllText($LOG, ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) + "`n", $UTF8) } catch {}
}
function Die([string]$m)  { Clear-Progress; [Console]::Error.WriteLine("${RED}parbit:${RST} $m"); throw (New-Object ParbitExit 3) }

# ParbitExit ends the run with an exit code. ParbitLink makes hard links: New-Item would take
# "photo[1].jpg" for a pattern, and link "photo1.jpg" instead.
Add-Type -TypeDefinition @'
public class ParbitExit : System.Exception { public int Code; public ParbitExit(int c) { Code = c; } }
public static class ParbitLink {
    [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
    public static extern bool CreateHardLink(string newFile, string existingFile, System.IntPtr security);
}
'@

function Rotate-Log {
    $fi = New-Object IO.FileInfo $LOG
    if ($fi.Exists -and $fi.Length -gt $LOG_MAX) { try { Move-Over $LOG "$LOG.1" } catch {} }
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

function Noun([long]$n, [string]$word) { if ($n -eq 1) { return $word }; return "${word}s" }   # word, or words
function Plural([long]$n, [string]$word) { return "$n $(Noun $n $word)" }                     # n words
function Clear-Screen { if (-not [Console]::IsOutputRedirected) { [Console]::Write("$([char]27)[H$([char]27)[2J$([char]27)[3J") } }

function Human([long]$n) {
    $u = 'B', 'KB', 'MB', 'GB', 'TB', 'PB'; $x = [double]$n; $i = 0
    while ($x -ge 1024 -and $i -lt $u.Count - 1) { $x /= 1024; $i++ }
    if ($i -eq 0) { return "${n}B" }
    return ('{0:0.0}{1}' -f $x, $u[$i]).Replace(',', '.')
}
function Dir-Bytes([string]$p) {
    if (-not [IO.Directory]::Exists($p)) { return [long]0 }
    $t = [long]0
    foreach ($f in [IO.Directory]::EnumerateFiles($p, '*', 'AllDirectories')) { $t += (New-Object IO.FileInfo $f).Length }
    return $t
}

function Notify([string]$kind, [string]$title, [string]$body) {
    $line = "$title — " + ($body -replace "`n", ' | ')
    if ($CFG.NOTIFY -eq 'off' -or ($CFG.NOTIFY -eq 'problems' -and $kind -eq 'info')) { Log "NOTIFY (not shown): $line"; return }
    Log "NOTIFY: $line"
    # the balloon lives in a hidden process of its own: showing it must not block (a key pressed
    # meanwhile would be eaten by the next "Press any key"). It starts in the system folder, or
    # for 10 seconds the drive could not be ejected. The texts are passed encoded: they hold file
    # names, and PowerShell also ends a string at a typographic apostrophe.
    try {
        $icon = 'Information'; if ($kind -eq 'problem') { $icon = 'Warning' }
        $t, $b = foreach ($s in $title, $body) { "[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" + [Convert]::ToBase64String($UTF8.GetBytes($s)) + "'))" }
        $code = 'Add-Type -AssemblyName System.Windows.Forms, System.Drawing; ' +
                '$ni = New-Object Windows.Forms.NotifyIcon; $ni.Icon = [Drawing.SystemIcons]::' + $icon + '; $ni.Visible = $true; ' +
                '$ni.ShowBalloonTip(10000, ' + $t + ', ' + $b + ', [Windows.Forms.ToolTipIcon]::None); Start-Sleep -Seconds 10; $ni.Dispose()'
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
        Start-Process -FilePath (Get-Process -Id $PID).Path -WindowStyle Hidden -WorkingDirectory ([Environment]::SystemDirectory) `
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
    $lines = @(); if ([IO.File]::Exists($STATE)) { $lines = @([IO.File]::ReadAllLines($STATE, $UTF8) | Where-Object { -not $_.StartsWith("$k=") }) }
    $lines += "$k=$v"
    try { Write-Text $STATE (($lines -join "`n") + "`n") } catch { Warn "could not write ${STATE}: $(Reason $_)" }
}
function State-Get([string]$k) {
    if (-not [IO.File]::Exists($STATE)) { return '' }
    foreach ($l in [IO.File]::ReadAllLines($STATE, $UTF8)) { if ($l.StartsWith("$k=")) { return $l.Substring($k.Length + 1) } }
    return ''
}
function Days-Since([string]$ts) { # a date that can't be read counts as long ago
    $d = [datetime]::MinValue
    [void][datetime]::TryParseExact($ts, 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$d)
    return [int][math]::Floor(((Get-Date) - $d).TotalDays)
}

$VERIFY_DAYS = 0
function Verify-Overdue {
    if (-not $CFG.VERIFY_REMIND -or -not [IO.Directory]::Exists($STORE)) { return $false }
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
    $script:P2_OUT = $j.Err.Result + "`n" + $j.Out.Result
    return $j.P.ExitCode
}
function Par2-Errors([string]$text) { # what par2 said, without the progress and the usual lines
    foreach ($l in ($text -split '[\r\n]+')) {
        if ($l -ne '' -and $l -cnotmatch '^(Loading|Loaded|Opening|Scanning|Verifying|Computing|Constructing|Solving|Repairing|There are|The (block|total) size|No new packets)') { Warn "    $l" }
    }
}
# The parity itself can rot: compare the recovery blocks par2 could load with the number in
# the parity file names ("data.vol000+147.par2"). -1: par2 did not say.
function Count-Blocks([string]$out) {
    if (-not $out.Contains('Loading')) { return -1 }
    $n = 0; foreach ($m in [regex]::Matches($out, 'including (\d+) recovery')) { $n += [int]$m.Groups[1].Value }
    return $n
}
function Parity-Damaged([string]$dir, [int]$blocks) {
    if ($blocks -lt 0) { return $false }
    $want = 0; foreach ($f in [IO.Directory]::GetFiles($dir, 'data.vol*.par2')) { if ($f -match '\+(\d+)\.par2$') { $want += [int]$Matches[1] } }
    return ($want -eq 0 -or $blocks -lt $want)
}

function Remove-Tree([string]$p) {
    if ([IO.Directory]::Exists($p)) { Retry { if ([IO.Directory]::Exists($p)) { Remove-Item -LiteralPath $p -Recurse -Force } } }
}
# Deleting a hard link to a read-only file takes the attribute off the file itself: put it back
$READ_ONLY = ''
function Drop-Scratch {
    Remove-Tree $ALIAS_DIR
    if ($script:READ_ONLY) { try { (New-Object IO.FileInfo $script:READ_ONLY).IsReadOnly = $true } catch {}; $script:READ_ONLY = '' }
}
# The scratch folder, emptied, ready for a file with this name
function New-Scratch([string]$name) {
    Drop-Scratch
    $to = Join-Path $ALIAS_DIR ($name -replace '/', '\')
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($to))
    return $to
}
# A hard link in the scratch folder: $false where they are not supported, e.g. on exFAT
function Link-Alias([string]$file, [string]$name) {
    $to = New-Scratch $name
    try { if (-not [ParbitLink]::CreateHardLink($to, $file, [IntPtr]::Zero)) { return $false } } catch { return $false }
    if ((New-Object IO.FileInfo $file).IsReadOnly) { $script:READ_ONLY = $file }
    return $true
}
function Make-Alias([string]$file, [string]$name) { # link or copy; $true if it is a link
    if (Link-Alias $file $name) { return $true }
    [IO.File]::Copy($file, (New-Scratch $name)); return $false
}

# Can the whole file be read? '' if so, 'sectors' if the drive fails on parts of it (bad
# sectors), otherwise the reason (no permission, in use by another program)
function Read-Trouble([string]$file) {
    try { $fs = New-Object IO.FileStream($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite) } catch { return (Reason $_) }
    try { $buf = New-Object byte[] 1048576; while ($fs.Read($buf, 0, $buf.Length) -gt 0) {}; return '' }
    catch {
        if (($_.Exception.GetBaseException().HResult -band 0xFFFF) -eq 33) { return (Reason $_) }   # locked by a program
        return 'sectors'
    } finally { $fs.Dispose() }
}
# A copy of a file with bad sectors: the parts that can't be read are left as zeros, for
# par2 to rebuild.
function Read-At($fs, [long]$pos, [byte[]]$buf, [int]$count) { # -> bytes read, 0 if the drive can't
    try { $fs.Position = $pos; return $fs.Read($buf, 0, $count) } catch [IO.IOException] { return 0 }
}
function Salvage-Copy([string]$file, [string]$name) {
    $to = New-Scratch $name
    $in = New-Object IO.FileStream($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite, 1)
    try {
        $out = New-Object IO.FileStream($to, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $len = $in.Length; $out.SetLength($len); $buf = New-Object byte[] 1048576; $pos = [long]0; $slow = [long]0
            while ($pos -lt $len) {
                $size = 1048576; if ($pos -lt $slow) { $size = 4096 }   # near a bad sector: 4 KB at a time
                $n = Read-At $in $pos $buf $size
                if ($n -gt 0) { $out.Position = $pos; $out.Write($buf, 0, $n); $pos += $n }
                elseif ($size -eq 4096) { $pos += 4096 }
                else { $slow = $pos + 1048576 }
            }
        } finally { $out.Dispose() }
    } finally { $in.Dispose() }
}

# A parity set remembers the name its file had when it was protected (see
# parbit.sh). To verify, par2 must find the file under that name: it gets a hard link
# with the old name in the scratch folder. Where hard links don't exist (exFAT) the file
# is renamed back for the check and returned right after; the journal puts it back if
# the run is interrupted. If the old name is taken, a scratch copy is used.
$ATTACH_MODE = ''; $ATTACH_REL = ''; $ATTACH_DIRS = @(); $P2_BASE = ''; $P2_TARGET = ''; $SET_NAME = ''
function Set-Name([string]$rel) { # -> SET_NAME, the file's name inside its parity set; returns whether it is a neutral one
    $m = Meta-Get (SPath $rel)
    if ($m.Name) { $script:SET_NAME = $m.Name } elseif ($m.Alias) { $script:SET_NAME = 'file' } else { $script:SET_NAME = $rel }
    return $m.Alias
}
function Attach([string]$rel) { # throws if par2 can't be given the file
    $f = DPath $rel; $script:ATTACH_REL = $rel; $script:ATTACH_DIRS = @()
    $neutral = Set-Name $rel; $name = $script:SET_NAME
    if (-not $neutral -and $name -eq $rel) {   # (or only its case has changed)
        $script:P2_BASE = $DATA; $script:P2_TARGET = $f; $script:ATTACH_MODE = 'direct'; return
    }
    $script:P2_BASE = $ALIAS_DIR; $script:P2_TARGET = Join-Path $ALIAS_DIR ($name -replace '/', '\'); $script:ATTACH_MODE = 'alias'
    if (Link-Alias $f $name) { return }
    $dst = DPath $name
    if (-not $neutral -and -not (Exists $dst)) {
        $dirs = @(); $p = [IO.Path]::GetDirectoryName($dst)
        while (-not (Exists $p)) { $dirs += $p; $p = [IO.Path]::GetDirectoryName($p) }   # deepest first
        try {
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dst))
            [IO.File]::WriteAllBytes($JOURNAL, $UTF8.GetBytes("$name`0$rel`0"))
            [IO.File]::Move($f, $dst)
            $script:ATTACH_DIRS = $dirs; $script:P2_BASE = $DATA; $script:P2_TARGET = $dst; $script:ATTACH_MODE = 'renamed'
            return
        } catch {   # e.g. the old folder's name is now a file
            [IO.File]::Delete($JOURNAL)
            foreach ($d in $dirs) { try { [IO.Directory]::Delete($d) } catch {} }
        }
    }
    [IO.File]::Copy($f, $script:P2_TARGET)
}
function Detach {
    switch ($script:ATTACH_MODE) {
        'renamed' {
            $f = DPath $script:ATTACH_REL
            if (Exists $f) {   # a program wrote a new file there meanwhile: keep both
                Warn "${YEL}$($script:ATTACH_REL) was created again during its check:${RST} the file checked is now $($script:SET_NAME)"
                Log "created again during its check: $($script:ATTACH_REL); the file checked is now $($script:SET_NAME)"
                [IO.File]::Delete($JOURNAL)
            } else {
                try {
                    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($f))
                    Retry { [IO.File]::Move($script:P2_TARGET, $f) }
                    foreach ($d in $script:ATTACH_DIRS) { try { [IO.Directory]::Delete($d) } catch {} }
                    [IO.File]::Delete($JOURNAL)
                } catch {}   # the journal stays, and the next run puts it back
            }
        }
        'alias' { Drop-Scratch }
    }
    $script:ATTACH_MODE = ''
}
# Put back a file left under its old name by an interrupted run (either OS).
function Recover-Journal {
    if (-not [IO.File]::Exists($JOURNAL)) { return }
    $parts = $UTF8.GetString([IO.File]::ReadAllBytes($JOURNAL)).Split([char]0)
    for ($i = 0; $i + 1 -lt $parts.Count; $i += 2) {
        $name = $parts[$i]; $rel = $parts[$i + 1]
        if ($name -eq '' -or $rel -eq '') { continue }
        $src = DPath $name; $dst = DPath $rel
        if ((Exists $src) -and -not (Exists $dst)) {
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dst))
            try { [IO.File]::Move($src, $dst) } catch { return }   # keep the journal, try again next time
            $p = [IO.Path]::GetDirectoryName($src)
            while ($p -ne $DATA) { try { [IO.Directory]::Delete($p) } catch { break }; $p = [IO.Path]::GetDirectoryName($p) }
            Warn "${YEL}Restored${RST} $rel (left under its old name by an interrupted run)."
            Log "journal: restored $rel"
        }
    }
    [IO.File]::Delete($JOURNAL)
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
    if (-not [IO.File]::Exists($p)) { return $null }
    $l = @([IO.File]::ReadAllLines($p, $UTF8)) + @('', '', '', '')
    $a = $l[2] -replace '^alias=', ''; if ($a -eq '') { $a = '0' }
    return @{ State = $l[0]; R = ($l[1] -replace '^r=', ''); Alias = ($a -eq '1'); Name = ($l[3] -replace '^name=', '') }
}
function Meta-Write([string]$dir, [string]$st, [string]$r, [bool]$alias, [string]$name = '') {
    $t = "$st`nr=$r`nalias=$([int]$alias)`n"; if ($name) { $t += "name=$name`n" }
    Write-Text (Join-Path $dir $META) $t
}
function Meta-Restamp([string]$dir, [string]$st) {
    $m = Meta-Get $dir; Meta-Write $dir $st $m.R $m.Alias $m.Name
}

# Two states of a file -> their times in nanoseconds; $null if the size differs (or before 1970)
function Time-Gap([string]$old, [string]$cur) {
    $form = '^(\d+) (\d{1,10})\.(\d{9})$'
    if ($old -notmatch $form) { return $null }; $size = $Matches[1]; $a = [long]($Matches[2] + $Matches[3])
    if ($cur -notmatch $form -or $Matches[1] -ne $size) { return $null }; $b = [long]($Matches[2] + $Matches[3])
    return @{ Old = $a; New = $b; Gap = [math]::Abs($b - $a) }
}
# The same time, as the other system stores it: on exFAT and FAT, Windows keeps only even
# seconds, Linux hundredths too. So less than 2 seconds apart, and one is an even second.
function Same-Time([string]$old, [string]$cur) {
    if ($old -eq $cur) { return $true }
    $gap = Time-Gap $old $cur; if (-not $gap) { return $false }
    return ($gap.Gap -lt 2000000000 -and ($gap.Old % 2000000000 -eq 0 -or $gap.New % 2000000000 -eq 0))
}
# Same size and a new time that no edit would give: moved by a whole number of quarter
# hours (time zone or DST, on exFAT/FAT drives used elsewhere), or rounded to what another
# file system can store (100 ns on NTFS, 10 ms on exFAT, 1 or 2 s on others), or both.
function Clock-Shift([string]$old, [string]$cur) {
    if (Same-Time $old $cur) { return $true }
    $quarter = [long]900000000000
    $gap = Time-Gap $old $cur; if (-not $gap -or $gap.Gap -gt 104 * $quarter + 2000000000) { return $false }   # up to 26 hours
    $rest = $gap.Gap % $quarter; if ($rest -gt $quarter / 2) { $rest = $quarter - $rest }
    foreach ($g in 1, 100, 1000, 1000000, 10000000, 1000000000, 2000000000) { if ($rest -lt $g -and $gap.New % $g -eq 0) { return $true } }
    return $false
}

# par2 verify of one protected file: returns par2's exit code, or 9 if the file could not
# be checked at all (why in CHECK_OUT; par2 would call it damaged). CHECK_BLOCKS: see
# Count-Blocks. UNREADABLE: the drive can't read some parts of it (bad sectors); par2 gives
# up on such a file, so the rest of it is checked in a scratch copy.
$CHECK_OUT = ''; $CHECK_BLOCKS = -1; $UNREADABLE = $false
function Run-Verify([string]$dir, [string]$base) {
    $index = Join-Path $dir $PAR   # par2 wants this file, but the others hold a copy of all it says
    if (-not [IO.File]::Exists($index)) { [IO.File]::WriteAllBytes($index, (New-Object byte[] 0)) }
    $rc = Par2-In $dir @('verify', '-B', $base, $PAR)
    $script:CHECK_OUT = $script:P2_OUT; $script:CHECK_BLOCKS = Count-Blocks $script:P2_OUT
    return $rc
}
function Par2-Check([string]$rel) {
    $f = DPath $rel; $script:UNREADABLE = $false; $script:CHECK_BLOCKS = -1
    try { ([IO.File]::Open($f, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)).Dispose() }   # as par2 opens it
    catch { $script:CHECK_OUT = Reason $_; return 9 }
    try { Attach $rel; $rc = Run-Verify (SPath $rel) $script:P2_BASE }
    catch { $rc = 9; $script:CHECK_OUT = Reason $_ }
    finally { Detach }
    if ($rc -gt 2 -and $rc -ne 9) {
        $why = Read-Trouble $f
        if ($why -eq 'sectors') {
            $script:UNREADABLE = $true
            try { Salvage-Copy $f $script:SET_NAME; $rc = Run-Verify (SPath $rel) $ALIAS_DIR }
            catch { $rc = 9; $script:CHECK_OUT = "the drive can't read parts of it, and a scratch copy failed: $(Reason $_)" }
            Drop-Scratch
        } elseif ($why) { $rc = 9; $script:CHECK_OUT = $why }
    }
    return $rc
}

# Create the parity of one file. It is built in a scratch folder and then swapped in, so
# that an interrupted run never leaves half a set. $false on failure, why in CHECK_OUT.
function Make-Parity([string]$rel) {
    $f = DPath $rel; $d = SPath $rel
    try {
        $st = File-State $f; if (-not $st) { $script:CHECK_OUT = 'the file is gone'; return $false }
        Remove-Tree $TMP; [void][IO.Directory]::CreateDirectory($TMP)
        $rc = Par2-In $TMP (@('create', '-q', '-q') + (Par2-Sizing ([long]$st.Split(' ')[0])) + @('-B', $DATA, $PAR, $f))
        if ($rc -ne 0) { $script:CHECK_OUT = $script:P2_OUT; return $false }
        Meta-Write $TMP $st ([string]$CFG.REDUNDANCY) $false
        Remove-Tree $d; [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($d))
        Retry { [IO.Directory]::Move($TMP, $d) }
        return $true
    } catch { $script:CHECK_OUT = Reason $_; return $false }
}

function List-Protected {
    $o = New-Object Collections.Generic.List[string]
    if (-not [IO.Directory]::Exists($STORE)) { return ,$o }
    foreach ($m in [IO.Directory]::EnumerateFiles($STORE, $META, 'AllDirectories')) {
        $d = [IO.Path]::GetDirectoryName($m)
        $o.Add(($d.Substring($STORE.Length + 1) -replace '\\', '/'))
    }
    $o.Sort([StringComparer]::Ordinal)
    return ,$o
}

# all regular files under parbit\, sorted by path (links/junctions are skipped, like find
# -type f). The folders that can't be read end up in BAD_DIRS.
$BAD_DIRS = @()
function Get-DataFiles {
    $script:BAD_DIRS = @()
    $o = New-Object Collections.Generic.List[IO.FileInfo]
    $stack = New-Object Collections.Generic.Stack[IO.DirectoryInfo]
    $stack.Push((New-Object IO.DirectoryInfo $DATA))
    while ($stack.Count) {
        $d = $stack.Pop()
        try { $items = $d.GetFileSystemInfos() }
        catch { Warn "${YEL}cannot read${RST} $($d.FullName): $(Reason $_)"; $script:BAD_DIRS += $d.FullName; continue }
        foreach ($i in $items) {
            if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($i -is [IO.DirectoryInfo]) { $stack.Push($i) } else { $o.Add($i) }
        }
    }
    $all = $o.ToArray(); $names = New-Object string[] $all.Length
    for ($i = 0; $i -lt $all.Length; $i++) { $names[$i] = $all[$i].FullName }
    [Array]::Sort($names, $all, [StringComparer]::OrdinalIgnoreCase)   # (Sort-Object takes seconds on a big archive)
    return ,$all
}
# True if a file that isn't found may still be there: it is under a folder that can't be
# read (no permission, disk error), so its absence proves nothing.
function Out-Of-Reach([string]$rel) {
    $f = DPath $rel
    foreach ($d in $script:BAD_DIRS) { if ($f.StartsWith("$d\", [StringComparison]::OrdinalIgnoreCase)) { return $true } }
    return $false
}

function New-List { return ,(New-Object Collections.Generic.List[string]) }

# Compare parbit\ with .parbit\ (same lists as parbit.sh's scan). The hashtables ignore
# case, like the drive: a file whose name changed only in case is still the same.
function Scan {
    foreach ($v in 'NEW', 'MOD', 'DEL', 'DROP', 'HELD', 'MOV_FROM', 'MOV_TO', 'STALE_R', 'BADNAME') { Set-Variable -Scope Script -Name $v -Value (New-List) }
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
        elseif ($st -ne $m.State -and -not (Same-Time $m.State $st)) { $script:MOD.Add($rel) }
        else { $script:UNCH++; if ($m.R -ne [string]$CFG.REDUNDANCY) { $script:STALE_R.Add($rel) } }
    }
    foreach ($rel in (List-Protected)) {
        if ($seen.ContainsKey($rel)) { continue }
        if (Exists (DPath $rel)) { $script:DROP.Add($rel) }
        elseif (Out-Of-Reach $rel) { $script:HELD.Add($rel) }
        else { $script:DEL.Add($rel) }
    }

    # moves: pair vanished and new files by what they have in common, only when unambiguous.
    # First with the same name (it tells apart equal files in a renamed folder), then under
    # any name, then with a time that only looks different (time zone, other system).
    foreach ($pass in 'same name', 'any name', 'any zone') {
        if (-not ($script:DEL.Count -and $script:NEW.Count)) { return }
        $delkey = @{}; $delst = @{}; $dcount = @{}; $ncount = @{}; $gone = @{}; $came = @{}; $keys = @{}
        foreach ($rel in $script:DEL) {
            $m = Meta-Get (SPath $rel); if (-not $m) { continue }
            $k = Move-Key $pass $m.State $rel; if (-not $k) { continue }
            $delkey[$k] = $rel; $delst[$rel] = $m.State; $dcount[$k] = 1 + [int]$dcount[$k]
        }
        foreach ($rel in $script:NEW) { $k = Move-Key $pass $newst[$rel] $rel; $keys[$rel] = $k; if ($k) { $ncount[$k] = 1 + [int]$ncount[$k] } }
        foreach ($rel in $script:NEW) {
            $k = $keys[$rel]
            if (-not ($k -and $delkey.ContainsKey($k) -and $dcount[$k] -eq 1 -and $ncount[$k] -eq 1)) { continue }
            $from = $delkey[$k]; if ($pass -eq 'any zone' -and -not (Clock-Shift $delst[$from] $newst[$rel])) { continue }
            $script:MOV_FROM.Add($from); $script:MOV_TO.Add($rel); $gone[$from] = 1; $came[$rel] = 1
        }
        $keep = New-List; foreach ($rel in $script:NEW) { if (-not $came.ContainsKey($rel)) { $keep.Add($rel) } }; $script:NEW = $keep
        $keep = New-List; foreach ($rel in $script:DEL) { if (-not $gone.ContainsKey($rel)) { $keep.Add($rel) } }; $script:DEL = $keep
    }
}
function Move-Key([string]$pass, [string]$st, [string]$rel) {
    if ($pass -eq 'same name') { return "$st/" + $rel.Substring($rel.LastIndexOf('/') + 1) }
    if ($pass -eq 'any name') { return $st }
    if ($st -match '^(\d+) (\d+)\.') { return "$($Matches[1]) $([math]::Floor(([long]$Matches[2] % 900) / 2))" }   # the even second within a quarter of an hour
    return ''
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
        Warn "${YEL}$(Plural $script:BADNAME.Count 'file') not protected: the name contains a line break${RST} (rename to protect):"
        Print-List ${YEL} '!' $lim $script:BADNAME
    }
}

function Print-Held([int]$lim) {
    if ($script:HELD.Count) {
        Warn "${RED}$(Plural $script:HELD.Count 'protected file') out of reach${RST}: the folder can't be read (permissions or disk error), and the parity is kept:"
        Print-List ${RED} '!' $lim $script:HELD
    }
}

function Pending-Count { return $script:NEW.Count + $script:MOD.Count + $script:DEL.Count + $script:DROP.Count + $script:MOV_TO.Count }

function Print-Plan {
    $lim = 10; if ($VERBOSE) { $lim = 0 }
    Print-BadNames $lim
    Print-Held $lim
    if ((Pending-Count) -eq 0) {
        if (-not $script:HELD.Count) { Say "${GRN}Everything is up to date${RST} ($($script:UNCH) files protected)." }
        if ($script:STALE_R.Count) { Say "${YEL}$($script:STALE_R.Count) files use a different redundancy than $($CFG.REDUNDANCY)%${RST} — 'update --rebuild' to redo them." }
        return
    }
    if ($script:NEW.Count)  { Say "${BOLD}$($script:NEW.Count) new${RST} $(Noun $script:NEW.Count 'file') to protect:"; Print-List ${GRN} '+' $lim $script:NEW }
    if ($script:MOD.Count)  { Say "${BOLD}$($script:MOD.Count) modified${RST} $(Noun $script:MOD.Count 'file') to refresh:"; Print-List ${YEL} '~' $lim $script:MOD }
    if ($script:DEL.Count)  { Say "${BOLD}$($script:DEL.Count) deleted${RST} $(Noun $script:DEL.Count 'file'), parity to remove:"; Print-List ${RED} '-' $lim $script:DEL }
    if ($script:DROP.Count) { Say "${BOLD}$($script:DROP.Count) no longer protected${RST} (now ignored, empty or a link), parity to remove:"; Print-List ${RED} '-' $lim $script:DROP }
    if ($script:MOV_TO.Count) {
        $mv = @(); for ($j = 0; $j -lt $script:MOV_TO.Count; $j++) { $mv += "$($script:MOV_FROM[$j])  →  $($script:MOV_TO[$j])" }
        Say "${BOLD}$($script:MOV_TO.Count) moved/renamed${RST} $(Noun $script:MOV_TO.Count 'file'), parity follows them (nothing to recompute):"
        Print-List ${CYN} '→' $lim $mv
    }
}

# ---------------------------------------------------------------- update

function Cmd-Update([bool]$rebuild = $false) {
    $t0 = Get-Date; $errors = 0; $added = 0; $refreshed = 0; $removed = 0; $skipDel = $false
    Scan

    if ($DRY_RUN) {
        Say "${CYN}Dry run — nothing will be changed.${RST}"; Print-Plan
        if ($rebuild -and $script:STALE_R.Count) { Say "$(Plural $script:STALE_R.Count 'file') would be rebuilt at $($CFG.REDUNDANCY)%." }
        return 0
    }
    if ($script:BADNAME.Count -and -not $IN_MENU) { Print-BadNames 10 }
    if (-not $IN_MENU) { Print-Held 10 }
    if ($IN_MENU) {
        Print-Plan
        $extra = 0; if ($rebuild) { $extra = $script:STALE_R.Count }
        if ((Pending-Count) + $extra -eq 0) { return 0 }
        if (-not (Ask 'Proceed?' 'y')) { Say 'Cancelled.'; return 0 }
    }

    [void][IO.Directory]::CreateDirectory($STORE)

    # moved/renamed files: move their parity folder, remember the name inside the set
    $moved = 0; $shifted = @{}   # shifted: moved, and with another time
    for ($j = 0; $j -lt $script:MOV_TO.Count; $j++) {
        $from = $script:MOV_FROM[$j]; $to = $script:MOV_TO[$j]; $dst = SPath $to
        if (Exists $dst) { $script:NEW.Add($to); $script:DEL.Add($from); continue }
        $m = Meta-Get (SPath $from)
        $name = $m.Name; if (-not $name -and -not $m.Alias) { $name = $from }
        try {
            # the name goes in first: if the run stops here, both the old and the new place make sense
            Meta-Write (SPath $from) $m.State $m.R $m.Alias $name
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dst))
            Retry { [IO.Directory]::Move((SPath $from), $dst) }
        } catch {
            Warn "${RED}! ERROR${RST} moving the parity of ${from}: $(Reason $_)"; Log "ERROR moving parity: $from -> $to"
            $errors++; continue
        }
        Say "${CYN}→${RST} moved: $from → $to"; Log "moved: $from -> $to"
        $moved++; if ((File-State (DPath $to)) -ne $m.State) { $shifted[$to] = 1 }
    }

    # 0) same size but new timestamp: check the content before rebuilding
    $edited = New-List; $suspect = New-List; $restamped = 0; $n = 0
    foreach ($rel in (@($script:MOD) + @($shifted.Keys))) {
        $n++
        $st = File-State (DPath $rel); if (-not $st) { continue }
        $old = (Meta-Get (SPath $rel)).State
        if ($st.Split(' ')[0] -eq $old.Split(' ')[0]) {
            Progress $n ($script:MOD.Count + $shifted.Count) "checking $rel"
            $rc = Par2-Check $rel
            if ($rc -eq 0) {
                Meta-Restamp (SPath $rel) $st
                Say "${DIM}= timestamp changed, content intact: $rel${RST}"; Log "restamped: $rel"
                $restamped++; continue
            }
            if ($rc -eq 9) {
                Warn "${RED}! not checked, $($script:CHECK_OUT)${RST} (parity kept): $rel"
                Log "ERROR not checked, $($script:CHECK_OUT), parity kept: $rel"; $errors++; continue
            }
            if ($script:UNREADABLE) {
                Warn "${RED}✘ DAMAGED${RST} (unreadable sectors, parity kept): $rel"
                Log "damaged, unreadable sectors, parity kept: $rel"
                $suspect.Add($rel); continue
            }
            # (a "moved" file with nothing in common is another file, after all)
            if (($rc -eq 1 -or $rc -eq 2) -and (Clock-Shift $old $st) -and -not ($rc -eq 2 -and $shifted.ContainsKey($rel))) {
                Warn "${RED}✘ DAMAGED${RST} (its time only moved as by a time zone or another file system, parity kept): $rel"
                Log "damaged after a time-zone or file-system change, parity kept: $rel"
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
            if ($rc -gt 2) {
                Warn "${RED}! could not be checked${RST} (not rebuilt; try 'repair'): $rel"; Par2-Errors $script:CHECK_OUT
                Log "ERROR checking before a rebuild ($rc): $rel"; $errors++; continue
            }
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
        $total = $script:UNCH + $script:MOD.Count + $script:DEL.Count + $script:DROP.Count + $script:HELD.Count + $moved
        $pct = [int][math]::Floor($script:DEL.Count * 100 / $total)
        if ($pct -eq 100 -or ($total -ge 5 -and $pct -ge $CFG.DELETE_GUARD)) {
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
        $d = [IO.Path]::GetDirectoryName($f); if (-not [IO.File]::Exists((Join-Path $d $META))) { Remove-Tree $d }
    }
    foreach ($d in @([IO.Directory]::EnumerateDirectories($STORE, '*', 'AllDirectories') | Sort-Object { $_.Length } -Descending)) {
        if (@([IO.Directory]::GetFileSystemEntries($d)).Count -eq 0) { try { [IO.Directory]::Delete($d) } catch {} }
    }

    # 2) create parity for new / modified (/ rebuilt) files
    $i = 0
    foreach ($rel in $todo) {
        $i++; Progress $i $todo.Count $rel
        if (-not [IO.File]::Exists((DPath $rel))) { continue }
        $had = [IO.File]::Exists((Join-Path (SPath $rel) $META))
        if (Make-Parity $rel) {
            if ($had) { Say "${YEL}~${RST} refreshed: $rel"; Log "refreshed: $rel"; $refreshed++ }
            else      { Say "${GRN}+${RST} protected: $rel"; Log "protected: $rel"; $added++ }
        } else {
            Warn "${RED}! ERROR${RST} on ${rel}:"; Par2-Errors $script:CHECK_OUT
            Log "ERROR creating parity: $rel"
            $errors++
        }
    }
    Clear-Progress
    Remove-Tree $TMP; Drop-Scratch

    $summary = "$added new, $refreshed refreshed, $removed removed, $errors errors"
    if ($moved) { $summary += ", $moved moved" }
    if ($restamped) { $summary += ", $restamped re-dated" }
    if ($suspect.Count) { $summary += ", $($suspect.Count) damaged" }
    if ($script:HELD.Count) { $summary += ", $($script:HELD.Count) out of reach" }
    Say "${BOLD}Update:${RST} $summary ($([int]((Get-Date) - $t0).TotalSeconds)s)."
    if ($suspect.Count) {
        Warn "${YEL}Run 'repair' to fix the damaged $(Noun $suspect.Count 'file') listed above.${RST}"
        Notify 'problem' "parbit: $(Plural $suspect.Count 'damaged file')" ("Found during update, repairable with 'parbit.bat repair':`n" + (Short-List $suspect))
    }
    State-Set 'last_update' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    State-Set 'last_update_result' $summary
    if (-not (State-Get 'first_update')) { State-Set 'first_update' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
    if (Verify-Overdue) { Say "${YEL}Reminder:${RST} no full verify for $($script:VERIFY_DAYS) days. Run 'verify' (or 'repair')." }
    if ($script:HELD.Count) {
        Log "out of reach (folder can't be read), parity kept: $(Plural $script:HELD.Count 'file')"
        Notify 'problem' "parbit: $(Plural $script:HELD.Count 'file') out of reach" ("The folder can't be read (permissions or disk error); parity was kept.`n" + (Short-List $script:HELD))
    }
    if ($errors) { Notify 'problem' 'parbit: update errors' "$(Plural $errors 'file') could not be protected, see $LOG" }
    if ($errors + $script:HELD.Count) { return 2 }
    if ($suspect.Count) { return 1 }
    if ($added + $refreshed + $removed + $moved) { Notify 'info' 'parbit: update done' $summary }
    return 0
}

# ---------------------------------------------------------------- verify / repair

# What the last check saw, for the repair that may follow (also later, after a question)
$CHECKED = @{}; $BAD_SECTORS = @{}   # rel -> state; rel -> $true if parts of it can't be read
$AUTO = $false                       # $true in scheduled runs

# Write the repaired copy over the file, in place: same ACLs, attributes and hard links
# (and a drive replaces a bad sector when it is written). The file is not emptied first,
# and REPAIRING says which one is being written and its time: if the power goes or the
# drive is unplugged half way, what is left still counts as damaged, not as edited, and
# "repair" can finish the job. Throws on failure.
function Write-Back([string]$rel, [string]$fixed) {
    $f = DPath $rel; $fi = New-Object IO.FileInfo $f
    $mtime = $fi.LastWriteTimeUtc; $secs = (File-State $f).Split(' ')[1]
    $ro = $fi.IsReadOnly; $mode = ''; if ($ro) { $mode = '444' }   # as parbit.sh writes it
    $mark = New-Object IO.FileStream($REPAIRING, [IO.FileMode]::Create, [IO.FileAccess]::Write)
    try { $b = $UTF8.GetBytes("$rel`0$secs`0$mode`0"); $mark.Write($b, 0, $b.Length); $mark.Flush($true) } finally { $mark.Dispose() }
    try {
        if ($ro) { $fi.IsReadOnly = $false }
        $in = [IO.File]::OpenRead($fixed)
        try {
            $out = New-Object IO.FileStream($f, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try { $in.CopyTo($out); $out.SetLength($in.Length); $out.Flush($true) } finally { $out.Dispose() }
        } finally { $in.Dispose() }
        if (-not (Same-Content $fixed $f)) { throw 'what was written does not read back the same' }
    } finally {
        try { [IO.File]::SetLastWriteTimeUtc($f, $mtime) } catch {}   # also needs the file to be writable
        if ($ro) { try { $fi.Refresh(); $fi.IsReadOnly = $true } catch {} }
        [IO.File]::Delete($REPAIRING)
    }
}
function Same-Content([string]$one, [string]$two) {
    $h = @(); foreach ($p in $one, $two) { $s = [IO.File]::OpenRead($p); try { $h += [BitConverter]::ToString($md5.ComputeHash($s)) } finally { $s.Dispose() } }
    return ($h[0] -eq $h[1])
}
function Recover-Repair { # after a run that stopped while writing: give the file its old time back (and read-only)
    if (-not [IO.File]::Exists($REPAIRING)) { return }
    $parts = $UTF8.GetString([IO.File]::ReadAllBytes($REPAIRING)).Split([char]0)
    $f = $null; if ($parts.Count -ge 2 -and $parts[0] -and $parts[1] -match '^(\d+)\.(\d{9})$') {
        $f = DPath $parts[0]; $ticks = $EPOCH + [long]$Matches[1] * 10000000 + [long][math]::Floor([long]$Matches[2] / 100)
    }
    # ours is a file of the same size, last written not long after the marker (1 MB/s at worst):
    # otherwise it was edited or replaced since then, and it must stay as it is
    if ($f -and [IO.File]::Exists($f)) {
        $fi = New-Object IO.FileInfo $f; $m = Meta-Get (SPath $parts[0])
        $limit = [IO.File]::GetLastWriteTimeUtc($REPAIRING).AddSeconds(60 + $fi.Length / 1000000)
        if ($m -and $m.State.Split(' ')[0] -eq [string]$fi.Length -and $fi.LastWriteTimeUtc -le $limit) {
            try { [IO.File]::SetLastWriteTimeUtc($f, (New-Object DateTime $ticks, ([DateTimeKind]::Utc))) } catch { return }   # try again next time
            if ($parts.Count -ge 3 -and $parts[2] -match '^[0-7]*[0145][0-7][0-7]$') { try { $fi.IsReadOnly = $true } catch {} }   # no "w" for the owner
            Warn "${YEL}The repair of $($parts[0]) was interrupted:${RST} run 'repair' to finish it."
            Log "interrupted repair: $($parts[0])"
        }
    }
    [IO.File]::Delete($REPAIRING)
}

# par2 writes a repaired file as a brand-new file. So par2 repairs a scratch link or copy
# (a salvaged copy, for a file with bad sectors), and Write-Back does the rest.
# Returns 0 repaired, 1 failed, 2 not done and still repairable; why in REPAIR_OUT.
$REPAIR_OUT = ''
function Repair-One([string]$rel) {
    $f = DPath $rel; $d = SPath $rel; $script:REPAIR_OUT = ''
    $q = Join-Path $QUAR ((Get-Date -Format 'yyyyMMdd-HHmmss') + '\' + ($rel -replace '/', '\'))
    [void](Set-Name $rel); $bad = $BAD_SECTORS.ContainsKey($rel)
    $fixed = Join-Path $ALIAS_DIR ($script:SET_NAME -replace '/', '\')
    try {
        try { $linked = $false; if ($bad) { Salvage-Copy $f $script:SET_NAME } else { $linked = Make-Alias $f $script:SET_NAME } }
        catch { $script:REPAIR_OUT = "could not make a scratch copy: $(Reason $_)"; Log "repair not done (scratch copy): $rel"; return 2 }

        $rc = Par2-In $d @('repair', '-q', '-B', $ALIAS_DIR, $PAR)
        if ($rc -ne 0 -or -not [IO.File]::Exists($fixed)) { $script:REPAIR_OUT = $script:P2_OUT; Log "repair failed: $rel"; return 1 }
        # par2 keeps the damaged copy as "name.1": no such file = it changed nothing
        if ([IO.File]::Exists("$fixed.1") -or -not $linked) {
            # the file may be in use: never write old content over something newer than the check
            if ((File-State $f) -ne $CHECKED[$rel]) {
                $script:REPAIR_OUT = "the file was modified in the meantime: run 'update'"; Log "repair not done (modified in the meantime): $rel"; return 2
            }
            # nobody is watching a scheduled run, and what looks like damage may be an edit by a program
            # that keeps the file's time: always keep what is replaced
            if ($CFG.KEEP_DAMAGED -eq 'yes' -or $AUTO) {
                try {
                    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($q))
                    if ($bad) { [IO.File]::Copy("$fixed.1", "$q.damaged", $true) } else { [IO.File]::Copy($f, "$q.damaged", $true) }
                } catch {
                    $script:REPAIR_OUT = "could not keep a copy of the damaged file in ${QUAR}: $(Reason $_)"
                    Log "repair not done (no copy of the damaged file): $rel"; return 2
                }
            }
            try { Write-Back $rel $fixed }
            catch {
                # e.g. in use by a program: keep the repaired copy, the parity is still there too
                $script:REPAIR_OUT = "could not write the repaired file over ${f}: $(Reason $_)"; Log "repair failed (write): $rel"
                try {
                    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($q)); [IO.File]::Copy($fixed, "$q.repaired", $true)
                    $script:REPAIR_OUT += "`nrepaired copy saved as $q.repaired"
                } catch {}
                return 1
            }
        }
        Meta-Restamp $d (File-State $f)
        Log "repaired: $rel"
        return 0
    } catch { $script:REPAIR_OUT = Reason $_; Log "repair failed: $rel ($(Reason $_))"; return 1 }
    finally { try { Drop-Scratch } catch {} }
}

# With JOBS > 1, verify in parallel the files par2 can check where they are. Only what
# comes out intact (0) counts: any other file is checked again on its own.
$PRE_RC = @{}; $PRE_BLOCKS = @{}
function Precheck($rels) {
    $script:PRE_RC = @{}; $script:PRE_BLOCKS = @{}
    if ($CFG.JOBS -le 1) { return }
    $list = New-Object Collections.Generic.Queue[string]
    foreach ($rel in $rels) {
        if (-not [IO.File]::Exists((DPath $rel))) { continue }
        $m = Meta-Get (SPath $rel); if (-not $m -or $m.Alias -or ($m.Name -and $m.Name -ne $rel)) { continue }
        $list.Enqueue($rel)
    }
    $total = $list.Count; if ($total -le 1) { return }
    $running = @{}; $done = 0
    while ($list.Count -or $running.Count) {
        while ($list.Count -and $running.Count -lt $CFG.JOBS) {
            $rel = $list.Dequeue()
            $running[$rel] = New-Par2 (SPath $rel) @('verify', '-B', $DATA, $PAR)
        }
        foreach ($rel in @($running.Keys)) {
            $j = $running[$rel]
            if ($j.P.HasExited) {
                $j.P.WaitForExit(); $script:PRE_RC[$rel] = $j.P.ExitCode; $script:PRE_BLOCKS[$rel] = Count-Blocks $j.Out.Result
                $running.Remove($rel)
                $done++; Progress $done $total $rel
            }
        }
        Start-Sleep -Milliseconds 20
    }
    Clear-Progress
}

# command-line paths -> prefixes relative to parbit\
$FILTERS = @(); $FILTER_USED = @{}
function Set-Filters($paths) {
    $script:FILTERS = @(); $script:FILTER_USED = @{}
    foreach ($a in $paths) {
        $a = $a.Trim('"')   # left by "folder with spaces\"
        $abs = [IO.Path]::GetFullPath($a).TrimEnd('\')
        if ($abs -eq $DATA) { $script:FILTERS = @(); return }
        if ($abs.StartsWith("$DATA\", [StringComparison]::OrdinalIgnoreCase)) { $script:FILTERS += ($abs.Substring($DATA.Length + 1) -replace '\\', '/') }
        else { $a = ($a -replace '\\', '/') -replace '^\./', '' -replace '^parbit/', ''; $script:FILTERS += $a.TrimEnd('/') }
    }
}
function Test-Filter([string]$rel) {
    if (-not $script:FILTERS.Count) { return $true }
    $found = $false
    foreach ($p in $script:FILTERS) {
        if ($rel -eq $p -or $rel.StartsWith("$p/", [StringComparison]::OrdinalIgnoreCase)) { $script:FILTER_USED[$p] = 1; $found = $true }
    }
    return $found
}

# Repair one damaged file, or redo its damaged parity, and say how it went ($t: the lists of Cmd-Verify)
function Do-Repair([string]$rel, $t) {
    switch (Repair-One $rel) {
        0 { Warn "${GRN}✓ REPAIRED:${RST} $rel"; $t.repaired.Add($rel) }
        2 { Warn "${YEL}✘ DAMAGED, not repaired now:${RST} $rel"; $t.damaged.Add($rel) }
        default { Warn "${RED}✘ repair FAILED:${RST} $rel"; $t.lost.Add($rel) }
    }
    if ($script:REPAIR_OUT) { Par2-Errors $script:REPAIR_OUT }
}
function Do-Parity([string]$rel, $t) {
    if ((File-State (DPath $rel)) -ne $CHECKED[$rel]) {
        Warn "${YEL}! parity not redone, the file was modified in the meantime (run update):${RST} $rel"; $t.badParity.Add($rel)
    } elseif (Make-Parity $rel) {
        Warn "${GRN}✓ PARITY REBUILT:${RST} $rel"; Log "parity rebuilt: $rel"; $t.redone.Add($rel)
    } else {
        Warn "${RED}! ERROR${RST} rebuilding the parity of ${rel}:"; Par2-Errors $script:CHECK_OUT; Log "ERROR creating parity: $rel"; $t.badParity.Add($rel)
    }
}
function Not-Checked([string]$rel, [string]$why, $t) {
    Warn "${RED}! NOT CHECKED, ${why}:${RST} $rel"; Log "not checked, ${why}: $rel"; $t.unchecked.Add($rel)
}

function Verify-File([string]$rel, [bool]$fix, $t) {
    $d = SPath $rel; $f = DPath $rel
    $st = File-State $f
    if (-not $st) {
        if (Out-Of-Reach $rel) { Not-Checked $rel "its folder can't be read" $t }
        else { Say "${DIM}? deleted or moved (run update): $rel${RST}"; $t.missing++ }
        return
    }
    $CHECKED[$rel] = $st; $old = (Meta-Get $d).State; $size = $st.Split(' ')[0]
    if ($size -ne $old.Split(' ')[0]) { Say "${DIM}~ modified since protected (run update): $rel${RST}"; $t.stale++; return }
    $script:UNREADABLE = $false
    if ($script:PRE_RC.ContainsKey($rel) -and $script:PRE_RC[$rel] -eq 0) { $rc = 0; $script:CHECK_BLOCKS = $script:PRE_BLOCKS[$rel] }
    else { $rc = Par2-Check $rel }
    if ($rc -ne 0 -and (File-State $f) -ne $st) { Say "${DIM}~ modified during the check (run update): $rel${RST}"; $t.stale++; return }
    $why = ''; if ($script:UNREADABLE) { $BAD_SECTORS[$rel] = $true; $why = " (parts of it can't be read: the drive may be failing)" }

    if ($rc -ne 9 -and -not (Same-Time $old $st)) {
        # same size, new timestamp: time-zone shift, "touch", or a same-size edit
        if ($rc -eq 0) {
            Meta-Restamp $d $st; Log "restamped: $rel"
            Say "${DIM}= timestamp changed, content intact: $rel${RST}"
        } elseif (-not $script:UNREADABLE -and -not (Clock-Shift $old $st)) {
            Say "${DIM}~ modified since protected (run update): $rel${RST}"; $t.stale++; return
        }   # else only its time moved, and it is damaged: real damage, handled below
    }
    $t.bytes += [long]$size

    switch ($rc) {
        0 {
            $t.ok++
            if (Parity-Damaged $d $script:CHECK_BLOCKS) {
                Warn "${YEL}✘ PARITY DAMAGED (the file is intact):${RST} $rel"; Log "parity damaged, file intact: $rel"
                if ($fix) { Do-Parity $rel $t } else { $t.badParity.Add($rel) }
            }
        }
        1 {
            if ($fix) {
                if ($why) { Warn "${YEL}✘ DAMAGED${RST}${why}: $rel" }
                Do-Repair $rel $t
            } else { Warn "${YEL}✘ DAMAGED (repairable):${RST} $rel$why"; Log "damaged (repairable): $rel$why"; $t.damaged.Add($rel) }
        }
        2 { Warn "${RED}✘ DAMAGED (NOT repairable, too much damage):${RST} $rel$why"; Log "damaged, NOT repairable: $rel$why"; $t.lost.Add($rel) }
        9 { Not-Checked $rel $script:CHECK_OUT $t }
        default {
            $readable = $true; foreach ($x in [IO.Directory]::GetFiles($d, 'data*.par2')) { if (Read-Trouble $x) { $readable = $false } }
            if ($rc -eq 4 -and $readable) {
                # par2 found nothing to work with (e.g. the power went while it was being written):
                # the file can't be checked, and only new parity can protect it from now on
                Warn "${YEL}✘ PARITY UNUSABLE (the file can't be checked: open it to see if it is fine):${RST} $rel"
                Log "parity unusable, file not checked: $rel"
                if ($fix) { Do-Parity $rel $t } else { $t.badParity.Add($rel) }
            } else {
                Warn "${RED}! par2 error ($rc)${RST} on ${rel}:"; Par2-Errors $script:CHECK_OUT; Log "par2 error ($rc): $rel"; $t.lost.Add($rel)
            }
        }
    }
}

function Cmd-Verify([bool]$fix, $paths) {
    $t = @{ ok = 0; stale = 0; missing = 0; bytes = [long]0; repaired = (New-List); damaged = (New-List); lost = (New-List)
            redone = (New-List); badParity = (New-List); unchecked = (New-List) }
    $t0 = Get-Date; $i = 0; $CHECKED.Clear(); $BAD_SECTORS.Clear()
    if (-not [IO.Directory]::Exists($STORE)) { Say "No parity yet: run 'update' first."; return 0 }
    Set-Filters $paths
    # call the files as they are called now, if only the case has changed (this also finds the folders that can't be read)
    $now = @{}; foreach ($fi in (Get-DataFiles)) { $rel = $fi.FullName.Substring($DATA.Length + 1) -replace '\\', '/'; $now[$rel] = $rel }
    $targets = New-List
    foreach ($rel in (List-Protected)) { if ($now.ContainsKey($rel)) { $rel = $now[$rel] }; if (Test-Filter $rel) { $targets.Add($rel) } }
    foreach ($p in $script:FILTERS) { if (-not $script:FILTER_USED.ContainsKey($p)) { Warn "${YEL}No protected file matches:${RST} $p" } }
    if (-not $targets.Count) {
        if ($script:FILTERS.Count) { return 3 }
        Say 'No protected files.'; return 0
    }
    Precheck $targets

    foreach ($rel in $targets) {
        $i++; Progress $i $targets.Count $rel
        try { Verify-File $rel $fix $t } catch { Not-Checked $rel (Reason $_) $t }   # one file must not stop the others
    }
    Clear-Progress
    $elapsed = [int]((Get-Date) - $t0).TotalSeconds   # before the question below, which waits for an answer

    # verify found damage in a terminal: offer to repair right away
    if (-not $fix -and ($t.damaged.Count + $t.badParity.Count) -and $IS_TTY -and -not $ASSUME_YES -and
        (Ask "$(Plural ($t.damaged.Count + $t.badParity.Count) 'damaged file') can be repaired. Repair now?" 'y')) {
        $again = $t.damaged; $t.damaged = New-List; foreach ($rel in $again) { Do-Repair $rel $t }
        $again = $t.badParity; $t.badParity = New-List; foreach ($rel in $again) { Do-Parity $rel $t }
    }

    $summary = "$($t.ok) intact, $($t.repaired.Count) repaired, $($t.damaged.Count) damaged, $($t.lost.Count) unrecoverable"; $extra = ''
    if ($t.redone.Count) { $extra += ", $($t.redone.Count) with parity rebuilt" }
    if ($t.badParity.Count) { $extra += ", $($t.badParity.Count) with damaged parity" }
    if ($t.unchecked.Count) { $extra += ", $($t.unchecked.Count) not checked" }
    $summary += $extra
    Say ''
    Say ("${BOLD}Checked${RST} $(Plural $targets.Count 'file') ($(Human $t.bytes)) in ${elapsed}s: " +
         "${GRN}$($t.ok) intact${RST}, ${GRN}$($t.repaired.Count) repaired${RST}, ${YEL}$($t.damaged.Count) damaged${RST}, ${RED}$($t.lost.Count) unrecoverable${RST}${YEL}$extra${RST}")
    if (-not $script:FILTERS.Count) {
        Scan
        if ($t.stale + $t.missing + $script:NEW.Count) { Say "${DIM}Out of date: $($t.stale) modified, $($t.missing) deleted/moved, $($script:NEW.Count) unprotected → run 'update'${RST}" }
        # if every file was missing or edited, nothing was verified
        if ($t.stale + $t.missing + $t.unchecked.Count -lt $targets.Count) {
            State-Set 'last_verify' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); State-Set 'last_verify_result' $summary
        }
    }
    Log "verify: $summary"

    $extra = ''; if ($AUTO) { $extra = "`nThe versions they replaced are in .parbit-quarantine\" }
    $bad = New-List; foreach ($rel in $t.damaged) { $bad.Add($rel) }; foreach ($rel in $t.badParity) { $bad.Add($rel) }
    if ($t.repaired.Count)  { Notify 'problem' "parbit: $(Plural $t.repaired.Count 'file') repaired" ((Short-List $t.repaired) + $extra) }
    if ($t.redone.Count)    { Notify 'problem' 'parbit: parity rebuilt' (Short-List $t.redone) }
    if ($bad.Count)         { Notify 'problem' "parbit: $(Plural $bad.Count 'damaged file')" ("Repairable with 'parbit.bat repair':`n" + (Short-List $bad)) }
    if ($t.lost.Count)      { Notify 'problem' "parbit: $(Plural $t.lost.Count 'UNRECOVERABLE file')" (Short-List $t.lost) }
    if ($t.unchecked.Count) { Notify 'problem' "parbit: $(Plural $t.unchecked.Count 'file') not checked" ("In use, no permission, disk error or no space (see 'parbit.bat log'):`n" + (Short-List $t.unchecked)) }
    if ($t.repaired.Count + $t.redone.Count + $bad.Count + $t.lost.Count + $t.unchecked.Count -eq 0) { Notify 'info' 'parbit: all files intact' "$(Plural $t.ok 'file') checked" }

    if ($t.lost.Count + $t.unchecked.Count) { return 2 }
    if ($bad.Count) { return 1 }
    return 0
}

# ---------------------------------------------------------------- status

function Fmt-Time($t) { if ($t) { return ([datetime]$t).ToString('yyyy-MM-dd HH:mm') }; return '—' }

function Task-State {
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { return 'not available' }
    $t = Get-ScheduledTask -TaskName $TASK -ErrorAction SilentlyContinue
    if (-not $t) { return 'off' }
    $desc = $t.Description -replace '^parbit: ', '' -replace ' check.*$', ''
    if ($t.State -eq 'Disabled') { return "$desc (disabled)" }
    return $desc
}

function Cmd-Status {
    Scan
    $prot = $script:UNCH + $script:MOD.Count + $script:MOV_TO.Count + $script:HELD.Count
    $pbytes = Dir-Bytes $STORE; $qbytes = Dir-Bytes $QUAR
    Say "${BOLD}parbit $VERSION${RST}  ${DIM}$SCRIPT_DIR${RST}"
    Say ''
    Say "  Protected files   $prot  ($(Human $script:DATA_BYTES) of data)"
    if ($script:DATA_BYTES -gt 0) { Say "  Parity size       $(Human $pbytes)  ($([int][math]::Floor($pbytes * 100 / $script:DATA_BYTES))% of data)" }
    else { Say "  Parity size       $(Human $pbytes)" }
    Say "  Pending           $($script:NEW.Count) new, $($script:MOD.Count) modified, $($script:DEL.Count) deleted, $($script:MOV_TO.Count) moved, $($script:DROP.Count) to drop"
    if ($script:HELD.Count) { Say "  ${RED}Out of reach      $($script:HELD.Count) files: their folder can't be read${RST}" }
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
    if (-not [IO.Directory]::Exists($STORE)) { Say 'Nothing to reset.'; return 0 }
    $n = @([IO.Directory]::EnumerateFiles($STORE, $META, 'AllDirectories')).Count
    Warn "This deletes the parity of $(Plural $n 'file') ($(Human (Dir-Bytes $STORE))). Your data is not touched."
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
    $script:AUTO = $true
    $rc1 = Cmd-Update
    $rc2 = Cmd-Verify ($CFG.AUTO_REPAIR -eq 'yes') @()
    if ($rc1 -eq 1) { $rc1 = 0 }   # damage seen by update: the full check has just seen it too, and tells how it ended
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
    if ($key -eq 'REDUNDANCY') { $script:SAVED_REDUNDANCY = $CFG[$key] }
    Save-Config
    Log "config: $key=$v"; Say "$key = $v"
    if ($key -eq 'REDUNDANCY') {
        Say "Existing parity keeps its old redundancy; new and edited files use $v%."
        if (Ask "Rebuild all existing parity at $v% now?" 'n') {
            if (-not $script:LOCK_STREAM) { return (With-Lock 'update' { Cmd-Update $true }) }
            $m = $script:IN_MENU; $script:IN_MENU = $false; [void](Cmd-Update $true); $script:IN_MENU = $m
        }
    }
    return 0
}

function Cmd-Ignore {
    if (-not [IO.File]::Exists($IGNORE_FILE)) {
        $t = "# parbit ignore list — one pattern per line, relative to parbit/ (use / between folders)`n" +
             "#   *.tmp          files with this name at any depth`n" +
             "#   cache          a file or folder called `"cache`" at any depth`n" +
             "#   videos/*.mkv   a path pattern`n" +
             "# Patterns are case-sensitive. Ignored files that already have parity lose it at the next update.`n"
        [IO.File]::WriteAllText($IGNORE_FILE, $t, $UTF8)
    }
    if ($IS_TTY) {
        $ed = if ($env:VISUAL) { $env:VISUAL } elseif ($env:EDITOR) { $env:EDITOR } else { 'notepad.exe' }
        $opts = @()   # it may have options: "code --wait"
        if (-not (Get-Command $ed -ErrorAction SilentlyContinue) -and $ed -match '^("[^"]+"|\S+)\s+(.+)$') { $ed = $Matches[1].Trim('"'); $opts = @($Matches[2]) }
        try { Start-Process -FilePath $ed -ArgumentList ($opts + (Quote-Arg $IGNORE_FILE)) -Wait }
        catch { Warn "could not start ${ed}: $(Reason $_)"; Warn "To edit the list: $IGNORE_FILE" }
        Scan
        Say "Ignored files now: $($script:IGNORED).  Pending: $($script:NEW.Count) new, $($script:MOD.Count) modified, $($script:DEL.Count + $script:DROP.Count) to drop."
    } else {
        Say ([IO.File]::ReadAllText($IGNORE_FILE, $UTF8))
    }
    return 0
}

function Cmd-Log([string]$lines = '40') {
    if (-not ([IO.File]::Exists($LOG) -or [IO.File]::Exists("$LOG.1"))) { Say 'Log is empty.'; return 0 }
    if ($lines -notmatch '^\d+$') { Die 'log: lines must be a number' }
    $all = @(); foreach ($p in "$LOG.1", $LOG) { if ([IO.File]::Exists($p)) { $all += [IO.File]::ReadAllLines($p, $UTF8) } }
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
    $prot = $script:UNCH + $script:MOD.Count + $script:MOV_TO.Count + $script:HELD.Count
    Clear-Screen
    Say "${BOLD}${CYN}parbit${RST} $VERSION  ${DIM}$SCRIPT_DIR${RST}"
    Say "  ${BOLD}$prot${RST} files protected ($(Human $script:DATA_BYTES)), redundancy $($CFG.REDUNDANCY)%"
    if (Pending-Count) { Say "  ${YEL}Pending: $($script:NEW.Count) new, $($script:MOD.Count) modified, $($script:DEL.Count) deleted, $($script:MOV_TO.Count) moved${RST}" }
    elseif (-not $script:HELD.Count) { Say "  ${GRN}Parity up to date${RST}" }
    if ($script:HELD.Count) { Say "  ${RED}$($script:HELD.Count) files out of reach: their folder can't be read${RST}" }
    Say "  Last verify: $(Verify-Age) ${DIM}$(State-Get 'last_verify_result')${RST}"
    Say "  Schedule: $(Task-State)"
    Say ''
}

function Read-Key { [Console]::Write('› '); $k = [Console]::ReadKey($true); [Console]::WriteLine(); return $k }

function Menu {
    $script:IN_MENU = $true
    if (-not [IO.Directory]::Exists($DATA)) {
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
            '8' { try { [void](Cmd-Schedule '') } catch [ParbitExit] {}; Wait-Key }   # an error must not close the menu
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
        Say "  ${BOLD}3${RST}  Keep damaged copies   ${CYN}$($CFG.KEEP_DAMAGED)${RST}   ${DIM}in .parbit-quarantine, after a repair (scheduled runs: always)${RST}"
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
  -n, --dry-run   show what 'update' would do without changing anything (update only)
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
    try { Remove-Tree $TMP; Drop-Scratch } catch {}
}

# What every command that reads or changes the parity needs first: par2, the lock, and
# whatever an interrupted run left behind. Runs $what and returns its result.
$LOCK_STREAM = $null
function With-Lock([string]$cmd, [scriptblock]$what) {
    if (-not $PAR2) { Die "par2.exe not found: put it in $SCRIPT_DIR\bin\ (it ships with parbit)." }
    if (-not [IO.Directory]::Exists($DATA) -and $cmd -ne 'menu' -and $cmd -ne 'schedule') {
        Say "No 'parbit' folder next to the script ($SCRIPT_DIR): nothing to do."; return 0
    }
    try { $script:LOCK_STREAM = [IO.File]::Open($LOCK, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch {
        if (($_.Exception.GetBaseException().HResult -band 0xFFFF) -in 32, 33) {   # sharing violation: it is held
            if ($cmd -eq 'auto') { Log 'auto: skipped, another instance is running'; return 0 }
            Die 'another instance is already running.'
        }
        if ($cmd -eq 'auto') { Notify 'problem' "parbit: can't write in $SCRIPT_DIR" "The scheduled check could not run: is the drive read-only (it may be failing), or is the folder protected?" }
        Die "can't write in ${SCRIPT_DIR}: $(Reason $_)"
    }
    try {
        Rotate-Log
        Remove-Tree $TMP; Remove-Tree $ALIAS_DIR   # left by an interrupted run
        if ([IO.Directory]::Exists($DATA)) { Recover-Journal; Recover-Repair }
        return (& $what)
    } finally {
        Cleanup
        $script:LOCK_STREAM.Dispose(); $script:LOCK_STREAM = $null
        Remove-Item -LiteralPath $LOCK -Force -ErrorAction SilentlyContinue   # fails harmlessly if another run holds it
    }
}

function Main([string[]]$argv) {
    $rest = New-List; $paths = $false
    foreach ($a in $argv) {
        if ($paths) { $rest.Add($a); continue }
        switch -CaseSensitive ($a) {
            { $_ -in '-y', '--yes' }     { $script:ASSUME_YES = $true; continue }
            { $_ -in '-n', '--dry-run' } { $script:DRY_RUN = $true; continue }
            { $_ -in '-v', '--verbose' } { $script:VERBOSE = $true; continue }
            { $_ -in '-q', '--quiet' }   { $script:QUIET = $true; continue }
            '--no-color'                 { $script:COLOR = $false; continue }
            '--batch'                    { $script:IS_TTY = $false; continue }   # scheduled runs: never ask
            { $_ -in '-V', '--version' } { [Console]::WriteLine("parbit $VERSION"); return 0 }
            { $_ -in '-h', '--help', '/?' } { $rest = New-List; $rest.Add('help'); break }
            '--rebuild'                  { $rest.Add($a); continue }
            '--'                         { $paths = $true; continue }   # what follows are paths, even if they start with "-"
            { $_ -like '-?*' }           { Init-Colors; Die "unknown option '$a' (see 'help')" }
            default                      { $rest.Add($a) }
        }
    }
    Init-Colors
    Load-Config

    if (-not $rest.Count) { if ($IS_TTY -and -not $DRY_RUN) { $rest.Add('menu') } else { $rest.Add('update') } }
    $cmd = $rest[0]; $args2 = @($rest | Select-Object -Skip 1)
    $a1 = ''; $a2 = ''; if ($args2.Count -ge 1) { $a1 = $args2[0] }; if ($args2.Count -ge 2) { $a2 = $args2[1] }

    # a mistyped argument must not be ignored: "update --rebiuld" would look done, "-n repair" would repair
    $max = @{ update = 1; verify = 1000000; repair = 1000000; config = 2; schedule = 1; log = 1
              menu = 0; status = 0; auto = 0; ignore = 0; reset = 0; help = 0 }
    if (-not $max.ContainsKey($cmd)) { Usage; return 3 }
    if ($cmd -eq 'update' -and $a1 -and $a1 -ne '--rebuild') { Die "update: unexpected argument '$a1' (only --rebuild)" }
    if ($args2.Count -gt $max[$cmd]) { Die "${cmd}: unexpected argument '$($args2[-1])'" }
    if ($DRY_RUN -and $cmd -notin 'update', 'status', 'log', 'help') { Die "-n works only with 'update'" }

    switch ($cmd) {
        'help'   { Usage; return 0 }
        'log'    { if ($a1) { return Cmd-Log $a1 }; return Cmd-Log }
        'config' { return Cmd-Config $a1 $a2 }
        'menu'   { if (-not $IS_TTY) { Die 'the menu needs a console window' } }
    }
    return With-Lock $cmd {
        switch ($cmd) {
            'menu'     { Menu }
            'update'   { Cmd-Update ($a1 -eq '--rebuild') }
            'verify'   { Cmd-Verify $false $args2 }
            'repair'   { Cmd-Verify $true $args2 }
            'status'   { Cmd-Status }
            'auto'     { Cmd-Auto }
            'schedule' { Cmd-Schedule $a1 }
            'ignore'   { Cmd-Ignore }
            'reset'    { Cmd-Reset }
        }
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
