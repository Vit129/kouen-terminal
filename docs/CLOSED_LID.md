# Keep awake & Closed-lid mode

Kouen automatically keeps your Mac awake while AI agents, subagents, headless `claude` runs, active PTY commands, or OSC 9;4 progress indicators are running—and optionally while the laptop lid is closed—without requiring Terminal commands.

## Architecture

1. **`KouenDaemon` (`DaemonAwakeCoordinator`)**:
   - Evaluates active workloads directly in the daemon (`tab.agent`, `tab.paneAgents`, `tab.subagents`, `ClaudeCodeHarness` runs, non-shell `surfaceCommands`, manual timers, and GUI OSC 9;4 transient hints with a 20s TTL).
   - Survives GUI `AppIdleThrottle` suspension on lid close and GUI quits.
   - Holds `IOPMAssertionTypePreventUserIdleSystemSleep` and maintains a monotonic-clock lease (`CLOCK_MONOTONIC_RAW`, 60s TTL renewed every 20s, 5s trailing debounce after work finishes).
2. **`KouenSleepHelper` (Single-authority root LaunchDaemon)**:
   - Listens on `/var/run/kouen-sleep-helper.sock` and validates peers via `LOCAL_PEERCRED`, `LOCAL_PEERPID`, executable path (`Kouen`, `KouenDaemon`, `kouen-cli`), and code signature when signed.
   - Binds each lease to `(peerPID, pbi_start_tvsec, pbi_start_tvusec)` and runs a 5-second watchdog:
     - Revokes leases if the owning process dies or its PID is reused (`<= 10s` recovery after `kill -9`).
     - Reconciles `IOPMrootDomain` `SleepDisabled` drift within `5s`.
     - Forces emergency `disablesleep 0` reset if macOS reaches `.critical` thermal pressure.
3. **`SystemSafetyMonitor`**:
   - **Thermal cutoff**: defaults to `.serious` with a continuous `60s` cooldown before resuming closed-lid awake.
   - **Battery floor**: defaults to `20%` (`+3%` hysteresis to resume at `23%`) and optional AC-only toggle. Desktop Macs without a battery are never blocked.
4. **External AI GUI apps**:
   - `Claude`, `VS Code`, `Cursor`, `ChatGPT`, `Codex`, `Antigravity`, `Zed`, `Windsurf`, `OpenMausBot` hold **idle-sleep only** by default; closed-lid awake for external AI apps is opt-in in Settings.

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
