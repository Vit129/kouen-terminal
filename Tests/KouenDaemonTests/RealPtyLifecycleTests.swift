import XCTest
@testable import KouenCore
@testable import KouenDaemonCore

/// Exercises the real `forkpty(3)` lifecycle with a `/bin/sh` child. These run actual
/// I/O, so timeouts are generous; they assume a normal macOS dev/runner environment.
final class RealPtyLifecycleTests: XCTestCase {
    override func setUpWithError() throws {
        try skipUnlessLiveDaemonTests()
    }

    private func makePty() throws -> RealPty {
        let pty = try RealPty(
            id: UUID().uuidString,
            cwd: NSTemporaryDirectory(),
            shell: "/bin/sh",
            rows: 24,
            cols: 80,
            scrollbackBytes: 64 * 1024
        )
        pty.start() // reading/exit-watching is now owner-initiated (deferred from init)
        return pty
    }

    func testOutputReachesSubscriberAndScrollback() throws {
        let pty = try makePty()
        defer { pty.close() }

        let marker = "KOUEN_PTY_MARKER"
        let received = expectation(description: "subscriber saw marker")
        received.assertForOverFulfill = false
        let accumulator = OutputAccumulator()
        _ = pty.subscribe { data, _ in
            if accumulator.appendAndContains(String(decoding: data, as: UTF8.self), marker: marker) {
                received.fulfill()
            }
        }

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            pty.write("echo \(marker)\n")
        }
        wait(for: [received], timeout: 8)
        XCTAssertTrue(pty.replay(fromSequence: nil).contains(marker), "scrollback should retain output")
    }

    func testOnExitFiresWhenShellExits() throws {
        let pty = try makePty()
        let exited = expectation(description: "child exited")
        pty.onExit = { _ in exited.fulfill() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            pty.write("exit\n")
        }
        wait(for: [exited], timeout: 8)
    }

    /// The decoded child exit status reaches `onExit` (best-effort: the EOF path reaps with
    /// WNOHANG when it wins the race against the waitpid watcher) so the daemon can record
    /// it on a retained dead pane (`remain-on-exit` → `Tab.exitStatus`).
    func testOnExitCarriesExitStatus() throws {
        let pty = try makePty()
        let exited = expectation(description: "child exited")
        let status = AtomicBox<Int32>()
        pty.onExit = { code in
            status.set(code)
            exited.fulfill()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            pty.write("exit 3\n")
        }
        wait(for: [exited], timeout: 8)
        XCTAssertEqual(status.value, 3, "decoded exit code must reach onExit")
    }

    func testCloseIsIdempotent() throws {
        let pty = try makePty()
        pty.close()
        pty.close() // must not crash or hang on a second close
    }

    /// Respawn must NOT fire `onExit` (it's a replace, not a death) and must keep the
    /// surface streaming. Regression test for the generation race where the old
    /// child's exit-watcher ran `close()` against the freshly respawned shell.
    func testRespawnDoesNotFireExitAndKeepsStreaming() throws {
        let pty = try makePty()
        defer { pty.close() }
        let exits = AtomicCounter()
        pty.onExit = { _ in exits.increment() }

        Thread.sleep(forTimeInterval: 0.3) // let the first shell come up
        pty.respawn(clearHistory: true)

        let marker = "RESPAWN_OK_MARKER"
        let received = expectation(description: "post-respawn output reaches subscriber")
        received.assertForOverFulfill = false
        let acc = OutputAccumulator()
        _ = pty.subscribe { data, _ in
            if acc.appendAndContains(String(decoding: data, as: UTF8.self), marker: marker) {
                received.fulfill()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { pty.write("echo \(marker)\n") }
        wait(for: [received], timeout: 8)

        // The old child's SIGTERM death must not have surfaced as an exit event.
        XCTAssertEqual(exits.value, 0, "respawn must not fire onExit for the replaced shell")
    }

    /// A child that traps (ignores) SIGTERM+SIGHUP would leave `watchForExit`'s blocking
    /// `waitpid(pid, …, 0)` stuck forever, leaking that thread for the daemon's lifetime.
    /// `close()` must escalate to SIGKILL after its grace and the child must be reaped.
    func testCloseEscalatesToSIGKILLForTermIgnoringChild() throws {
        let pty = try makePty()
        // Make the shell itself ignore TERM+HUP, then block — only SIGKILL can take it down.
        let armed = expectation(description: "trap armed")
        armed.assertForOverFulfill = false
        let acc = OutputAccumulator()
        _ = pty.subscribe { data, _ in
            if acc.appendAndContains(String(decoding: data, as: UTF8.self), marker: "TRAP_ARMED") {
                armed.fulfill()
            }
        }
        Thread.sleep(forTimeInterval: 0.3) // let the shell come up
        pty.write("trap '' TERM HUP; echo TRAP_ARMED; while true; do sleep 1; done\n")
        wait(for: [armed], timeout: 8)

        let childPID = pty.childPIDForTesting
        XCTAssertGreaterThan(childPID, 0)
        // Sanity: a plain SIGTERM does NOT kill this child.
        kill(childPID, SIGTERM)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(kill(childPID, 0), 0, "the trapping child must survive SIGTERM")

        pty.close() // sends SIGTERM (ignored) then schedules SIGKILL after the ~2.5s grace

        // Within grace + epsilon the escalation must have killed and reaped the child.
        let deadline = Date().addingTimeInterval(5.0)
        var gone = false
        while Date() < deadline {
            if kill(childPID, 0) != 0 { gone = true; break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(gone, "SIGKILL escalation must reap a TERM-ignoring child within the grace window")
    }

    /// `respawn()` against a TERM-ignoring old child must still escalate to SIGKILL for the old
    /// shell AND keep the surface streaming the freshly spawned one.
    func testRespawnEscalatesOldChildAndKeepsStreaming() throws {
        let pty = try makePty()
        defer { pty.close() }
        let armed = expectation(description: "trap armed")
        armed.assertForOverFulfill = false
        let acc = OutputAccumulator()
        let sub1 = pty.subscribe { data, _ in
            if acc.appendAndContains(String(decoding: data, as: UTF8.self), marker: "TRAP_ARMED") {
                armed.fulfill()
            }
        }
        Thread.sleep(forTimeInterval: 0.3)
        pty.write("trap '' TERM HUP; echo TRAP_ARMED; while true; do sleep 1; done\n")
        wait(for: [armed], timeout: 8)

        let oldPID = pty.childPIDForTesting
        XCTAssertGreaterThan(oldPID, 0)
        _ = sub1 // keep the first subscription alive until here

        pty.respawn(clearHistory: true) // SIGTERM (ignored) the old shell, spawn a fresh one

        // The fresh shell streams.
        let marker = "RESPAWN_AFTER_KILL"
        let received = expectation(description: "post-respawn output reaches subscriber")
        received.assertForOverFulfill = false
        let acc2 = OutputAccumulator()
        _ = pty.subscribe { data, _ in
            if acc2.appendAndContains(String(decoding: data, as: UTF8.self), marker: marker) {
                received.fulfill()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { pty.write("echo \(marker)\n") }
        wait(for: [received], timeout: 8)

        // The old, TERM-ignoring shell must be reaped by the SIGKILL escalation.
        let deadline = Date().addingTimeInterval(5.0)
        var gone = false
        while Date() < deadline {
            if kill(oldPID, 0) != 0 { gone = true; break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(gone, "respawn's SIGKILL escalation must reap the TERM-ignoring old shell")
    }

    /// `refreshSurfaceMetadata` probes cwd off-lock and only commits when the surface's CURRENT
    /// child PID still matches the one it probed. This pins the seam that fix relies on: a respawn
    /// swaps `childPID`, so a PID captured by `probeWorkingDirectory()` before the respawn no longer
    /// equals `currentChildPID` after it — and the registry would (correctly) skip committing the
    /// OLD child's cwd for the NEW child.
    func testProbedPIDGoesStaleAcrossRespawn() throws {
        let pty = try makePty()
        defer { pty.close() }
        Thread.sleep(forTimeInterval: 0.3) // let the first shell come up

        let probe = try XCTUnwrap(pty.probeWorkingDirectory(), "live shell must report a cwd + PID")
        XCTAssertGreaterThan(probe.pid, 0)
        XCTAssertEqual(probe.pid, pty.currentChildPID, "the probed PID is the live child before respawn")

        pty.respawn(clearHistory: true) // swaps childPID to the freshly spawned shell

        // Wait for the new child to be installed (respawn is async w.r.t. the spawn completing).
        let deadline = Date().addingTimeInterval(5.0)
        var newPID = pty.currentChildPID
        while (newPID <= 0 || newPID == probe.pid), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
            newPID = pty.currentChildPID
        }
        XCTAssertGreaterThan(newPID, 0, "respawn must install a new child")
        XCTAssertNotEqual(newPID, probe.pid,
                          "the pre-respawn probe PID must no longer match the live child — the registry's "
                          + "`currentChildPID == entry.pid` guard then skips committing a stale cwd")
    }

    /// A foreground subprocess that cd's into another directory must NOT hijack the session's
    /// reported cwd. A session maps 1:1 to a worktree, so `probeWorkingDirectory()` reports the
    /// shell's own cwd — never a descendant's. Regression: a build copying to /Applications or a
    /// sub-build in /tmp used to make the tab pill, git panel, and file tree jump to the wrong tree.
    func testProbeReportsShellCwdNotForegroundChild() throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
        let dirA = base.appendingPathComponent("kouen-shell-\(UUID().uuidString)")
        let dirB = base.appendingPathComponent("kouen-child-\(UUID().uuidString)")
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dirA); try? fm.removeItem(at: dirB) }
        // proc cwd is canonical (/var → /private/var); resolvingSymlinksInPath is unreliable
        // for /var on macOS, so canonicalize with realpath(3) to match the probe's output.
        func canonical(_ path: String) -> String {
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
            return realpath(path, &buf) != nil ? String(cString: buf) : path
        }
        let realA = canonical(dirA.path)
        let realB = canonical(dirB.path)

        let pty = try RealPty(
            id: UUID().uuidString, cwd: dirA.path, shell: "/bin/sh",
            rows: 24, cols: 80, scrollbackBytes: 64 * 1024
        )
        pty.start()
        defer { pty.close() }
        Thread.sleep(forTimeInterval: 0.3) // let the shell come up in dirA

        let initial = try XCTUnwrap(pty.probeWorkingDirectory(), "live shell must report a cwd")
        XCTAssertEqual(initial.cwd, realA, "shell should start in dirA")

        // A foreground subshell cd's into dirB and blocks; the interactive shell stays in dirA.
        pty.write("(cd \(dirB.path) && sleep 3)\n")
        Thread.sleep(forTimeInterval: 1.0) // subshell is now the foreground descendant, sitting in dirB

        let during = try XCTUnwrap(pty.probeWorkingDirectory(), "shell must still report a cwd")
        XCTAssertEqual(during.cwd, realA,
                       "a foreground subprocess in another dir must not change the session's cwd")
        XCTAssertNotEqual(during.cwd, realB, "cwd must not bleed from the descendant")
    }

    /// Hammer write/resize concurrently with a respawn; the generation-guarded
    /// lifecycle must neither crash nor double-free.
    func testRespawnUnderConcurrentIODoesNotCrash() throws {
        let pty = try makePty()
        defer { pty.close() }
        let group = DispatchGroup()
        for i in 0 ..< 50 {
            group.enter()
            DispatchQueue.global().async {
                pty.write("echo \(i)\n")
                pty.resize(rows: UInt16(20 + (i % 8)), cols: UInt16(80 + (i % 8)))
                group.leave()
            }
        }
        group.enter()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            pty.respawn(clearHistory: false)
            group.leave()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 8), .success)
    }

    /// Agent Swarm Core Slice 3: OSC 26 is only parsed client-side today
    /// (`TerminalEmulator.handleAgentStatus`, driving the GUI's approval-bar UI) — a headless
    /// surface has no GUI to run that parse in. This proves the daemon-side scan added to
    /// `RealPty.handleOutput` updates `AgentDetector`'s daemon-process copy on its own, with
    /// nothing subscribed and no GUI in the picture.
    func testOSC26AgentStatusUpdatesAgentDetectorWithoutAnyGUIAttachment() throws {
        let pty = try makePty()
        defer {
            pty.close()
            AgentDetector.unregisterRootPID(forSurfaceKey: pty.id)
        }

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            pty.write("printf '\\033]26;identity=claude-code;status=working\\007'\n")
        }

        let deadline = Date().addingTimeInterval(8)
        var snapshot: AgentSnapshot?
        while Date() < deadline {
            snapshot = AgentDetector.snapshot(forSurfaceKey: pty.id)
            if snapshot?.activity == .working { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertEqual(snapshot?.activity, .working)
        XCTAssertEqual(snapshot?.kind, .claudeCode)
    }

    /// A sequence split across two separate PTY read chunks must still be detected — the
    /// scan buffer has to survive across `handleOutput` calls, not just within one. One shell
    /// command with a `sleep` between its two `printf`s (rather than two separate commands)
    /// keeps everything else about the byte stream identical apart from the read-timing gap —
    /// no intervening echo/prompt noise to corrupt the payload.
    func testOSC26AgentStatusSplitAcrossWritesIsStillDetected() throws {
        let pty = try makePty()
        defer {
            pty.close()
            AgentDetector.unregisterRootPID(forSurfaceKey: pty.id)
        }

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            pty.write("printf '\\033]26;identity=codex;stat'; sleep 0.3; printf 'us=awaiting\\007'\n")
        }

        let deadline = Date().addingTimeInterval(8)
        var snapshot: AgentSnapshot?
        while Date() < deadline {
            snapshot = AgentDetector.snapshot(forSurfaceKey: pty.id)
            if snapshot?.activity == .awaiting { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertEqual(snapshot?.activity, .awaiting)
        XCTAssertEqual(snapshot?.kind, .codex)
    }

    /// An agent `cd`s into its own worktree while the pane's shell keeps its cwd at the repo
    /// root — the shell-only probe can't see that, so `probeForegroundCwd` must report the
    /// foreground job's cwd (which `newSplit` inherits). Regression guard for ⌘D opening the
    /// new pane on 'main' instead of the agent's branch.
    func testProbeForegroundCwdTracksForegroundJobNotShell() throws {
        let pty = try makePty()
        defer { pty.close() }

        let worktree = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kouen-fg-worktree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktree) }

        // Idle shell owns the foreground: nothing downstream to inherit.
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertNil(pty.probeForegroundCwd(), "idle shell must not report a descendant cwd")

        // Run a foreground job that cds into the fake worktree and blocks. Launched via a
        // child `sh -c` so the *shell's own* cwd stays put — exactly the agent-vs-shell split.
        let started = expectation(description: "foreground job started")
        started.assertForOverFulfill = false
        let acc = OutputAccumulator()
        _ = pty.subscribe { data, _ in
            if acc.appendAndContains(String(decoding: data, as: UTF8.self), marker: "FG_JOB_UP") {
                started.fulfill()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            pty.write("/bin/sh -c 'cd \(worktree.path) && echo FG_JOB_UP && sleep 30'\n")
        }
        wait(for: [started], timeout: 8)

        // `proc_pidinfo` returns the symlink-resolved `/private/var/...`; compare canonically.
        func canonical(_ path: String?) -> String? {
            guard let path, path.hasPrefix("/private/") else { return path }
            return String(path.dropFirst("/private".count))
        }

        let deadline = Date().addingTimeInterval(5)
        var foregroundCwd: String?
        while Date() < deadline {
            foregroundCwd = pty.probeForegroundCwd()?.cwd
            if canonical(foregroundCwd) == worktree.path { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertEqual(canonical(foregroundCwd), worktree.path,
                       "foreground job cwd must be discoverable")
        XCTAssertNotEqual(canonical(pty.currentWorkingDirectory()), worktree.path,
                          "shell's own cwd must stay put while the agent works elsewhere")
    }

    /// A descendant that calls `setsid()` and ignores `SIGHUP` (e.g. Playwright/Chromium or a
    /// `nohup` worker) survives master-fd close and PGID SIGHUP. `RealPty.close()` must walk the
    /// `ppid` tree and terminate it with `SIGTERM` (and escalate to `SIGKILL` if it traps `SIGTERM`).
    func testCloseKillsDescendantInSeparateSessionIgnoringHUPAndTERM() throws {
        let pty = try makePty()

        let pidFile = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kouen-gc-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }

        // Spawn a grandchild in its own session (`setsid`) that ignores SIGHUP + SIGTERM,
        // so only the full descendant-tree SIGTERM->SIGKILL escalation can reap it.
        let perlCmd = "/usr/bin/perl -MPOSIX=setsid -e 'setsid(); $SIG{HUP}=\"IGNORE\"; $SIG{TERM}=\"IGNORE\"; open(my $f, \">\", \"\(pidFile.path)\") or die; print $f $$; close($f); sleep 60' &\n"
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            pty.write(perlCmd)
        }

        // Wait for the grandchild PID file to appear.
        var gcPID: pid_t = 0
        let spawnDeadline = Date().addingTimeInterval(6)
        while Date() < spawnDeadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int32(text), parsed > 1 {
                gcPID = parsed
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertGreaterThan(gcPID, 1, "grandchild process should have started")
        defer { if gcPID > 1 { _ = kill(gcPID, SIGKILL) } }
        XCTAssertEqual(kill(gcPID, 0), 0, "grandchild should be alive before pty.close()")

        // Give the grandchild a moment to settle into its own session before closing.
        Thread.sleep(forTimeInterval: 0.15)
        pty.close()

        // Wait past killGrace (2.5s) for SIGKILL escalation to terminate the TERM-ignoring grandchild.
        let killDeadline = Date().addingTimeInterval(6)
        var stillAlive = true
        while Date() < killDeadline {
            if kill(gcPID, 0) != 0 {
                stillAlive = false
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertFalse(stillAlive, "setsid+SIGHUP/SIGTERM-ignoring grandchild must be killed on pty.close()")
    }

    /// A grandchild that double-forks (`setsid` + intermediate parents exit, so `ppid == 1`)
    /// is invisible to a `ppid` tree walk once reparented. As long as it stayed in the tree for
    /// at least one continuous tracking tick (`RealPty.descendantTrackingInterval`), `RealPty.close()`
    /// must still find and kill it from `rememberedDescendants`.
    /// Known limit: a process that daemonizes faster than one tracking tick is not tracked.
    func testCloseKillsDoubleForkedDaemonizedGrandchildReparentedToLaunchd() throws {
        let pty = try makePty()

        let pidFile = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kouen-doublefork-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }

        let holdSeconds = String(format: "%.2f", RealPty.descendantTrackingInterval + 0.4)
        let perlCmd = "/usr/bin/perl -MPOSIX=setsid -e 'my $c = fork(); if ($c) { select(undef, undef, undef, \(holdSeconds)); exit 0; } setsid(); my $g = fork(); if ($g) { select(undef, undef, undef, \(holdSeconds)); exit 0; } open(my $f, \">\", \"\(pidFile.path)\") or die; print $f $$; close($f); sleep 60' &\n"
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            pty.write(perlCmd)
        }

        var gcPID: pid_t = 0
        let spawnDeadline = Date().addingTimeInterval(6)
        while Date() < spawnDeadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int32(text), parsed > 1 {
                gcPID = parsed
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertGreaterThan(gcPID, 1, "double-forked grandchild should have started")
        defer { if gcPID > 1 { _ = kill(gcPID, SIGKILL) } }
        XCTAssertEqual(kill(gcPID, 0), 0, "double-forked grandchild should be alive before pty.close()")

        // Wait for the intermediate parents to exit (after one tracking tick) so ppid == 1.
        let reparentDeadline = Date().addingTimeInterval(RealPty.descendantTrackingInterval + 3.0)
        while Date() < reparentDeadline, ProcessScan.parentPID(gcPID) != 1 {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertEqual(ProcessScan.parentPID(gcPID), 1, "double-forked grandchild should be reparented to launchd (ppid=1)")

        pty.close()

        let killDeadline = Date().addingTimeInterval(6)
        var stillAlive = true
        while Date() < killDeadline {
            if kill(gcPID, 0) != 0 {
                stillAlive = false
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertFalse(stillAlive, "tracked double-forked grandchild must be killed on pty.close()")
    }

    /// An unrelated process (not a descendant of the PTY) must survive `RealPty.close()`.
    func testCloseDoesNotKillProcessWithoutSurfaceMarker() throws {
        let pty = try makePty()

        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["60"]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "KOUEN_SURFACE")
        unrelated.environment = env
        try unrelated.run()
        let unrelatedPID = unrelated.processIdentifier
        defer {
            if unrelated.isRunning {
                unrelated.terminate()
            }
        }
        XCTAssertEqual(kill(unrelatedPID, 0), 0, "unrelated process should be alive")

        pty.close()
        // Wait past killGrace (2.5s) to ensure escalation also leaves the unmarked process alone.
        Thread.sleep(forTimeInterval: 3.0)
        XCTAssertEqual(kill(unrelatedPID, 0), 0, "process without KOUEN_SURFACE marker must survive pty.close()")
    }
}
