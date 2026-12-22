# Keep awake & Closed-lid mode

Kouen automatically keeps your Mac awake while AI agents, subagents, headless `claude` runs, active PTY commands, or OSC 9;4 progress indicators are running—and optionally while the laptop lid is closed—without requiring Terminal commands.

## Architecture

1. **`KouenDaemon` (`DaemonAwakeCoordinator`)**:
   - Evaluates active workloads directly in the daemon (`tab.agent`, `tab.paneAgents`, `tab.subagents`, `ClaudeCodeHarness` runs, non-shell `surfaceCommands` (so an idle agent CLI or `claude rc` left open in a pane counts as work), manual timers, and GUI OSC 9;4 transient hints with a 20s TTL).
   - Survives GUI `AppIdleThrottle` suspension on lid close and GUI quits.
   - Holds `IOPMAssertionTypePreventUserIdleSystemSleep` and maintains a monotonic-clock lease (`CLOCK_MONOTONIC_RAW`, 60s TTL renewed every 20s, 5s trailing debounce after work finishes).
   - When a guard drops the lease while the lid is already closed, asks macOS to sleep (`IOPMSleepSystem`) and retries while the kernel refuses. Clearing `SleepDisabled` alone does not make the kernel look at the lid again.
   - Also checks on a wall-clock timer, so the few seconds of a self-wake are enough to take the lease back.
2. **`KouenSleepHelper` (Single-authority root LaunchDaemon)**:
   - Listens on `/var/run/kouen-sleep-helper.sock` and validates peers via `LOCAL_PEERCRED`, `LOCAL_PEERPID`, executable path (`Kouen`, `KouenDaemon`, `kouen-cli`), and code signature when signed.
   - Binds each lease to `(peerPID, pbi_start_tvsec, pbi_start_tvusec)` and runs a 5-second watchdog:
     - Revokes leases if the owning process dies or its PID is reused (`<= 10s` recovery after `kill -9`).
     - Reconciles `IOPMrootDomain` `SleepDisabled` drift within `5s`.
     - Forces emergency `disablesleep 0` reset if macOS reaches `.critical` thermal pressure.
3. **`SystemSafetyMonitor`**:
   - **Thermal cutoff**: defaults to `.serious` with a continuous `60s` cooldown before resuming closed-lid awake. Time spent asleep counts toward the cooldown, so work can resume with the lid still closed once the Mac has cooled; how soon depends on when macOS wakes it.
   - **Battery floor**: defaults to `20%` (`+3%` hysteresis to resume at `23%`) and optional AC-only toggle. Desktop Macs without a battery are never blocked.
4. **External AI GUI apps**:
   - `Claude`, `VS Code`, `Cursor`, `ChatGPT`, `Codex`, `Antigravity`, `Zed`, `Windsurf`, `OpenMausBot` hold **idle-sleep only** by default; closed-lid awake for external AI apps is opt-in in Settings.
   - Apps are matched by bundle ID prefix or exact name. Only whether the app is open is checked, not whether it is working.

## Verified on hardware

- 2026-12-22, v4.30.10, on battery: lid closed for 4 minutes 9 seconds with agents open, no system sleep in `pmset -g log`.
- Not yet tried: the battery floor, and a heat, sleep and resume cycle. Both are covered by tests only.

## Zero-Terminal Setup (UI)

- **Menu bar (`K`)**: click **Enable Closed-Lid Awake…** (or open **Settings → Advanced → Keep Awake & Closed-Lid**).
- Signed `com.vit129.kouen` builds register `KouenSleepHelper` via `SMAppService.daemon` (approve once in **System Settings → General → Login Items**).
- Local ad-hoc / unsigned builds automatically fall back to a one-click GUI administrator prompt that installs the helper and removes any legacy `kouen-pmset` / `sudoers.d/kouen-pmset` files.

## Manual CLI / Emergency Recovery

```bash
Scripts/closed-lid-helper.sh status            # check socket, helper & SleepDisabled state
sudo Scripts/closed-lid-helper.sh uninstall    # remove helper + restore normal sleep
sudo pmset -a disablesleep 0                   # emergency immediate kernel reset
```
