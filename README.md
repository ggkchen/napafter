# napafter

**Naps your PC, never your agents.** Watches every local Claude Code session on
your machine and puts the computer to sleep once they've *all* finished — so you
can leave overnight agent runs going without leaving the PC on until morning.

<!-- demo.gif goes here: armed -> holding awake while sessions work -> countdown -> asleep -->

I built this because I run a dozen-plus Claude Code sessions overnight and got
tired of choosing between "PC on all night" and "babysit it until the last agent
finishes." Nothing existed that watches *across* sessions and sleeps the machine
afterward (the macOS tools solve the opposite problem — keeping the Mac awake),
so I wrote it.

> **Scope — read this first**
> napafter watches **Windows-native Claude Code only**. It cannot see Claude
> running inside **WSL**, or **Codex / Cursor / other agents** — and it refuses
> to arm when it finds nothing to watch, because arming blind would sleep the PC
> out from under whatever *is* running. Windows 10/11, PowerShell 5.1+ (built
> in), no dependencies, no telemetry.

## Install

**Scoop (recommended — no unblocking needed):**
```
scoop bucket add napafter https://github.com/jamespotato/napafter-bucket
scoop install napafter
```

**Zip:** grab the [latest release](../../releases/latest), then unblock before
first run (Windows marks downloaded scripts):
```powershell
Get-ChildItem -Path .\napafter -Recurse | Unblock-File
```

**Git:** `git clone https://github.com/jamespotato/napafter` — no unblocking needed.

## Use

When you're done for the night and agents are still working:

```
.\arm.cmd
```

Leave that window open (it says so, loudly). napafter holds the PC awake while
any session works, then sleeps it after everything's been quiet for 10 minutes.
Wake the PC in the morning and your sessions are exactly where you left them —
sleep keeps RAM powered, so the processes survive.

**Run it in your own terminal, not an automation wrapper.** napafter enables the
Windows shutdown privilege at startup; a sandboxed/automation shell can run under
a restricted token that lacks it, and the sleep call will silently no-op (the
startup log warns you if so).

**Confirm it can actually sleep this machine — takes one second, sleeps nothing:**

```
.\arm.cmd -SelfTest
```

It prints a PASS/FAIL readiness check (shutdown privilege, sleep target, Claude
detection) and says READY or NOT READY. Run it in your own terminal before you
trust an overnight arm.

**First run: start with `-DryRun`** so you can watch its decisions before it can
ever sleep anything:

```
.\arm.cmd -DryRun -IdleMinutes 1 -PollSeconds 10
```

Once you trust what it's doing, drop `-DryRun` and the short timers.

**Arm it only when you're actually leaving.** If you stay at the PC watching a
video or sitting in a call without touching the keyboard, that looks idle after
10 minutes. (Running from an elevated window enables a media-player veto check
that protects most of these cases — napafter tells you at arm time whether it's
on.)

## How it decides "done"

A poll is quiet only when **every** active signal agrees, for a full
`IdleMinutes` of consecutive polls, plus one final re-check right before the
suspend call. There are four (the fourth is on by default; `-IgnoreScheduledWakeups`
drops it to three):

1. **Transcripts** — newest write under Claude's projects dir (sessions,
   subagents, workflow journals) is older than `IdleMinutes`.
2. **CPU** — total CPU across every claude process *and its child tree*
   (catches long silent builds/ffmpeg) is under threshold, no process churn.
3. **You** — no keyboard/mouse for `IdleMinutes`. It never sleeps the machine
   while you're using it.
4. **Scheduled wakeups** — sessions that armed a self-wakeup timer are idle *by
   design*; napafter waits them out.

**Fail-awake rule:** any error in any signal — locked file, vanished process,
denied read, scan failure — counts as ACTIVE, and the log says exactly why it's
staying awake. A wasted night of power beats a dead overnight batch, every time.

While armed it also holds a Windows keep-awake (re-asserted every poll), so your
power plan can't sleep the machine mid-work. If napafter crashes, the keep-awake
dies with it — it can never wedge your power management.

## After it sleeps

- **You wake it** (keyboard/mouse) → napafter notices fresh input and exits.
- **Something else wakes it** (Windows Update timer, network) → it re-arms and
  re-sleeps once quiet, so a 3 a.m. wake doesn't leave the PC on till morning.
- With `-DisableWakeTimers`, wake events are suppressed during sleep — on some
  hardware that means the keyboard won't wake it. **Use the power button;
  that's normal**, not a brick.

## Laptops

- **Modern Standby (S0) machines** — most 2020+ laptops — don't have real S3
  sleep; "sleep" there is a warm, network-alive standby that drains the battery
  and runs hot in a bag. napafter detects this and **refuses to arm** unless you
  pass `-Hibernate` (recommended there) or `-AllowModernStandby`.
- **Keep the lid open.** Closing it overrides the keep-awake and sleeps the PC
  mid-work (or set lid-close to *Do Nothing*).
- **On battery**, an overnight sleep can drain it and lose the in-RAM sessions —
  napafter warns and suggests AC or `-Hibernate`.

## Waiting out a usage limit (optional)

