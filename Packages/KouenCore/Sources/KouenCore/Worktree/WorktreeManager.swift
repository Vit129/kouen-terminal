import Foundation

/// Manages git worktree lifecycle for session isolation.
/// Each isolated session gets its own worktree so it can have an independent HEAD/branch.
public struct WorktreeManager: Sendable {
    /// Directory name inside the repo root where Kouen-managed worktrees live.
    public static let worktreeDir = ".kouen-worktrees"

    /// Branch names treated as "the shared trunk, not a feature branch" — a tab sitting directly
    /// on one of these (no worktree isolation) is exactly the case `WorktreeAutoIsolateService`
    /// auto-isolates away from, and the case `SurfaceRegistry`'s Main Branch Guard (P46 Phase 3)
    /// blocks an automation write on. Shared here (`KouenCore`) since both callers live in
    /// different targets (`KouenApp`, `KouenDaemon`) that can't see each other's constants.
    public static let protectedBranches: Set<String> = ["main", "master", "develop"]

    /// Info about an existing worktree.
    public struct WorktreeInfo: Sendable, Equatable {
        public let path: String
        public let branch: String?
        public let head: String  // commit SHA
        public let bare: Bool
        public let baseBranch: String?

        public init(path: String, branch: String?, head: String, bare: Bool, baseBranch: String? = nil) {
            self.path = path
            self.branch = branch
            self.head = head
            self.bare = bare
            self.baseBranch = baseBranch
        }
    }

    /// Divergence between a branch and its base branch.
    public struct Divergence: Sendable, Equatable {
        public let ahead: Int
        public let behind: Int

        public init(ahead: Int, behind: Int) {
            self.ahead = ahead
            self.behind = behind
        }
    }

    nonisolated(unsafe) private static var _scanGeneration: Int = 0
    private static let generationLock = NSLock()

