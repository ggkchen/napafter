# Changelog

All notable changes to napafter. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning: [SemVer](https://semver.org/).

## [1.0.0] - 2026-07-06

First public release.

### Added
- Four-signal idle detection: transcript mtimes, claude process-tree CPU,
  user input (GetLastInputInfo), pending ScheduleWakeup timers.
- Enables SeShutdownPrivilege at startup (SetSuspendState no-ops without it);
  logs a diagnostic if a restricted token blocks it.
- Locale-independent Modern-Standby / hibernate detection via the registry
  (`Power\CsEnabled` / `HibernateEnabled`) instead of parsing localized
  `powercfg /a` text.
- Fail-awake rule: every signal error counts as ACTIVE, with the reason logged.
- Keep-awake held and re-asserted every poll while sessions work.
- Cancellable countdown + full re-check before every suspend; foreign
  power-request veto (elevated runs).
- Re-arm after non-user wakes; exit on user wake.
- Startup gates: Modern-Standby refusal (`-AllowModernStandby` / `-Hibernate`),
  nothing-to-watch canary (`-Force`), legacy-instance mutex check, FullLanguage
  + projects-dir + power-capability checks.
- Laptop advisories: lid-close, battery drain, DC power.
- `-Tray` (via `tray.cmd`): optional system-tray icon - color-coded status
  (green working / yellow counting down / blue asleep / red stopped), right-click
  menu (open log, disarm), balloon pop-ups on sleep and wake. No console window
  to keep open. The watcher runs unchanged underneath.
- `-SelfTest`: non-destructive readiness check (privilege, sleep target, Claude
  detection) that verifies the machine can sleep without sleeping it.
- `-WaitForLimitReset` + `-OnWake`: when a session is blocked on a usage limit
  (HTTP 429), nap through the wait and schedule a Windows wake at the parsed
  reset time, optionally running a resume command on wake.
- `-Status`, `-Version`, `-ClaudeProcessName`, `-ProjectsDir`
  (honors `CLAUDE_CONFIG_DIR`), `-DisableWakeTimers` (off by default).
- Log at `%LOCALAPPDATA%\napafter\napafter.log` (5 MB rotation).

[1.0.0]: https://github.com/jamespotato/napafter/releases/tag/v1.0.0
