<#
.SYNOPSIS
  napafter - naps your PC, never your agents. Watches all local Claude Code
  sessions and sleeps the PC when every one is done.

.DESCRIPTION
  Arm this when you leave for the night. It holds the machine awake while
  Claude Code sessions are working, then sleeps it once ALL of these have been
  quiet for -IdleMinutes:
    1. Transcript writes  - newest *.jsonl mtime under the Claude projects dir
                            (covers sessions, subagents, workflow journals)
    2. Claude CPU         - CPU delta across every claude process AND its
                            descendant tree (catches silent builds/ffmpeg)
    3. Your input         - keyboard/mouse via GetLastInputInfo
    4. Scheduled wakeups  - sessions that armed a self-wakeup timer count as
                            ACTIVE until the timer is due
  Governing rule: FAIL-AWAKE. Any error or ambiguity in any signal counts as
  ACTIVE. Staying awake a night is a nuisance; sleeping mid-work is the
  catastrophe.

  After the machine resumes: if YOU woke it (fresh input) napafter exits; if a
  wake timer / network woke it, it re-arms and will re-sleep.

  SCOPE: watches Windows-native Claude Code ONLY. It cannot see Claude inside
  WSL, or Codex/Cursor/other agents - it refuses to arm when it finds nothing
  to watch (override with -Force at your own risk).

.EXAMPLE
  .\arm.cmd
  Recommended launcher (handles execution policy and paths with spaces).

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\napafter.ps1 -DryRun -IdleMinutes 1 -PollSeconds 10
  Watch the decision logic without ever sleeping.

.NOTES
  Known limitations (by design, see README.md):
  - A session blocked on an unanswered permission prompt looks idle -> sleeps.
  - Passive video is only protected by the power-request veto, which needs an
    elevated window.
  - Laptops: lid-close overrides the keep-awake; Modern Standby (S0) machines
    are refused by default (no real S3) - use -Hibernate there.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    # All signals must be quiet this long before sleeping.
    [ValidateRange(1, 1440)]
    [int]$IdleMinutes = 10,

    # Seconds between polls.
    [ValidateRange(5, 3600)]
    [int]$PollSeconds = 30,

    # Claude process-tree CPU (% of one core, averaged over the poll) at or
    # above this counts as ACTIVE. Provisional default: active sessions measured
    # 10-31% on 2026-07-03; idle-floor calibration pending (see README).
    [ValidateRange(0.1, 100.0)]
    [double]$CpuThresholdPct = 5.0,

    # Seconds of cancellable countdown before the actual sleep. 0 = immediate.
    [ValidateRange(0, 600)]
    [int]$CountdownSeconds = 60,

    # Log + announce the sleep decision but never actually sleep.
    [switch]$DryRun,

    # Hibernate (zero power, resume from disk) instead of S3 sleep. Also the
    # right choice on Modern Standby machines and on battery.
    [switch]$Hibernate,

    # Exit after the first sleep even if a wake timer (not you) woke the box.
    [switch]$Once,

    # Skip the scheduled-wakeup transcript check (signal 4).
    [switch]$IgnoreScheduledWakeups,

    # When a session is blocked on a usage limit (HTTP 429) that will reset at a
    # known time, instead of sleeping until YOU wake it, sleep and schedule a
    # Windows wake for just after the reset - so the machine naps through the
    # wait and is up and ready when the limit clears. Needs the reset time to be
    # parseable from the transcript (it is: "resets 10:30pm (America/Los_Angeles)").
    [switch]$WaitForLimitReset,

    # Command to run after waking from a limit-reset nap (your "resume" hook,
    # e.g. a script that re-launches / continues your Claude sessions). Runs in a
    # detached shell. Empty = just wake and keep watching (no auto-resume).
    [string]$OnWake = '',

    # Arm even on a Modern Standby (S0) machine where "sleep" is a warm,
    # network-alive standby that can drain a battery. Prefer -Hibernate.
    [switch]$AllowModernStandby,

    # Pass bWakeupEventsDisabled=TRUE to the suspend call. Per MSDN this disables
    # ALL wake events for that sleep (not only scheduled timers), so on some
    # hardware the keyboard won't wake the machine - use the POWER BUTTON. Named
    # for its primary use (defeating 3am Windows Update wake timers).
    [switch]$DisableWakeTimers,

    # Arm even when no Claude Code processes/transcripts are detected.
    [switch]$Force,

    # Process name to watch (default 'claude'). Use if Claude runs via a shim.
    [string]$ClaudeProcessName = 'claude',

    # Claude projects directory. Default: $env:CLAUDE_CONFIG_DIR\projects if
    # set, else %USERPROFILE%\.claude\projects.
    [string]$ProjectsDir = '',

    # Print version and exit.
    [switch]$Version,

    # Print armed/idle status and the last log lines, then exit.
    [switch]$Status,

    # Non-destructively verify this machine can run napafter (privilege, power
    # capability, Claude detection) WITHOUT sleeping. Run this first, in your own
    # terminal, to confirm the sleep call will actually work here.
    [switch]$SelfTest,

    # Run with a system-tray icon instead of a console window: color-coded status
    # (green=working, yellow=counting-down-to-sleep, blue=asleep, red=stopped),
    # right-click menu (status / open log / disarm), balloon pop-ups on sleep and
    # wake. Launches the watcher hidden; nothing to keep open but the tray icon.
    [switch]$Tray
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants / globals
# ---------------------------------------------------------------------------
$script:AppVersion   = '1.0.0'
$script:MutexName    = 'Global\napafter'
$script:LegacyMutex  = 'Global\claude-sleepwatch'
$script:LogDir       = Join-Path $env:LOCALAPPDATA 'napafter'
$script:LogPath      = Join-Path $script:LogDir 'napafter.log'
$script:ES_AWAKE     = [uint32]2147483649   # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
$script:ES_RELEASE   = [uint32]2147483648   # ES_CONTINUOUS alone (clears ours)
$script:WarnedEs     = $false
$script:WarnedAdmin  = $false
$script:Mutex        = $null

$claudeBase = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.claude' }
$script:ProjectsDir = if ($ProjectsDir) { $ProjectsDir } else { Join-Path $claudeBase 'projects' }

if ($Version) { Write-Output "napafter v$($script:AppVersion)"; exit 0 }

function Test-MutexHeld([string]$Name) {
    # $true if another process currently holds the named mutex.
    try {
        $m = [System.Threading.Mutex]::OpenExisting($Name)
        try {
            $got = $false
            try { $got = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $got = $true }
            if ($got) { $m.ReleaseMutex(); return $false }
            return $true
        } finally { $m.Dispose() }
    } catch {
        return $false  # mutex does not exist -> nothing armed
    }
}

if ($Status) {
    $armed = Test-MutexHeld $script:MutexName
    $legacy = Test-MutexHeld $script:LegacyMutex
    Write-Output ("napafter v{0}: {1}" -f $script:AppVersion, $(if ($armed) { 'ARMED (instance running)' } else { 'not armed' }))
    if ($legacy) { Write-Output 'NOTE: a legacy sleepwatch instance is also armed.' }
    if (Test-Path -LiteralPath $script:LogPath) {
        Write-Output "--- last log lines ($script:LogPath) ---"
        Get-Content -LiteralPath $script:LogPath -Tail 5
    } else {
        Write-Output "no log yet at $script:LogPath"
    }
    exit 0
}