If you run big overnight jobs, your sessions may hit the usage limit and just sit
there until it resets at a fixed time. With `-WaitForLimitReset`, napafter reads
that reset time straight out of the transcript (`resets 10:30pm (…)`), naps the
PC through the wait instead of treating the blocked session as "done," and
schedules a Windows wake for a couple minutes after the reset — so the machine is
up and ready the moment the limit clears.

Add `-OnWake "<command>"` to auto-resume: napafter runs your command after the
wake-up. Point it at whatever restarts your work (a script, `claude --continue`
in a loop, etc.):

```
.\arm.cmd -WaitForLimitReset -OnWake "C:\path\resume-my-sessions.cmd"
```

Without `-OnWake` it just wakes and keeps watching (you resume manually). Notes:
scheduling the wake needs the rights to create a scheduled task (it warns and
naps without auto-wake if it can't); the reset time is read as your local clock;
and this is opt-in — plain `arm.cmd` ignores usage limits entirely.

## Is this safe?

Fair question for an unsigned script that can suspend your machine:

- **One readable file.** All of it is `napafter.ps1` — plain PowerShell,
  commented, no obfuscation, no downloads at runtime. Read it before running it.
- **No telemetry, no network.** It never phones home.
- **Almost entirely file *timestamps*, not contents** — the main idle signal is
  modification times under Claude's projects dir. The one exception: to detect a
  session that scheduled its own wake-up, it reads the last ~64 KB of recent
  session files looking for a `ScheduleWakeup` marker. It parses nothing else and
  keeps nothing.
- Windows APIs used: `SetThreadExecutionState` (keep-awake),
  `GetLastInputInfo` (idle time — *when* you last typed, never *what*),
  `SetSuspendState` (the sleep itself).
- Each release publishes its **SHA-256** and a VirusTotal scan link. SmartScreen
  will say "unknown publisher" — expected for an unsigned community tool; code
  signing is on the roadmap.

## Parameters

| Param | Default | Meaning |
|---|---|---|
| `-IdleMinutes` | 10 | All signals quiet this long before sleeping (1–1440) |
| `-PollSeconds` | 30 | Poll interval (5–3600) |
| `-CpuThresholdPct` | 5.0 | Claude tree CPU (% of one core) at/above = ACTIVE |
| `-CountdownSeconds` | 60 | Cancellable countdown (any key aborts); 0 = immediate |
| `-DryRun` | off | Decide but never sleep |
| `-Hibernate` | off | Hibernate instead of sleep (zero power; the right choice on laptops) |
| `-Once` | off | Exit after first sleep even on a non-user wake |
| `-IgnoreScheduledWakeups` | off | Don't wait for sessions' self-wakeup timers |
| `-WaitForLimitReset` | off | Nap through a usage-limit wait, wake at the reset |
| `-OnWake` | — | Command to run after a limit-reset wake (your resume hook) |
| `-AllowModernStandby` | off | Arm anyway on S0-only machines |
| `-DisableWakeTimers` | off | Suppress wake events during sleep (power-button wake) |
| `-Force` | off | Arm even with nothing detected to watch |
| `-ClaudeProcessName` | claude | Process name to watch (for shim setups) |
| `-ProjectsDir` | auto | Claude projects dir (honors `CLAUDE_CONFIG_DIR`) |
| `-Tray` | off | Run with a system-tray icon (color-coded status, right-click menu, balloon pop-ups) instead of a console window — use `tray.cmd` |
| `-SelfTest` | — | Non-destructive readiness check (privilege, sleep target, Claude detection); never sleeps |
| `-Status` | — | Print armed state + recent log, exit |
| `-Version` | — | Print version, exit |

## Troubleshooting / FAQ

- **"STARTUP GATE FAILED: no Windows-native Claude Code detected"** — you're
  running Claude in WSL, or via Codex/Cursor. napafter can't see those (see
  Scope). `-Force` arms on transcript+input signals alone, at your own risk.
- **Script blocked after downloading the zip** — that's Mark-of-the-Web. Run
  the `Unblock-File` line from Install, or use scoop/git instead.
- **It never sleeps** — read the log: every ACTIVE line names its reason. Find
  it at `%LOCALAPPDATA%\napafter\napafter.log`, or run `napafter.ps1 -Status`.
- **Keyboard won't wake the PC** — only happens with `-DisableWakeTimers`; use
  the power button.
- **A session was waiting on a permission prompt and it slept anyway** — a
  prompt-blocked session looks idle (it makes no progress either way). Resolve
  prompts before leaving; the arm banner reminds you.
- **Multi-user machines** — sleep affects every logged-on user; only the arming
  user's input is watched.
- **Updating** — disarm (close the window) before `scoop update`, then re-arm.
- **Uninstall** — `scoop uninstall napafter`, or just delete the folder. The
  only thing it leaves is the log dir at `%LOCALAPPDATA%\napafter`.
- **The name** — it naps your *PC* after the agents finish. The agents are
  never touched.

Tested against Claude Code v2.1.201 (transcript layout and process names are
undocumented internals; if a Claude update changes them, napafter's arm-time
check refuses rather than guessing — file an issue and I'll ship a fix).

## License

MIT — see [LICENSE](LICENSE).
