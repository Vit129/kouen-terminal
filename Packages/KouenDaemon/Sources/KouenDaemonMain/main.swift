#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import KouenCore
import KouenDaemonCore

// MARK: - Logging

/// Append a line to `~/Library/Application Support/Kouen/logs/daemon.log` and
/// (best-effort) duplicate to stderr when stderr is not already redirected to `daemon.log`.
@Sendable
func daemonLog(_ message: String) {
    DaemonLogger.shared.log(message)
}

// MARK: - PID file

private func writePIDFile() {
    try? KouenPaths.ensureDirectories()
    let pidString = "\(getpid())\n"
    try? pidString.write(to: KouenPaths.daemonPIDURL, atomically: true, encoding: .utf8)
}

/// Unconditional removal — used when reclaiming a *stale/foreign* PID file
/// (`detectStaleInstance`), where the file by design isn't ours to own-check.
private func removeForeignPIDFile() {
    try? FileManager.default.removeItem(at: KouenPaths.daemonPIDURL)
}

/// Owner-checked removal — only deletes the file if it still records *our* PID.
/// Guards the bind-race where a losing daemon's `catch`/`atexit` cleanup must not
/// delete the winner's freshly written PID file.
private func removePIDFile() {
    DaemonLifecycle.removeOwnedPIDFile(at: KouenPaths.daemonPIDURL, ownPID: getpid())
}

// MARK: - Signal handling

/// Install handlers for orderly shutdown (SIGTERM, SIGINT), config reload (SIGHUP),
/// and runtime stats dump (SIGUSR1). DispatchSource is used because POSIX
/// `signal(2)` handlers may only call async-signal-safe functions and we want to
/// touch Swift state (the server, the log) on shutdown.
private func installSignalHandlers(server: DaemonServer, shutdown: @escaping @Sendable () -> Void) {
    func install(_ signo: Int32, _ handler: @escaping @Sendable () -> Void) {
        signal(signo, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: signo, queue: .global())
        source.setEventHandler(handler: handler)
        source.resume()
        // Retain the source so it stays alive for the process lifetime.
        signalSources.append(source)
    }
    install(SIGTERM) {
        daemonLog("received SIGTERM — graceful shutdown")
        shutdown()
    }
    install(SIGINT) {
        daemonLog("received SIGINT — graceful shutdown")
        shutdown()
    }
    install(SIGHUP) {
        daemonLog("received SIGHUP — reloading agent table")
        // Agent table is loaded on each scan tick; no further action needed today.
        // settings.json / keybindings.json reload land in later phases.
    }
    install(SIGUSR1) {
        let telemetry = server.registry.surfaceTelemetry
        daemonLog("stats: surfaces=\(telemetry.surfaceCount) scrollback=\(telemetry.scrollbackBytes)B")
        daemonLog(server.registry.metrics.summary())
    }
}

/// DispatchSource holders must outlive their registration; the array keeps them alive.
nonisolated(unsafe) private var signalSources: [DispatchSourceSignal] = []

/// Logs an early warning when open fds approach the limit (see `FDWatchdog`).
private let fdWatchdog = FDWatchdog()

// MARK: - Stale instance handling

/// If a previous daemon left a PID file behind and that PID is no longer a live
/// KouenDaemon, remove it before we start. If a live daemon owns the PID, exit with
/// a clear message — two daemons sharing a socket would corrupt the snapshot store.
///
/// The identity check matters: after `kill -9` the PID file survives, and macOS can
/// recycle the freed PID to an unrelated process. A bare `kill(pid, 0)` liveness probe
/// then false-positives, making the fresh daemon `exit(1)` with nothing listening and
/// the `KeepAlive` supervisor thrashing. We only refuse when the live PID is actually a
/// KouenDaemon binary; `DaemonServer.start()`'s socket ping is the authoritative guard.
private func detectStaleInstance() {
    guard FileManager.default.fileExists(atPath: KouenPaths.daemonPIDURL.path) else { return }
    guard let raw = try? String(contentsOf: KouenPaths.daemonPIDURL, encoding: .utf8),
          let priorPID = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    else {
        removeForeignPIDFile()
        return
    }
    switch DaemonLifecycle.priorInstanceDecision(
        priorPID: priorPID,
        ownPID: getpid(),
        isAlive: DaemonLifecycle.processIsAlive,
        executablePath: DaemonLifecycle.executablePath
    ) {
    case .proceed:
        return
    case .refuse:
        daemonLog("another KouenDaemon (pid \(priorPID)) is already running — refusing to start")
        exit(1)
    case .stale:
        daemonLog("removing stale PID file from pid \(priorPID)")
        removeForeignPIDFile()
    }
}

// MARK: - Bootstrap

detectStaleInstance()
writePIDFile()
daemonLog("KouenDaemon starting (KOUEN_HOME=\(KouenPaths.applicationSupport.path))")

// Ignore SIGPIPE process-wide: a PTY master or socket write that races a closing peer would
// otherwise kill the daemon. macOS additionally sets SO_NOSIGPIPE per socket fd; this covers the
// PTY masters (which can't use that option) and is the only protection on Linux.
ignoreSIGPIPE()

let server = DaemonServer(enableVersionBanner: true, log: daemonLog)
nonisolated(unsafe) var hasShutDown = false
let shutdownLock = NSLock()

let shutdown: @Sendable () -> Void = {
    shutdownLock.lock()
    let already = hasShutDown
    hasShutDown = true
    shutdownLock.unlock()
    guard !already else { return }
    server.stop()
    removePIDFile()
    daemonLog("KouenDaemon stopped")
    exit(0)
}

installSignalHandlers(server: server, shutdown: shutdown)
atexit { removePIDFile() }

do {
    try server.start()
    BinaryRefresher.purgeRetiredDaemons()
    server.awakeCoordinator.start()
    AgentScanner.shared.start(registry: server.registry)
    AutomationScheduler.shared.start(registry: server.registry)
    AgentRemoteControlDaemonService.shared.startConfiguredDaemons(log: daemonLog)
    fdWatchdog.start(log: daemonLog)
    daemonLog("KouenDaemon ready (socket=\(KouenPaths.socketURL.path))")

    server.runLoop()
} catch {
    daemonLog("KouenDaemon failed: \(error)")
    removePIDFile()
    exit(1)
}