if ($Tray) {
    # Thin GUI overlay: launch the real watcher (this script minus -Tray) hidden,
    # and show a tray icon that reflects its state by tailing the log. The watcher
    # path is completely untouched - the tray only reads the log + manages the
    # child process, so it cannot destabilize the sleep logic.
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    # Rebuild the child arg list from bound params, dropping -Tray.
    $pass = @()
    foreach ($k in $PSBoundParameters.Keys) {
        if ($k -eq 'Tray') { continue }
        $v = $PSBoundParameters[$k]
        if ($v -is [System.Management.Automation.SwitchParameter]) { if ($v.IsPresent) { $pass += "-$k" } }
        else { $pass += "-$k"; $pass += "$v" }
    }
    $childArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath) + $pass
    $child = Start-Process powershell.exe -ArgumentList $childArgs -WindowStyle Hidden -PassThru

    $script:LastHicon = [IntPtr]::Zero
    function New-DotIcon([System.Drawing.Color]$c) {
        $bmp = New-Object System.Drawing.Bitmap 16, 16
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode = 'AntiAlias'
        $g.Clear([System.Drawing.Color]::Transparent)
        $br = New-Object System.Drawing.SolidBrush $c
        $g.FillEllipse($br, 2, 2, 12, 12)
        $g.Dispose(); $br.Dispose()
        $h = $bmp.GetHicon(); $bmp.Dispose()
        return $h
    }

    $ni = New-Object System.Windows.Forms.NotifyIcon
    $ni.Text = 'napafter: starting...'
    $ni.Visible = $true
    $applyIcon = {
        param($color)
        $h = New-DotIcon $color
        $ni.Icon = [System.Drawing.Icon]::FromHandle($h)
        if ($script:LastHicon -ne [IntPtr]::Zero) { [void][NapAfter.IconCleanup]::DestroyIcon($script:LastHicon) }
        $script:LastHicon = $h
    }
    Add-Type -Namespace NapAfter -Name IconCleanup -MemberDefinition '[DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr h);'
    & $applyIcon ([System.Drawing.Color]::Gray)

    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $miStatus = $menu.Items.Add('Starting...'); $miStatus.Enabled = $false
    [void]$menu.Items.Add('-')
    $miLog = $menu.Items.Add('Open log')
    $miLog.Add_Click({ if (Test-Path -LiteralPath $script:LogPath) { Start-Process notepad.exe $script:LogPath } })
    $miDisarm = $menu.Items.Add('Disarm and exit')
    $ni.ContextMenuStrip = $menu

    $script:lastState = ''
    $stop = {
        try { if ($child -and -not $child.HasExited) { Stop-Process -Id $child.Id -Force -Confirm:$false } } catch { }
        $ni.Visible = $false; $ni.Dispose()
        if ($script:LastHicon -ne [IntPtr]::Zero) { [void][NapAfter.IconCleanup]::DestroyIcon($script:LastHicon) }
        [System.Windows.Forms.Application]::Exit()
    }
    $miDisarm.Add_Click($stop)
    $ni.Add_DoubleClick({ if (Test-Path -LiteralPath $script:LogPath) { Start-Process notepad.exe $script:LogPath } })

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 2000
    $timer.Add_Tick({
        if ($child.HasExited) {
            $miStatus.Text = 'watcher stopped'
            & $applyIcon ([System.Drawing.Color]::Firebrick)
            $ni.Text = 'napafter: watcher stopped'
            $timer.Stop()
            $ni.ShowBalloonTip(5000, 'napafter', 'The watcher stopped - the PC will not sleep. Re-run to re-arm.', [System.Windows.Forms.ToolTipIcon]::Warning)
            return
        }
        $line = ''
        try { if (Test-Path -LiteralPath $script:LogPath) { $line = (Get-Content -LiteralPath $script:LogPath -Tail 1) } } catch { }
        if (-not $line) { return }
        $short = ($line -replace '^\[[^\]]*\]\s*', '')
        if ($short.Length -gt 63) { $short = $short.Substring(0, 60) + '...' }
        $miStatus.Text = $short
        $ni.Text = ('napafter: ' + $short)  # NotifyIcon.Text caps at 63 chars
        $state = if ($line -match 'SLEEPING NOW') { 'sleep' } elseif ($line -match 'RESUMED|ACTIVE') { 'active' } elseif ($line -match 'QUIET') { 'quiet' } else { 'other' }
        switch ($state) {
            'active' { & $applyIcon ([System.Drawing.Color]::ForestGreen) }
            'quiet'  { & $applyIcon ([System.Drawing.Color]::Goldenrod) }
            'sleep'  { & $applyIcon ([System.Drawing.Color]::RoyalBlue) }
        }
        if ($state -ne $script:lastState) {
            if ($state -eq 'sleep') { $ni.ShowBalloonTip(4000, 'napafter', 'All sessions done - sleeping the PC.', [System.Windows.Forms.ToolTipIcon]::Info) }
            if ($script:lastState -eq 'sleep' -and $state -eq 'active') { $ni.ShowBalloonTip(4000, 'napafter', 'Resumed.', [System.Windows.Forms.ToolTipIcon]::Info) }
            $script:lastState = $state
        }
    })
    $timer.Start()
    $ni.ShowBalloonTip(3000, 'napafter', 'Armed and watching. Right-click the tray icon to disarm.', [System.Windows.Forms.ToolTipIcon]::Info)
    [System.Windows.Forms.Application]::Run()
    exit 0
}

function Write-Log {
    param([string]$Message, [string]$Color = 'Gray')
    $line = '[{0:yyyy-MM-dd HH:mm:ss}] {1}' -f (Get-Date), $Message
    Write-Host $line -ForegroundColor $Color
    try {
        if (-not (Test-Path -LiteralPath $script:LogDir)) {
            New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
        }
        if ((Test-Path -LiteralPath $script:LogPath) -and
            ((Get-Item -LiteralPath $script:LogPath).Length -gt 5MB)) {
            Move-Item -LiteralPath $script:LogPath -Destination "$($script:LogPath).1" -Force
        }
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    } catch { } # logging must never kill the watcher
}

# ---------------------------------------------------------------------------
# Startup gate - everything that can fail, fails HERE, before "ARMED" prints.
# Every failure states what happened, why it matters, and what to do.
# ---------------------------------------------------------------------------
function Fail-Startup([string]$Reason) {
    Write-Host ''
    Write-Host "STARTUP GATE FAILED: $Reason" -ForegroundColor Red
    Write-Host 'NOTHING IS ARMED. This script will NOT sleep the PC.' -ForegroundColor Red
    exit 1
}

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Fail-Startup "PowerShell language mode is '$($ExecutionContext.SessionState.LanguageMode)' - napafter needs FullLanguage for its Windows power APIs (corporate WDAC/AppLocker policies often force this; there is no workaround on such machines)."
}

try {
    Add-Type -Namespace NapAfter -Name Native -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true)]
public static extern uint SetThreadExecutionState(uint esFlags);

[StructLayout(LayoutKind.Sequential)]
public struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