    /// Monotonic generation counter bumped whenever worktrees are created or removed.
    public static var scanGeneration: Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        return _scanGeneration
    }

    public static func bumpScanGeneration() {
        generationLock.lock()
        defer { generationLock.unlock() }
        _scanGeneration += 1
    }

    public init() {}

    // MARK: - Create

    /// Creates an isolated git worktree for a session — the single primitive behind every
    /// worktree Kouen creates. All worktrees land in `<repoPath>/.kouen-worktrees/<sessionID>/`.
    ///
    /// ## Why Kouen creates worktrees
    /// Each isolated session needs an independent HEAD/branch so that concurrent agent sessions
    /// (or a session working on a feature branch) don't fight over the main working tree's
    /// checkout. A git worktree gives each session its own checked-out directory sharing the
    /// same `.git` object store — cheap isolation without a full clone.
    ///
    /// ## Two callers trigger this (search for `.create(`):
    /// 1. `SessionLifecycleService.addAgentTask(...)` — EXPLICIT. User creates a named task;
    ///    passes `branch: <sanitized-task-name>` → a `-b <branch>` worktree (creates the branch).
    /// 2. `SurfaceRegistry` `.worktreeCreate` IPC — passthrough for daemon clients, forwarding
    ///    whatever `branch`/`baseRef` the caller supplied.
    ///
    /// ## Branch vs detached
    /// - `branch != nil` → `git worktree add -b <branch> <path> [baseRef]` — creates & checks out
    ///   a NEW branch. Fails if the branch already exists (caller surfaces that as an error).
    /// - `branch == nil` → `git worktree add --detach <path> [baseRef]` — detached HEAD at
    ///   `baseRef`. Used by auto-isolate so it never collides with an existing branch name.
    ///
    /// - Parameters:
    ///   - repoPath: The parent repository root (contains `.git`). Worktree is nested under it.
    ///   - sessionID: Short identifier used verbatim as the worktree folder name.
    ///   - branch: Branch to create+checkout. If nil, detached HEAD (no new branch).
    ///   - baseRef: The ref to branch/detach from (e.g. "origin/main"). Defaults to current HEAD.
    ///   - checkoutExisting: When `branch` is non-nil, checks out an EXISTING local branch
    ///     (`git worktree add <path> <branch>`, no `-b`) instead of creating a new one, for a branch
    ///     that already exists (`-b` would fail with "branch already exists"). Ignored when
    ///     `branch` is nil.
    /// - Returns: The absolute path to the new worktree, or nil if `git worktree add` failed.
    public func create(
        repoPath: String,
        sessionID: String,
        branch: String? = nil,
        baseRef: String? = nil,
        checkoutExisting: Bool = false
    ) -> String? {
        guard Self.isValidSessionID(sessionID) else { return nil }
        if let branch, !Self.isValidGitRef(branch) { return nil }
        if let baseRef, !Self.isValidGitRef(baseRef) { return nil }

        // Worktree dir is always <repoPath>/.kouen-worktrees/<sessionID> — kept inside the repo
        // (gitignored) so it's discoverable via `worktree list` and cleaned up with the repo.
        let worktreePath = (repoPath as NSString)
            .appendingPathComponent(Self.worktreeDir)
            .appending("/\(sessionID)")

        // Build `git worktree add ...`. Order matters: [-b branch | --detach] -- <path> [baseRef].
        var args = ["worktree", "add"]
        if let branch, checkoutExisting {
            // Existing-branch mode: `git worktree add -- <path> <branch>` — checks out a branch that
            // already exists elsewhere in refs/heads; no `baseRef` positional (the branch IS the ref).
            args += ["--", worktreePath, branch]
        } else if let branch {
            // New branch mode: `git worktree add -b <branch> -- <path>` — errors if branch exists.
            args += ["-b", branch, "--", worktreePath]
            if let baseRef {
                // Trailing positional commit-ish the new branch starts from (branch tip / origin/main).
                args.append(baseRef)
            }
        } else {
            // Detached mode: `git worktree add --detach -- <path>` — no branch, HEAD floats at baseRef.
            args += ["--detach", "--", worktreePath]
            if let baseRef {
                args.append(baseRef)
            }
        }

        guard runGit(args, in: repoPath) else { return nil }

        // Lineage tracking (Orca pattern): record base branch in git config
        if let branch {
            let resolvedBase = baseRef ?? defaultBaseBranch(repoPath: repoPath)
            if let resolvedBase {
                _ = runGit(["config", "--", "branch.\(branch).base", resolvedBase], in: repoPath)
            }
        }
        Self.bumpScanGeneration()
        return worktreePath
    }

    static func isValidSessionID(_ sessionID: String) -> Bool {
        !sessionID.isEmpty
            && !sessionID.contains("/")
            && !sessionID.contains("..")
            && !sessionID.hasPrefix(".")
    }

    static func isValidGitRef(_ ref: String) -> Bool {
        !ref.isEmpty && !ref.hasPrefix("-")
    }

    // MARK: - Remove

    /// Removes a worktree. Uses `--force` if `force` is true (discards uncommitted changes).
    /// Enforces home-directory and dirty-worktree guards for safety.
    @discardableResult
    public func remove(repoPath: String, worktreePath: String, force: Bool = false) -> Bool {
        // Home directory & path traversal guard: never touch $HOME, root, or path outside worktree dir
        let home = NSHomeDirectory()
        let standardPath = (worktreePath as NSString).standardizingPath
        if standardPath == home || standardPath == "/" || !standardPath.contains("/\(Self.worktreeDir)/") {
            return false
        }

        // Dirty guard: refuse to delete uncommitted changes unless explicitly forced
        if !force && isDirty(worktreePath: worktreePath) {
            return false
        }

        var args = ["worktree", "remove", worktreePath]
        if force { args.append("--force") }
        let ok = runGit(args, in: repoPath)
        if ok {
            Self.bumpScanGeneration()
        }
        return ok
    }

    /// Deletes an `agent/*` branch only when it is already merged into HEAD/base (including
    /// squash-merges) or has `ahead == 0`. Never force-deletes unmerged work and ignores
    /// non-`agent/*` branches.
    @discardableResult
    public func deleteBranchIfSafe(repoPath: String, branch: String) -> Bool {
        guard branch.hasPrefix("agent/") else { return false }
        guard runGit(["rev-parse", "--verify", "refs/heads/\(branch)"], in: repoPath) else {
            return false
        }

        var candidateBases: [String] = []
        for candidate in [baseBranch(for: branch, in: repoPath), defaultBaseBranch(repoPath: repoPath), "HEAD"] {
            if let candidate, !candidate.isEmpty, !candidateBases.contains(candidate) {
                candidateBases.append(candidate)
            }
        }

        let isSafe = candidateBases.contains { base in
            if divergence(repoPath: repoPath, branch: branch, base: base)?.ahead == 0 {
                return true
            }
            return isMergedOrSquashed(repoPath: repoPath, branch: branch, base: base)
        }
        guard isSafe else { return false }

        if runGit(["branch", "-d", branch], in: repoPath) {
            return true
        }
        // `git branch -d` rejects squash-merged branches or branches merged into `main` when
        // HEAD is elsewhere; we already verified `ahead == 0` or `isMergedOrSquashed` above.
        return runGit(["branch", "-D", branch], in: repoPath)
    }

    // MARK: - Archive hook (P32 F3)

    /// Runs a project's `archiveScript` (from `kouen.json`) in `cwd`, blocking the caller
    /// until it exits or `timeout` elapses (whichever first); SIGTERM at the timeout, SIGKILL `killGrace`
    /// seconds later. The daemon calls this off its registry lock (`handleOffLock`).
    /// Returns false on spawn failure, non-zero exit, or timeout.
    @discardableResult
    public func runArchiveScript(_ script: String, cwd: String, env: [String: String]? = nil, timeout: TimeInterval = 30, killGrace: TimeInterval = 2) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        if let env {
            var environment = ProcessInfo.processInfo.environment
            for (key, value) in env { environment[key] = value }
            process.environment = environment
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        #if os(Linux)
        let child = LinuxChildProcess()
        do {
            try child.start(process) { _ in }
        } catch {
            return false
        }
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            child.signal(SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + killGrace) {
                child.signal(SIGKILL)
            }
        }
        timer.resume()
        let status = child.wait()
        timer.cancel()
        return status == 0
        #else
        do {
            try process.run()
        } catch {
            return false
        }
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [process] in
            guard process.isRunning else { return }
            process.terminate()
            // A script that traps/ignores SIGTERM must not hold the caller forever: SIGKILL after a grace.
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + killGrace) { [process] in
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
        timer.resume()
        process.waitUntilExit()
        timer.cancel()
        return process.terminationStatus == 0
        #endif
    }

    // MARK: - List

    /// Lists all worktrees for a repository.
    public func list(repoPath: String) -> [WorktreeInfo] {
        guard let output = runGitOutput(["worktree", "list", "--porcelain"], in: repoPath) else {
            return []
        }
        return parseWorktreeList(output, in: repoPath)
    }

    /// Locates `.kouen-worktrees/agent-*`, `auto-*`, and `auto/*` branch worktrees in `repoPath`
    /// that are not referenced by any live session/tab in `activeWorktreePaths`.
    public func findStrayAgentWorktrees(in repoPath: String, activeWorktreePaths: Set<String>) -> [WorktreeInfo] {
        let normalizedActive = Set(activeWorktreePaths.map(Self.normalizedPath))
        let expectedDir = Self.normalizedPath(
            (repoPath as NSString).appendingPathComponent(Self.worktreeDir)
        )
        return list(repoPath: repoPath).filter { info in
            guard !info.bare else { return false }
            let url = URL(fileURLWithPath: Self.normalizedPath(info.path))
            guard url.deletingLastPathComponent().path == expectedDir else {
                return false
            }
            let name = url.lastPathComponent
            let isCandidate = name.hasPrefix("agent-")
                || name.hasPrefix("auto-")
                || (info.branch?.hasPrefix("auto/") == true)
            guard isCandidate else { return false }
            return !normalizedActive.contains(url.path)
        }
    }

    private static func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: - Lineage & Divergence

    /// Resolves the base branch for a given branch in repoPath.
    /// Reads `branch.<branch>.base` git config if present, falling back to `defaultBaseBranch`.
    public func baseBranch(for branch: String, in repoPath: String) -> String? {
        if let configBase = runGitOutput(["config", "--get", "branch.\(branch).base"], in: repoPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !configBase.isEmpty {
            return configBase
        }
        return defaultBaseBranch(repoPath: repoPath)
    }

    /// Resolves the repository default branch (e.g. "main", "master", "develop").
    public func defaultBaseBranch(repoPath: String) -> String? {
        if let remoteHead = runGitOutput(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: repoPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !remoteHead.isEmpty {
            return remoteHead.hasPrefix("origin/") ? String(remoteHead.dropFirst("origin/".count)) : remoteHead
        }
        for candidate in ["main", "master", "develop"] {
            if runGit(["rev-parse", "--verify", "refs/heads/\(candidate)"], in: repoPath) {
                return candidate
            }
        }
        return runGitOutput(["branch", "--show-current"], in: repoPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Measures divergence between `branch` and its `base` branch.
    /// `ahead`: commits on `branch` that `base` does not have.
    /// `behind`: commits on `base` that `branch` does not have.
    public func divergence(repoPath: String, branch: String, base: String) -> Divergence? {
        guard let output = runGitOutput(["rev-list", "--left-right", "--count", "\(base)...\(branch)"], in: repoPath) else {
            return nil
        }
        let parts = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: CharacterSet.whitespaces)
            .filter { !$0.isEmpty }
        guard parts.count >= 2, let behind = Int(parts[0]), let ahead = Int(parts[1]) else {
            return nil
        }
        return Divergence(ahead: ahead, behind: behind)
    }

    /// `git diff base...branch --stat` — the file-level overview `kouen task merge` shows a
    /// human at Gate 4 (Merge Review) before it lets them approve. Nil if either ref doesn't
    /// resolve (e.g. a stale/deleted branch).
    public func diffStat(repoPath: String, branch: String, base: String) -> String? {
        runGitOutput(["diff", "--stat", "\(base)...\(branch)"], in: repoPath)
    }

    /// The current branch checked out at `path` — `kouen task merge` refuses to merge unless the
    /// repo is actually sitting on `base`, rather than silently switching it out from under
    /// whatever the human has checked out there.
    public func currentBranch(at path: String) -> String? {
        runGitOutput(["rev-parse", "--abbrev-ref", "HEAD"], in: path)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `git merge --no-ff branch` on whatever is currently checked out at `repoPath` — caller
    /// must have already verified that's `base` (`currentBranch(at:)`); this doesn't check or
    /// switch branches itself; a --no-ff merge always leaves a merge commit, so a fast-forward
    /// merge that could silently rewrite `base`'s ref never happens by accident.
    @discardableResult
    public func merge(repoPath: String, branch: String, message: String) -> Bool {
        runGit(["merge", "--no-ff", branch, "-m", message], in: repoPath)
    }

    /// Checks whether `branch` has already been merged or squash-merged into `base`.
    public func isMergedOrSquashed(repoPath: String, branch: String, base: String) -> Bool {
        // 1. Ancestor check: normal merge (fast-forward or merge commit)
        if runGit(["merge-base", "--is-ancestor", branch, base], in: repoPath) {
            return true
        }

        // 2. Squash-merge detection via git merge-tree --write-tree
        guard let mergeBase = runGitOutput(["merge-base", base, branch], in: repoPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !mergeBase.isEmpty else {
            return false
        }

        guard let branchHead = runGitOutput(["rev-parse", "--verify", branch], in: repoPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines), branchHead != mergeBase else {
            return false
        }

        // Branch must have introduced tree changes relative to mergeBase
        guard let branchTree = runGitOutput(["rev-parse", "\(branch)^{tree}"], in: repoPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !branchTree.isEmpty else {
            return false
        }
        guard let mergeBaseTree = runGitOutput(["rev-parse", "\(mergeBase)^{tree}"], in: repoPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !mergeBaseTree.isEmpty else {
            return false
        }
        guard branchTree != mergeBaseTree else {
            return false
        }

        guard let baseTree = runGitOutput(["rev-parse", "\(base)^{tree}"], in: repoPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !baseTree.isEmpty else {
            return false
        }

        guard let mergeOutput = runGitOutput(["merge-tree", "--write-tree", base, branch], in: repoPath) else {
            return false
        }

        let mergedTree = mergeOutput.components(separatedBy: .newlines).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return mergedTree == baseTree
    }

    // MARK: - Query

    /// Returns true if the worktree has uncommitted changes (dirty).
    public func isDirty(worktreePath: String) -> Bool {
        guard let output = runGitOutput(["status", "--porcelain"], in: worktreePath) else {
            return false
        }
        return !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Finds the git repo root for a given path (works for both repos and worktrees).
    public func repoRoot(for path: String) -> String? {
        Self.fastRepoRoot(for: path)
    }

    /// Fast filesystem traversal to find git repo root (worktree or repo) without spawning git processes.
    public static func fastRepoRoot(for path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let fileManager = FileManager.default
        let initialURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        // If the path does not exist on disk, return nil immediately to preserve git rev-parse semantics
        // and avoid ascending into parent git repositories.
        guard fileManager.fileExists(atPath: initialURL.path) else { return nil }
        var current = initialURL

        while current.pathComponents.count > 1 {
            let gitDir = current.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: gitDir.path, isDirectory: &isDir) {
                if isDir.boolValue {
                    return current.path
                } else {
                    // Check if gitdir file (worktree or submodule)
                    if let content = try? String(contentsOf: gitDir, encoding: .utf8),
                       content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("gitdir:") {
                        return current.path
                    }
                }
            }
            current = current.deletingLastPathComponent()
        }
        return nil
    }

    /// Prunes stale worktree entries (e.g. after manual directory deletion).
    @discardableResult
    public func prune(repoPath: String) -> Bool {
        let ok = runGit(["worktree", "prune"], in: repoPath)
        if ok {
            Self.bumpScanGeneration()
        }
        return ok
    }

    // MARK: - Private

    @discardableResult
    private func runGit(_ args: [String], in directory: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch { return false }
    }

    private func runGitOutput(_ args: [String], in directory: String) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            // Read to EOF BEFORE waitUntilExit() to avoid deadlock when output exceeds pipe buffer (>64KB).
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch { return nil }
    }

    private func parseWorktreeList(_ output: String, in repoPath: String? = nil) -> [WorktreeInfo] {
        var results: [WorktreeInfo] = []
        var path: String?
        var head: String?
        var branch: String?
        var bare = false

        for line in output.components(separatedBy: "\n") {
            if line.hasPrefix("worktree ") {
                // Flush previous entry
                if let p = path, let h = head {
                    let base = (branch != nil && repoPath != nil) ? baseBranch(for: branch!, in: repoPath!) : nil
                    results.append(WorktreeInfo(path: p, branch: branch, head: h, bare: bare, baseBranch: base))
                }
                path = String(line.dropFirst("worktree ".count))
                head = nil; branch = nil; bare = false
            } else if line.hasPrefix("HEAD ") {
                head = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let ref = String(line.dropFirst("branch ".count))
                branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            } else if line == "bare" {
                bare = true
            }
        }
        // Flush last entry
        if let p = path, let h = head {
            let base = (branch != nil && repoPath != nil) ? baseBranch(for: branch!, in: repoPath!) : nil
            results.append(WorktreeInfo(path: p, branch: branch, head: h, bare: bare, baseBranch: base))
        }
        return results
    }
}