[DllImport("user32.dll", SetLastError = true)]
public static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

// powrprof takes 1-byte BOOLEANs - default 4-byte BOOL marshaling is wrong here.
[DllImport("powrprof.dll", SetLastError = true)]
[return: MarshalAs(UnmanagedType.I1)]
public static extern bool SetSuspendState(
    [MarshalAs(UnmanagedType.I1)] bool hibernate,
    [MarshalAs(UnmanagedType.I1)] bool force,
    [MarshalAs(UnmanagedType.I1)] bool wakeupEventsDisabled);

// SetSuspendState needs SE_SHUTDOWN_NAME held AND enabled in the token. It is
// granted to interactive users but ships DISABLED, so we must enable it first
// or the suspend call silently returns 0 and the machine never sleeps.
[DllImport("kernel32.dll")]
public static extern IntPtr GetCurrentProcess();
[DllImport("advapi32.dll", SetLastError = true)]
public static extern bool OpenProcessToken(IntPtr h, uint access, out IntPtr token);
[DllImport("advapi32.dll", SetLastError = true)]
public static extern bool LookupPrivilegeValue(string host, string name, out long luid);
[StructLayout(LayoutKind.Sequential)]
public struct TOKEN_PRIVILEGES { public uint Count; public long Luid; public uint Attributes; }
[DllImport("advapi32.dll", SetLastError = true)]
public static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TOKEN_PRIVILEGES newState, uint len, IntPtr prev, IntPtr retLen);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool CloseHandle(IntPtr h);
'@ -ErrorAction Stop
} catch {
    Fail-Startup "Windows API setup (Add-Type) failed: $($_.Exception.Message) - napafter cannot control power without it."
}

function Enable-ShutdownPrivilege {
    # Returns @{Ok=bool; Err=<Win32 error>}. The privilege is granted to
    # interactive users but ships DISABLED; without enabling it the suspend call
    # can no-op. Err 1300 (ERROR_NOT_ALL_ASSIGNED) means the token doesn't hold
    # it - happens under restricted/automation tokens; a normal interactive
    # terminal holds it fine.
    $TOKEN_ADJUST = 0x20; $TOKEN_QUERY = 0x8; $ENABLED = 0x2
    $tok = [IntPtr]::Zero
    if (-not [NapAfter.Native]::OpenProcessToken([NapAfter.Native]::GetCurrentProcess(), ($TOKEN_ADJUST -bor $TOKEN_QUERY), [ref]$tok)) {
        return @{ Ok = $false; Err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error() }
    }
    try {
        $luid = [int64]0
        if (-not [NapAfter.Native]::LookupPrivilegeValue($null, 'SeShutdownPrivilege', [ref]$luid)) {
            return @{ Ok = $false; Err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error() }
        }
        $tp = New-Object NapAfter.Native+TOKEN_PRIVILEGES
        $tp.Count = 1; $tp.Luid = $luid; $tp.Attributes = $ENABLED
        $ok = [NapAfter.Native]::AdjustTokenPrivileges($tok, $false, [ref]$tp, 0, [IntPtr]::Zero, [IntPtr]::Zero)
        # AdjustTokenPrivileges returns true even on partial/no-op; real success
        # is GetLastError == 0 (0x522 == 1300 ERROR_NOT_ALL_ASSIGNED on failure).
        $le = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        return @{ Ok = ($ok -and $le -eq 0); Err = $le }
    } finally {
        [void][NapAfter.Native]::CloseHandle($tok)
    }
}

if (-not (Test-Path -LiteralPath $script:ProjectsDir)) {
    Fail-Startup "Claude projects dir not found: $script:ProjectsDir - nothing to watch (everything would read as idle). If your Claude config lives elsewhere, pass -ProjectsDir or set CLAUDE_CONFIG_DIR."
}

# Single instance - two watchers race each other to sleep. Also refuse while a
# LEGACY sleepwatch instance is armed (different mutex name, same race).
$script:Mutex = New-Object System.Threading.Mutex($false, $script:MutexName)
$acquired = $false
try { $acquired = $script:Mutex.WaitOne(0) }
catch [System.Threading.AbandonedMutexException] { $acquired = $true }
if (-not $acquired) {
    Fail-Startup "another napafter instance is already armed ($script:MutexName). Find its window (title 'NAPAFTER ARMED') or run napafter.ps1 -Status."
}
if (Test-MutexHeld $script:LegacyMutex) {
    Fail-Startup 'a legacy sleepwatch instance is still armed (Global\claude-sleepwatch) - close its window first; two watchers would race each other to sleep the PC.'
}

# Enable the shutdown privilege NOW, before we ever try to suspend. Log if it
# can't be enabled - that predicts a suspend no-op.
$priv = Enable-ShutdownPrivilege
$script:PrivResult = $priv
if (-not $priv.Ok) {
    Write-Log ("WARNING: could not enable SeShutdownPrivilege (Win32 error {0}) - the sleep call may no-op. Run napafter from a normal interactive terminal (not an automation sandbox); if this persists on a real terminal, a security policy is stripping the privilege." -f $priv.Err) 'Yellow'
}

# Power-capability gate via the REGISTRY (locale-independent - powercfg text is
# localized and its "available vs not available" split is English-only).
#   Power\CsEnabled == 1  -> Connected/Modern Standby (S0), no real S3 sleep
#   Power\HibernateEnabled == 1 -> hibernate available
function Get-PowerDword([string]$Name) {
    try { return [int](Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name $Name -ErrorAction Stop).$Name }
    catch { return $null }  # value absent
}
$modernStandby = ((Get-PowerDword 'CsEnabled') -eq 1)
$hibAvailable  = ((Get-PowerDword 'HibernateEnabled') -eq 1)
if ($Hibernate -and -not $hibAvailable) {
    Fail-Startup '-Hibernate requested but hibernate is disabled on this system. Enable it from an admin shell: powercfg /hibernate on'
}
if (-not $Hibernate -and $modernStandby) {
    if (-not $AllowModernStandby) {
        Fail-Startup 'this machine uses Modern Standby (S0 Low Power Idle), not real S3 sleep. "Sleep" here keeps it half-awake - network on, battery draining, hot in a bag. Use -Hibernate instead (recommended here), or -AllowModernStandby if you understand the tradeoff.'
    }
    Write-Log 'Modern Standby allowed by flag: expect a warm standby, not deep sleep. Battery machines will drain overnight.' 'Yellow'
}
# Log the human-readable capability list for the record (parse-free).
try { Write-Log ('powercfg /a: ' + ((& powercfg /a 2>$null) -join ' ').Trim()) 'DarkGray' } catch { }

$script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# ---------------------------------------------------------------------------
# Signals - every function returns a hashtable; .Ok=$false means FAIL-AWAKE.
# ---------------------------------------------------------------------------

function Get-TranscriptSignal {
    # Newest *.jsonl write under the projects dir. \\?\ prefix avoids the
    # PS 5.1 MAX_PATH abort on deep subagents/workflows nesting.
    try {
        $newest = [DateTime]::MinValue
        $newestPath = ''
        $count = 0
        $root = '\\?\' + $script:ProjectsDir
        foreach ($f in [System.IO.Directory]::EnumerateFiles($root, '*.jsonl', [System.IO.SearchOption]::AllDirectories)) {
            $count++
            $t = [System.IO.File]::GetLastWriteTimeUtc($f)
            if ($t -gt $newest) { $newest = $t; $newestPath = $f }
        }
        $nowUtc = [DateTime]::UtcNow
        if ($newest -gt $nowUtc) { $newest = $nowUtc }  # clamp future mtimes (cloud sync / clock skew)
        return @{
            Ok         = $true
            FileCount  = $count
            NewestUtc  = $newest
            NewestPath = $newestPath.Replace('\\?\', '').Replace($script:ProjectsDir, '')
        }
    } catch {
        return @{ Ok = $false; Error = $_.Exception.Message }
    }
}

function Read-FileTail {
    param([string]$Path, [int]$MaxBytes = 65536)
    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream(
            $Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
            ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $take = [int][Math]::Min([int64]$MaxBytes, $fs.Length)
        $null = $fs.Seek(-$take, [System.IO.SeekOrigin]::End)
        $buf = New-Object byte[] $take
        $read = $fs.Read($buf, 0, $take)
        return [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
    } finally {
        if ($fs) { $fs.Dispose() }
    }
}

function Get-PendingWakeups {
    # A session that called ScheduleWakeup is idle-by-design, not done: it will
    # resume itself. Tail recent top-level session transcripts for the last
    # ScheduleWakeup call; deadline = mtime + delaySeconds + slack. Best-effort:
    # a miss can only make us sleep (the original risk), a false hit only keeps
    # us awake (safe direction).
    try {
        $pending = @()
        $nowUtc = [DateTime]::UtcNow
        $cutoff = $nowUtc.AddHours(-12)
        $root = '\\?\' + $script:ProjectsDir
        foreach ($proj in [System.IO.Directory]::EnumerateDirectories($root)) {
            foreach ($f in [System.IO.Directory]::EnumerateFiles($proj, '*.jsonl', [System.IO.SearchOption]::TopDirectoryOnly)) {
                $mtime = [System.IO.File]::GetLastWriteTimeUtc($f)
                if ($mtime -lt $cutoff) { continue }
                $tail = Read-FileTail -Path $f
                $calls = [regex]::Matches($tail, '"name"\s*:\s*"ScheduleWakeup"')
                if ($calls.Count -eq 0) { continue }
                $after = $tail.Substring($calls[$calls.Count - 1].Index)
                $delay = [regex]::Match($after, '"delaySeconds"\s*:\s*([0-9]+(?:\.[0-9]+)?)')
                if (-not $delay.Success) { continue }
                $due = $mtime.AddSeconds([double]$delay.Groups[1].Value + 120)
                if ($due -gt $nowUtc) {
                    $pending += @{ Path = $f.Replace('\\?\', '').Replace($script:ProjectsDir, ''); DueUtc = $due }
                }
            }
        }
        return @{ Ok = $true; Pending = $pending }
    } catch {
        return @{ Ok = $false; Error = $_.Exception.Message }
    }
}

function Get-LimitStatus {
    # Detect a session blocked on a usage limit (HTTP 429) and parse its reset
    # time. Contract verified against real transcripts 2026-07-10:
    #   ..."isApiErrorMessage":true,"apiErrorStatus":429..."text":"You've hit
    #      your session limit ... resets 10:30pm (America/Los_Angeles)"
    # Returns @{Ok; Blocked; ResetLocal(datetime or $null); Path}. Best-effort:
    # a miss just means we don't auto-wait; a false hit only delays a sleep.
    try {
        $best = $null
        $ci = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
        $nowUtc = [DateTime]::UtcNow
        $cutoff = $nowUtc.AddHours(-12)
        $root = '\\?\' + $script:ProjectsDir
        foreach ($proj in [System.IO.Directory]::EnumerateDirectories($root)) {
            foreach ($f in [System.IO.Directory]::EnumerateFiles($proj, '*.jsonl', [System.IO.SearchOption]::TopDirectoryOnly)) {
                $mtime = [System.IO.File]::GetLastWriteTimeUtc($f)
                if ($mtime -lt $cutoff) { continue }
                $tail = Read-FileTail -Path $f
                # Work line-by-line: each jsonl line is one record. Find the LAST
                # 429 line; a session is only BLOCKED if no normal assistant/user
                # record follows it (otherwise it resumed and finished).
                $lines = @($tail -split "`n" | Where-Object { $_.Trim() -ne '' })
                $lastErr = -1
                for ($i = 0; $i -lt $lines.Count; $i++) {
                    if ($lines[$i] -match '"apiErrorStatus"\s*:\s*429') { $lastErr = $i }
                }
                if ($lastErr -lt 0) { continue }
                $resumed = $false
                for ($i = $lastErr + 1; $i -lt $lines.Count; $i++) {
                    if ($lines[$i] -match '"type"\s*:\s*"(assistant|user|tool_result)"') { $resumed = $true; break }
                }
                if ($resumed) { continue }
                $reset = [regex]::Match($lines[$lastErr], 'resets\s+(\d{1,2}):(\d{2})\s*(am|pm)', $ci)
                if (-not $reset.Success) { continue }
                $hh = [int]$reset.Groups[1].Value; $mm = [int]$reset.Groups[2].Value
                $mer = $reset.Groups[3].Value.ToLower()
                if ($mer -eq 'pm' -and $hh -lt 12) { $hh += 12 }
                if ($mer -eq 'am' -and $hh -eq 12) { $hh = 0 }
                # Reset time is LOCAL wall-clock in the transcript's stated tz; we
                # treat it as local-machine time (users run napafter where they
                # work). Next occurrence of hh:mm from now.
                $today = (Get-Date).Date.AddHours($hh).AddMinutes($mm)
                $resetLocal = if ($today -gt (Get-Date)) { $today } else { $today.AddDays(1) }
                if (($null -eq $best) -or ($resetLocal -lt $best.ResetLocal)) {
                    $best = @{ ResetLocal = $resetLocal; Path = $f.Replace('\\?\', '').Replace($script:ProjectsDir, '') }
                }
            }
        }
        if ($best) { return @{ Ok = $true; Blocked = $true; ResetLocal = $best.ResetLocal; Path = $best.Path } }
        return @{ Ok = $true; Blocked = $false; ResetLocal = $null; Path = '' }
    } catch {
        return @{ Ok = $false; Blocked = $false; Error = $_.Exception.Message }
    }
}

function Unregister-WakeTask {
    param([string]$TaskName = 'napafter-wake')
    try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }
}

function Register-WakeAt {
    # One-shot Windows wake timer for a FULL datetime (not a bare time - a bare
    # time defaults to today, so a cross-midnight reset would be scheduled in the
    # past and never fire). Uses the ScheduledTasks module so WakeToRun is set
    # atomically, then VERIFIES the task has a future run time before claiming
    # success. Returns $true only if it will really fire.
    param([datetime]$When, [string]$TaskName = 'napafter-wake')
    try {
        Unregister-WakeTask -TaskName $TaskName   # clear any stale/partial task
        $trigger = New-ScheduledTaskTrigger -Once -At $When
        $settings = New-ScheduledTaskSettingsSet -WakeToRun -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c exit'
        $null = Register-ScheduledTask -TaskName $TaskName -Trigger $trigger -Settings $settings -Action $action -Force -ErrorAction Stop
        $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop
        if (($null -eq $info.NextRunTime) -or ($info.NextRunTime -le (Get-Date))) {
            Unregister-WakeTask -TaskName $TaskName
            return $false
        }
        return $true
    } catch {
        Unregister-WakeTask -TaskName $TaskName
        return $false
    }
}

function Test-WakeTimersAllowed {
    # $false if the active power plan disables wake timers (a registered wake
    # task then won't fire from sleep). Best-effort; $null if undetermined.
    try {
        $out = (& powercfg /query SCHEME_CURRENT SUB_SLEEP BD3B718A-0680-4D9D-8AB2-E1D2B4AC806D 2>$null | Out-String)
        $ac = [regex]::Match($out, 'Current AC Power Setting Index:\s*0x0*([0-9a-fA-F]+)')
        if ($ac.Success) { return ([Convert]::ToInt32($ac.Groups[1].Value, 16) -ne 0) }
        return $null
    } catch { return $null }
}

function Get-CpuSignal {
    # CPU-seconds delta across every claude process + descendants since the
    # previous poll. (PID, StartTime) identity defeats PID reuse. Any churn
    # (spawn/exit) or unreadable process counts as ACTIVE.
    param([hashtable]$PrevSnapshot, [double]$ElapsedSeconds)
    try {
        $procs = Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name -ErrorAction Stop
        $byParent = @{}
        foreach ($p in $procs) {
            $ppid = [int]$p.ParentProcessId
            if (-not $byParent.ContainsKey($ppid)) { $byParent[$ppid] = New-Object System.Collections.ArrayList }
            [void]$byParent[$ppid].Add([int]$p.ProcessId)
        }
        $namePattern = '^' + [regex]::Escape($ClaudeProcessName) + '(\.exe)?$'
        $roots = @($procs | Where-Object { $_.Name -match $namePattern } | ForEach-Object { [int]$_.ProcessId })

        $tree = New-Object 'System.Collections.Generic.HashSet[int]'
        $queue = New-Object 'System.Collections.Generic.Queue[int]'
        foreach ($r in $roots) { if ($tree.Add($r)) { $queue.Enqueue($r) } }
        while ($queue.Count -gt 0) {
            $cur = $queue.Dequeue()
            if ($byParent.ContainsKey($cur)) {
                foreach ($child in $byParent[$cur]) {
                    if ($tree.Add($child)) { $queue.Enqueue($child) }
                }
            }
        }
        [void]$tree.Remove($PID)  # never count ourselves (matters if armed from inside a session)

        $snapshot = @{}
        $unreadable = 0
        foreach ($id in $tree) {
            try {
                $gp = Get-Process -Id $id -ErrorAction Stop
                $snapshot[$id] = @{ Start = $gp.StartTime.Ticks; Cpu = $gp.TotalProcessorTime.TotalSeconds }
            } catch {
                $unreadable++  # exited this instant, or access denied (elevated) - FAIL-AWAKE
            }
        }

        $delta = 0.0
        $churn = $false
        $baseline = $false
        if ($null -eq $PrevSnapshot) {
            $baseline = $true
        } else {
            foreach ($id in $PrevSnapshot.Keys) {
                if ($snapshot.ContainsKey($id) -and $snapshot[$id].Start -eq $PrevSnapshot[$id].Start) {
                    $d = $snapshot[$id].Cpu - $PrevSnapshot[$id].Cpu
                    if ($d -lt 0) { $churn = $true } else { $delta += $d }
                } else {
                    $churn = $true  # vanished or PID reused
                }
            }
            foreach ($id in $snapshot.Keys) {
                if (-not $PrevSnapshot.ContainsKey($id)) { $churn = $true }  # new spawn = work happening
            }
        }
        $cpuPct = if ($ElapsedSeconds -gt 0) { $delta / $ElapsedSeconds * 100.0 } else { 100.0 }
        return @{
            Ok = $true; Snapshot = $snapshot; CpuPct = $cpuPct; Churn = $churn
            Baseline = $baseline; Unreadable = $unreadable
            ClaudeCount = $roots.Count; TreeCount = $tree.Count
        }
    } catch {
        return @{ Ok = $false; Error = $_.Exception.Message }
    }
}

function Get-UserIdleSeconds {
    # $null return = query failed = FAIL-AWAKE at the caller.
    try {
        $lii = New-Object NapAfter.Native+LASTINPUTINFO
        $lii.cbSize = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf($lii)
        if (-not [NapAfter.Native]::GetLastInputInfo([ref]$lii)) { return $null }
        # TickCount wraps at 49.7 days; do the subtraction in mod-2^32 space.
        $now = ([int64][Environment]::TickCount) -band 0xFFFFFFFFL
        $idleMs = ($now - [int64]$lii.dwTime + 4294967296) % 4294967296
        return [double]$idleMs / 1000.0
    } catch {
        return $null
    }
}

function Get-PollStatus {
    # Composes all signals into a reasons list. Empty list = this poll is quiet.
    # Every reason names itself: "staying awake because <reason>".
    param([hashtable]$PrevSnapshot, [double]$ElapsedSeconds)
    $reasons = New-Object System.Collections.ArrayList
    $nowUtc = [DateTime]::UtcNow

    $ts = Get-TranscriptSignal
    $tsAgeMin = $null
    if (-not $ts.Ok) {
        [void]$reasons.Add("transcript-scan-error: $($ts.Error)")
    } elseif ($ts.FileCount -eq 0) {
        [void]$reasons.Add('transcript scan found 0 files - refusing to trust an empty view')
    } else {
        $tsAgeMin = ($nowUtc - $ts.NewestUtc).TotalMinutes
        if ($tsAgeMin -lt $IdleMinutes) {
            [void]$reasons.Add(('transcript {0:N1}m ago ({1})' -f $tsAgeMin, $ts.NewestPath))
        }
    }

    $wakeups = @()
    if (-not $IgnoreScheduledWakeups) {
        $wk = Get-PendingWakeups
        if (-not $wk.Ok) {
            [void]$reasons.Add("wakeup-scan-error: $($wk.Error)")
        } elseif ($wk.Pending.Count -gt 0) {
            $wakeups = $wk.Pending
            # @() guard: a single pending wakeup would otherwise unwrap to a lone
            # hashtable and [0] becomes a key lookup that returns $null.
            $next = @($wk.Pending | Sort-Object { $_.DueUtc })[0]
            [void]$reasons.Add(('{0} pending scheduled wakeup(s), next due {1:HH:mm} ({2})' -f $wk.Pending.Count, $next.DueUtc.ToLocalTime(), $next.Path))
        }
    }

    $cpu = Get-CpuSignal -PrevSnapshot $PrevSnapshot -ElapsedSeconds $ElapsedSeconds
    if (-not $cpu.Ok) {
        [void]$reasons.Add("cpu-scan-error: $($cpu.Error)")
    } else {
        if ($cpu.Baseline) { [void]$reasons.Add('cpu baseline (first sample)') }
        if ($cpu.Unreadable -gt 0) { [void]$reasons.Add("$($cpu.Unreadable) unreadable claude-tree process(es)") }
        if ($cpu.Churn) { [void]$reasons.Add('claude process tree churning') }
        # A baseline sample has no prior snapshot to diff, so its CpuPct is not
        # trustworthy; the baseline reason above already keeps that poll ACTIVE,
        # so skip the CPU comparison here rather than act on a bogus rate.
        if (-not $cpu.Baseline -and $cpu.CpuPct -ge $CpuThresholdPct) {
            [void]$reasons.Add(('claude CPU {0:N1}% >= {1}%' -f $cpu.CpuPct, $CpuThresholdPct))
        }
    }

    $userIdleSec = Get-UserIdleSeconds
    if ($null -eq $userIdleSec) {
        [void]$reasons.Add('user-input query failed')
    } elseif ($userIdleSec -lt ($IdleMinutes * 60)) {
        [void]$reasons.Add(('user input {0:N1}m ago' -f ($userIdleSec / 60)))
    }

    return @{
        Reasons = $reasons; TranscriptAgeMin = $tsAgeMin; Cpu = $cpu
        UserIdleSec = $userIdleSec; Wakeups = $wakeups
    }
}

# ---------------------------------------------------------------------------
# Keep-awake - re-asserted EVERY poll so one hiccup can't strand the machine,
# cleared on every exit path AND before our own suspend (self-veto otherwise).
# ---------------------------------------------------------------------------
function Assert-KeepAwake {
    $r = [NapAfter.Native]::SetThreadExecutionState($script:ES_AWAKE)
    if ($r -eq 0 -and -not $script:WarnedEs) {
        $script:WarnedEs = $true
        Write-Log 'WARNING: SetThreadExecutionState failed - cannot hold the machine awake; your power plan may sleep it mid-work.' 'Yellow'
    }
}
function Clear-KeepAwake {
    try { $null = [NapAfter.Native]::SetThreadExecutionState($script:ES_RELEASE) } catch { }
}

function Get-ForeignPowerRequests {
    # Needs admin; soft-skip without it. Call AFTER Clear-KeepAwake so our own
    # request is gone and anything left is a genuine foreign holder.
    # Locale-proof: entry lines carry [PROCESS]/[DRIVER]/[SERVICE] tags that
    # Windows does not localize; section headers DO localize, so ignore them.
    if (-not $script:IsAdmin) {
        if (-not $script:WarnedAdmin) {
            $script:WarnedAdmin = $true
            Write-Log 'NOTE: power-request veto check needs an elevated window - skipping it.' 'DarkGray'
        }
        return @{ Ok = $false }
    }
    # NOTE: no 2>&1 - merging a native command's stderr under EAP=Stop makes PS
    # 5.1 throw a terminating NativeCommandError, which the catch would swallow,
    # silently disabling the veto (fail-toward-SLEEP - the wrong direction).
    # Discard stderr with 2>$null and relax EAP locally.
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = (& powercfg /requests 2>$null | Out-String)
        if ($LASTEXITCODE -ne 0) { throw "powercfg /requests exit $LASTEXITCODE" }
        $holders = @()
        foreach ($line in ($out -split "`r?`n")) {
            if ($line -match '\[(PROCESS|DRIVER|SERVICE)\]') { $holders += $line.Trim() }
        }
        return @{ Ok = $true; Holders = $holders; Raw = $out }
    } catch {
        if (-not $script:WarnedAdmin) {
            $script:WarnedAdmin = $true
            Write-Log 'NOTE: powercfg /requests unavailable - skipping the power-request veto check.' 'DarkGray'
        }
        return @{ Ok = $false }
    } finally {
        $ErrorActionPreference = $prevEAP
    }
}

function Invoke-SleepSequence {
    # Returns: 'user-cancel' | 'aborted:<reason>' | 'slept-user-wake' | 'slept-auto-wake' | 'suspend-failed'

    # CPU pre-sample taken BEFORE the countdown so the final re-check measures
    # over the whole countdown window (a 3 s sample is noise; 60 s is signal).
    $pre = Get-CpuSignal -PrevSnapshot $null -ElapsedSeconds 0
    $preTime = Get-Date

    if ($CountdownSeconds -gt 0) {
        # Flush any keystrokes buffered BEFORE the countdown so only a key
        # pressed DURING it cancels - otherwise a stray earlier keypress aborts
        # every sleep.
        try { while ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true) } } catch { }
        Write-Log ("SLEEPING IN $CountdownSeconds s - press any key in THIS window to cancel.") 'Yellow'
        for ($i = 0; $i -lt $CountdownSeconds; $i++) {
            try {
                while ([Console]::KeyAvailable) {
                    $null = [Console]::ReadKey($true)
                    return 'user-cancel'
                }
            } catch { }  # no interactive console - countdown still runs
            Start-Sleep -Seconds 1
        }
    }
    if ($CountdownSeconds -lt 5) { Start-Sleep -Seconds (5 - $CountdownSeconds) }  # minimum CPU window

    # Final full re-check: work may have landed during the countdown (TOCTOU).
    # If the pre-sample failed, Get-PollStatus sees a $null snapshot -> baseline
    # reason -> abort (fail-awake).
    $preSnap = if ($pre.Ok) { $pre.Snapshot } else { $null }
    $final = Get-PollStatus -PrevSnapshot $preSnap -ElapsedSeconds ((Get-Date) - $preTime).TotalSeconds
    if ($final.Reasons.Count -gt 0) {
        return ('aborted:' + ($final.Reasons -join '; '))
    }

    Clear-KeepAwake  # our own ES_SYSTEM_REQUIRED would veto/instant-wake the suspend

    $req = Get-ForeignPowerRequests
    if ($req.Ok -and $req.Holders.Count -gt 0) {
        return ('aborted:foreign power request(s): ' + ($req.Holders -join ' | '))
    }
    try {
        $timers = (& powercfg /waketimers 2>$null | Out-String)  # 2>$null, not 2>&1 (see Get-ForeignPowerRequests)
        if ($LASTEXITCODE -eq 0) { Write-Log ('waketimers before sleep: ' + $timers.Trim().Replace("`r`n", ' // ')) 'DarkGray' }
    } catch { }

    # Limit-reset nap: if a session is 429-blocked with a known reset, schedule a
    # Windows wake for just after it so we resume automatically. Forces wake
    # events ON for this sleep (else the wake timer can't fire).
    $limitWake = $false
    $resetAt = $null
    if ($WaitForLimitReset) {
        $lim = Get-LimitStatus
        if ($lim.Ok -and $lim.Blocked -and $lim.ResetLocal -gt (Get-Date)) {
            $resetAt = $lim.ResetLocal.AddMinutes(2)
            if (Register-WakeAt -When $resetAt) {
                $limitWake = $true
                Write-Log ("LIMIT WAIT: session blocked until {0:yyyy-MM-dd HH:mm} ({1}); scheduled wake at {2:yyyy-MM-dd HH:mm} - will resume then." -f $lim.ResetLocal, $lim.Path, $resetAt) 'Cyan'
                if ((Test-WakeTimersAllowed) -eq $false) {
                    Write-Log 'WARNING: your power plan has "Allow wake timers" DISABLED - the scheduled wake will NOT fire from sleep. Enable it (powercfg) or wake the PC yourself at the reset.' 'Yellow'
                }
            } else {
                Write-Log ("LIMIT WAIT: could not register a wake timer - sleeping WITHOUT auto-wake; wake it yourself after {0:yyyy-MM-dd HH:mm}." -f $lim.ResetLocal) 'Yellow'
            }
        }
    }

    $wakeEventsDisabled = $DisableWakeTimers.IsPresent -and (-not $limitWake)
    $wakeNote = if ($limitWake) { 'Wake scheduled at the limit reset.' } elseif ($wakeEventsDisabled) { 'Wake timers disabled - if the keyboard does not wake it, use the POWER BUTTON (normal, by design).' } else { 'Wake it as usual (keyboard/mouse/power button).' }
    Write-Log ("SLEEPING NOW ({0}). {1}" -f $(if ($Hibernate) { 'hibernate' } else { 'sleep' }), $wakeNote) 'Cyan'
    $before = Get-Date
    $ok = [NapAfter.Native]::SetSuspendState($Hibernate.IsPresent, $false, $wakeEventsDisabled)
    if (-not $ok) {
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        if ($limitWake) { Unregister-WakeTask }  # don't leak the wake task on a failed suspend
        Write-Log "SetSuspendState FAILED (Win32 error $err) - staying armed. If this repeats, check powercfg /a and report it with this log." 'Red'
        return 'suspend-failed'
    }

    # Execution continues here after the machine resumes.
    $sleptMin = ((Get-Date) - $before).TotalMinutes
    Start-Sleep -Seconds 5  # let input/state settle after resume
    $idle = Get-UserIdleSeconds
    Write-Log ('RESUMED after {0:N1} min asleep.' -f $sleptMin) 'Cyan'
    if ($limitWake) {
        # Guard against a SPURIOUS early wake (user/other timer) firing OnWake
        # before the limit actually reset. If we woke early, leave the wake task
        # in place and just re-arm; the machine will re-sleep and wait it out.
        if ((Get-Date) -lt $resetAt.AddMinutes(-1)) {
            Write-Log ('Woke before the limit reset ({0:HH:mm}) - re-arming; wake task still pending.' -f $resetAt) 'Yellow'
            return 'slept-auto-wake'
        }
        Unregister-WakeTask
        if ($OnWake) {
            Write-Log ("Running -OnWake resume hook: $OnWake") 'Cyan'
            try { Start-Process cmd.exe -ArgumentList '/c', $OnWake -WindowStyle Hidden } catch { Write-Log "OnWake failed to launch: $($_.Exception.Message)" 'Red' }
        }
        return 'slept-auto-wake'  # re-arm + keep watching; work should resume now
    }
    if ($null -ne $idle -and $idle -lt 90) { return 'slept-user-wake' }
    return 'slept-auto-wake'
}

# ---------------------------------------------------------------------------
# Arm-time checks that need a first look at the machine
# ---------------------------------------------------------------------------
$requiredQuietPolls = [int][Math]::Ceiling(($IdleMinutes * 60.0) / $PollSeconds)
$modeTag = if ($DryRun) { ' [DRY RUN]' } else { '' }
try { $Host.UI.RawUI.WindowTitle = "NAPAFTER ARMED - DO NOT CLOSE$modeTag" } catch { }

try { $startStatus = Get-PollStatus -PrevSnapshot $null -ElapsedSeconds 0 }
catch { $startStatus = @{ Cpu = @{ Ok = $false }; Wakeups = @(); TranscriptAgeMin = $null } }
$claudeCount = if ($startStatus.Cpu.Ok) { $startStatus.Cpu.ClaudeCount } else { '?' }
$treeCount   = if ($startStatus.Cpu.Ok) { $startStatus.Cpu.TreeCount } else { '?' }

if ($SelfTest) {
    # Non-destructive readiness check. Reuses everything the startup gates
    # already computed; never sleeps. The privilege line is the load-bearing
    # one - if it FAILS here in your own terminal, the real sleep would no-op.
    function Show-Check([bool]$Pass, [string]$Label, [string]$Detail) {
        $tag = if ($Pass) { '[ PASS ]' } else { '[ FAIL ]' }
        Write-Host ("  {0}  {1}" -f $tag, $Label) -ForegroundColor $(if ($Pass) { 'Green' } else { 'Red' })
        if ($Detail) { Write-Host ("           $Detail") -ForegroundColor DarkGray }
    }
    Write-Host "`nnapafter v$($script:AppVersion) self-test (no sleep will occur)`n" -ForegroundColor Cyan
    $privOk = $script:PrivResult.Ok
    Show-Check $privOk 'Shutdown privilege can be enabled' $(if ($privOk) { 'SetSuspendState will be allowed to fire.' } else { "Win32 error $($script:PrivResult.Err) - the sleep call would no-op here. If you are in your OWN terminal (not an IDE/automation shell) and still see this, a security policy is stripping SeShutdownPrivilege." })
    Show-Check $true 'Power APIs loaded' 'SetThreadExecutionState / SetSuspendState / GetLastInputInfo resolved.'
    $capOk = $Hibernate -or -not $modernStandby
    Show-Check $capOk ("Sleep target available ({0})" -f $(if ($Hibernate) { 'hibernate' } elseif ($modernStandby) { 'Modern Standby - use -Hibernate' } else { 'S3' })) $(if ($capOk) { '' } else { 'This is a Modern Standby machine; run with -Hibernate.' })
    Show-Check ($startStatus.Cpu.Ok) ("Claude Code detected: {0} process(es), tree of {1}" -f $claudeCount, $treeCount) ("Watching: $script:ProjectsDir")
    $elevated = $script:IsAdmin
    Show-Check $true ("Power-request veto (video/calls): {0}" -f $(if ($elevated) { 'ON (elevated)' } else { 'OFF' })) $(if ($elevated) { '' } else { 'Run elevated if you want passive video/calls to hold the PC awake.' })
    $verdict = if ($privOk -and $capOk) { 'READY - napafter can sleep this machine. Arm it with:  .\arm.cmd' } else { 'NOT READY - fix the FAIL line(s) above before relying on it.' }
    Write-Host "`n  $verdict`n" -ForegroundColor $(if ($privOk -and $capOk) { 'Green' } else { 'Yellow' })
    Clear-KeepAwake
    try { $script:Mutex.ReleaseMutex(); $script:Mutex.Dispose() } catch { }
    exit $(if ($privOk -and $capOk) { 0 } else { 2 })
}

# Canary gate: if there is nothing to watch, arming is dangerous (everything
# reads idle -> sleeps whatever IS running: WSL Claude, Codex, a render...).
if ($startStatus.Cpu.Ok -and $startStatus.Cpu.ClaudeCount -eq 0) {
    $tsAge = $startStatus.TranscriptAgeMin
    $freshTranscripts = ($null -ne $tsAge) -and ($tsAge -lt 60)
    if ($freshTranscripts) {
        Write-Log "WARNING: no '$ClaudeProcessName' process found but transcripts are fresh - Claude may be running via node/bun. The CPU signal is BLIND; relying on transcripts + your input only. (-ClaudeProcessName <name> to fix.)" 'Yellow'
    } elseif (-not $Force) {
        Fail-Startup ("no Windows-native Claude Code detected (0 '{0}' processes; newest transcript {1}). napafter watches Windows-native Claude Code ONLY - it cannot see WSL, Codex, or Cursor, and arming now would sleep the PC out from under whatever IS running. If you are certain, re-run with -Force." -f $ClaudeProcessName, $(if ($null -eq $tsAge) { 'unreadable' } else { ('{0:N0} min old' -f $tsAge) }))
    } else {
        Write-Log 'Arming with 0 claude processes (-Force): transcript + input signals only.' 'Yellow'
    }
}

# Laptop advisories.
try {
    $bat = @(Get-CimInstance Win32_Battery -ErrorAction Stop)
    if ($bat.Count -gt 0) {
        Write-Log 'Laptop detected: keep the LID OPEN - closing it overrides the keep-awake and sleeps the PC mid-work (or set the lid-close action to Do Nothing).' 'Yellow'
        if ($bat[0].BatteryStatus -eq 1) {
            Write-Log 'Running on BATTERY: an overnight sleep can drain it and lose the in-RAM sessions. Plug in, or use -Hibernate.' 'Yellow'
        }
    }
} catch { }

if (-not $script:IsAdmin) {
    Write-Log 'Not elevated: the media/download power-request veto is OFF - passive video will NOT hold the PC awake. Arm only when actually leaving, or run from an elevated window.' 'DarkGray'
}

$banner = @(
    '=============================================================='
    "  NAPAFTER v$($script:AppVersion) ARMED$modeTag      (DO NOT CLOSE THIS WINDOW)"
    '  Naps your PC, never your agents. Closing this window'
    '  DISARMS it - the PC then never sleeps.'
    ''
    ("  Sleeps PC when ALL Claude sessions quiet >= {0} min" -f $IdleMinutes)
    ("  Action: {0}{1}" -f $(if ($Hibernate) { 'HIBERNATE' } else { 'SLEEP (sessions stay live in RAM)' }), $(if ($DryRun) { '  *** DRY RUN - WILL NOT SLEEP ***' } else { '' }))
    ("  Signals: transcripts | claude CPU tree | keyboard/mouse{0}" -f $(if ($IgnoreScheduledWakeups) { '' } else { ' | scheduled wakeups' }))
    ("  Now: {0} claude process(es), tree of {1}" -f $claudeCount, $treeCount)
    ("  Watching: {0}" -f $script:ProjectsDir)
    ("  Log: {0}" -f $script:LogPath)
    ''
    '  NOTE: a session waiting on a PERMISSION PROMPT looks idle.'
    '        Resolve pending prompts before you walk away.'
    '=============================================================='
) -join "`n"
Write-Host $banner -ForegroundColor $(if ($DryRun) { 'Magenta' } else { 'Green' })
Write-Log ("ARMED{0} v{1}: IdleMinutes={2} PollSeconds={3} CpuThresholdPct={4} Once={5} DisableWakeTimers={6} WaitForLimitReset={7} - {8} claude proc(s)" -f $modeTag, $script:AppVersion, $IdleMinutes, $PollSeconds, $CpuThresholdPct, $Once.IsPresent, $DisableWakeTimers.IsPresent, $WaitForLimitReset.IsPresent, $claudeCount)
if ($WaitForLimitReset) {
    Write-Log ("LIMIT-WAIT mode ON: a usage-limit-blocked session won't count as done - napafter naps and schedules a wake at the reset time{0}." -f $(if ($OnWake) { ", then runs your -OnWake hook" } else { " (set -OnWake to auto-resume)" })) 'Cyan'
}
if ($startStatus.Wakeups.Count -gt 0) {
    Write-Log ("WARNING: {0} session(s) hold a pending scheduled wakeup - napafter will wait for them. Use -IgnoreScheduledWakeups to override." -f $startStatus.Wakeups.Count) 'Yellow'
}

$quietStreak = 0
$prevSnapshot = $null
$lastPoll = Get-Date

try {
    while ($true) {
        try {
            Assert-KeepAwake   # every poll: self-heals if anything cleared it

            $elapsed = ((Get-Date) - $lastPoll).TotalSeconds
            $lastPoll = Get-Date
            # NOTE: named $poll, not $status - a $status variable at script scope
            # would shadow the [switch]$Status parameter and break on assignment.
            $poll = Get-PollStatus -PrevSnapshot $prevSnapshot -ElapsedSeconds $elapsed
            if ($poll.Cpu.Ok) { $prevSnapshot = $poll.Cpu.Snapshot }

            if ($poll.Reasons.Count -gt 0) {
                $quietStreak = 0
                Write-Log ('ACTIVE  [{0}]' -f ($poll.Reasons -join '; '))
            } else {
                $quietStreak++
                Write-Log ('QUIET   {0}/{1} polls  (transcript {2:N1}m | cpu {3:N2}% | user {4:N1}m){5}' -f `
                    $quietStreak, $requiredQuietPolls, $poll.TranscriptAgeMin, $poll.Cpu.CpuPct, ($poll.UserIdleSec / 60), $(if ($DryRun) { '  *** DRY RUN - WILL NOT SLEEP ***' } else { '' })) 'Yellow'
            }

            if ($quietStreak -ge $requiredQuietPolls) {
                if ($DryRun) {
                    Write-Log '[DRY RUN] Decision reached: WOULD SLEEP NOW. Continuing to watch.' 'Magenta'
                    $quietStreak = 0
                } else {
                    $result = Invoke-SleepSequence
                    switch -Wildcard ($result) {
                        'user-cancel'      { Write-Log 'Sleep cancelled by keypress - still armed.' 'Yellow'; $quietStreak = 0 }
                        'aborted:*'        { Write-Log ("Sleep deferred - staying awake because: {0}" -f $result.Substring(8)) 'Yellow'; $quietStreak = 0 }
                        'suspend-failed'   { $quietStreak = 0 }
                        'slept-user-wake'  { Write-Log 'You woke the machine - napafter exiting. Good morning.' 'Green'; return }
                        'slept-auto-wake'  {
                            if ($Once) { Write-Log 'Non-user wake, -Once set - exiting.' 'Green'; return }
                            Write-Log 'Non-user wake (timer/network?) - RE-ARMED, will re-sleep when quiet.' 'Cyan'
                            $quietStreak = 0
                            $prevSnapshot = $null
                            $lastPoll = Get-Date
                        }
                    }
                    Assert-KeepAwake
                }
            }
        } catch {
            # A bug in poll composition must never kill the watcher (a dead
            # watcher drops the keep-awake and the power plan sleeps the PC
            # mid-work). Fail AWAKE and keep polling.
            $quietStreak = 0
            $prevSnapshot = $null
            Write-Log ("POLL ERROR (failing AWAKE, still armed): {0} :: {1}" -f $_.Exception.Message, ($_.InvocationInfo.PositionMessage -replace '\s+', ' ')) 'Red'
        }

        Start-Sleep -Seconds $PollSeconds
    }
} finally {
    Clear-KeepAwake
    try { $script:Mutex.ReleaseMutex() } catch { }
    try { $script:Mutex.Dispose() } catch { }
    try { $Host.UI.RawUI.WindowTitle = 'napafter (exited)' } catch { }
    Write-Log 'napafter exited - keep-awake released, PC follows normal power plan now.'
}
