import AppKit
import Foundation
import KouenCore
import KouenIPC

@MainActor
@Observable
final class NeedYouModel {
    struct EntryState: Equatable, Sendable {
        enum LoadState: Equatable, Sendable {
            case idle
            case loading
            case loaded
            case unreadable
        }

        var loadState: LoadState = .idle
        var screenLines: [String] = []
        var prompt: AgentPermissionPrompt?
        var notice: String?
        var isSending = false
    }

    private(set) var items: [NeedYouItem] = []
    private(set) var entryStates: [TabID: EntryState] = [:]
    private(set) var dirtyStates: [TabID: Bool] = [:]
    var isPopoverPresented = false

    @ObservationIgnored private let readScreen: @MainActor (SurfaceID) async -> String?
    @ObservationIgnored private let sendData: @MainActor (SurfaceID, Data, WriteOrigin) async -> Bool
    @ObservationIgnored private let openTerminal: @MainActor (NeedYouItem) -> Void
    @ObservationIgnored private let nameForTab: @MainActor (Tab) -> SessionName
    @ObservationIgnored let now: @MainActor () -> Date
    @ObservationIgnored private let checkDirty: @MainActor (String) async -> Bool
    @ObservationIgnored private let openChangesSection: @MainActor (NeedYouItem) -> Void

    @ObservationIgnored private var readGenerations: [TabID: Int] = [:]
    @ObservationIgnored private var readTasks: [TabID: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextDirtyGeneration = 0
    @ObservationIgnored private var dirtyGenerations: [TabID: Int] = [:]
    @ObservationIgnored private var dirtyTasks: [TabID: Task<Void, Never>] = [:]

    init(
        readScreen: @escaping @MainActor (SurfaceID) async -> String?,
        sendData: @escaping @MainActor (SurfaceID, Data, WriteOrigin) async -> Bool,
        openTerminal: @escaping @MainActor (NeedYouItem) -> Void,
        nameForTab: @escaping @MainActor (Tab) -> SessionName = { tabSessionName($0) },
        now: @escaping @MainActor () -> Date = { Date() },
        checkDirty: @escaping @MainActor (String) async -> Bool = { _ in false },
        openChangesSection: @escaping @MainActor (NeedYouItem) -> Void = { _ in }
    ) {
        self.readScreen = readScreen
        self.sendData = sendData
        self.openTerminal = openTerminal
        self.nameForTab = nameForTab
        self.now = now
        self.checkDirty = checkDirty
        self.openChangesSection = openChangesSection
    }

    static func live() -> NeedYouModel {
        NeedYouModel(
            readScreen: { surfaceID in
                // Reconstruct the rendered grid instead of raw PTY bytes so TUI cursor moves
                // and overwrites in Claude Code produce the actual bottom lines the user sees.
                let response = await SessionCoordinator.shared.requestDaemon(
                    .capturePaneRange(
                        surfaceID: surfaceID.uuidString,
                        start: -80,
                        end: -1,
                        escapeSequences: false,
                        joinWrapped: true
                    )
                )
                guard case let .text(text)? = response else { return nil }
                return text
            },
            sendData: { surfaceID, data, origin in
                let response = await SessionCoordinator.shared.requestDaemon(
                    .sendData(surfaceID: surfaceID.uuidString, data: data, origin: origin)
                )
                guard let response else { return false }
                if case .error = response { return false }
                return true
            },
            openTerminal: { item in
                let coord = SessionCoordinator.shared
                if let surfaceID = item.surfaceID {
                    coord.notificationCoordinator.openSurface(surfaceID)
                } else {
                    coord.selectWorkspace(item.workspaceID)
                    coord.selectTab(workspaceID: item.workspaceID, tabID: item.tabID)
                }
            },
            checkDirty: { cwd in
                guard SidebarSessionRowMenu.sessionFirstAtLaunch, !cwd.isEmpty, !Task.isCancelled else {
                    return false
                }
                let job = Task.detached(priority: .utility) {
                    guard !Task.isCancelled else { return false }
                    return WorktreeManager().isDirty(worktreePath: cwd)
                }
                return await withTaskCancellationHandler {
                    await job.value
                } onCancel: {
                    job.cancel()
                }
            },
            openChangesSection: { item in
                let windows = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 } + NSApp.windows
                for window in windows {
                    if let split = window.contentViewController as? MainSplitViewController {
                        split.contentVC.openChangesSection(for: item.tabID)
                        return
                    }
                }
            }
        )
    }

    func state(for item: NeedYouItem) -> EntryState {
        entryStates[item.tabID] ?? EntryState()
    }

    func isDirty(for item: NeedYouItem) -> Bool? {
        dirtyStates[item.tabID]
    }

    func update(from snapshot: SessionSnapshot) {
        let newItems = NeedYouLogic.buildItems(snapshot: snapshot, nameForTab: nameForTab)
        let previousByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let liveIDs = Set(newItems.map(\.id))

        for removedID in readTasks.keys where !liveIDs.contains(removedID) {
            readTasks.removeValue(forKey: removedID)?.cancel()
        }
        for removedID in dirtyTasks.keys where !liveIDs.contains(removedID) {
            dirtyTasks.removeValue(forKey: removedID)?.cancel()
        }
        entryStates = entryStates.filter { liveIDs.contains($0.key) }
        readGenerations = readGenerations.filter { liveIDs.contains($0.key) }
        dirtyStates = dirtyStates.filter { liveIDs.contains($0.key) }
        dirtyGenerations = dirtyGenerations.filter { liveIDs.contains($0.key) }

        var changedItems: [NeedYouItem] = []
        var dirtyChangedItems: [NeedYouItem] = []
        for item in newItems {
            let previous = previousByID[item.id]
            if previous?.signature != item.signature {
                changedItems.append(item)
                if entryStates[item.id] != nil {
                    entryStates[item.id] = EntryState()
                }
            }
            if (previous?.cwd != item.cwd) || (dirtyStates[item.id] == nil && dirtyTasks[item.id] == nil) {
                dirtyChangedItems.append(item)
            }
        }

        let hadItems = !items.isEmpty
        if items != newItems {
            items = newItems
        }

        // Closes after the last answer; a panel the user opened while empty stays open.
        if hadItems && newItems.isEmpty && isPopoverPresented {
            isPopoverPresented = false
            cancelAllDirtyChecks()
        }

        guard isPopoverPresented else { return }
        for item in changedItems {
            refreshScreen(for: item)
        }
        for item in dirtyChangedItems {
            refreshDirty(for: item)
        }
    }

    func setPopoverPresented(_ presented: Bool) {
        guard presented != isPopoverPresented else { return }
        isPopoverPresented = presented
        if presented {
            for item in items {
                refreshScreen(for: item)
                refreshDirty(for: item)
            }
        } else {
            for task in readTasks.values {
                task.cancel()
            }
            readTasks.removeAll()
            cancelAllDirtyChecks()
        }
    }

    func open(_ item: NeedYouItem) {
        setPopoverPresented(false)
        openTerminal(item)
    }

    func openChanges(_ item: NeedYouItem) {
        setPopoverPresented(false)
        openTerminal(item)
        openChangesSection(item)
    }

    func respond(to item: NeedYouItem, allow: Bool) async {
        guard let surfaceID = item.surfaceID else { return }
        guard var state = entryStates[item.tabID],
              let displayedPrompt = state.prompt,
              !state.isSending
        else { return }

        // Lock synchronously before the first await so a double-click sends at most one key.
        state.isSending = true
        state.notice = nil
        entryStates[item.tabID] = state

        defer {
            if var current = entryStates[item.tabID] {
                current.isSending = false
                entryStates[item.tabID] = current
            }
        }

        guard let freshScreen = await readScreen(surfaceID) else {
            guard entryStates[item.tabID] != nil else { return }
            entryStates[item.tabID]?.loadState = .unreadable
            entryStates[item.tabID]?.screenLines = []
            entryStates[item.tabID]?.prompt = nil
            return
        }

        guard entryStates[item.tabID] != nil else { return }
        let freshLines = NeedYouLogic.lastScreenLines(from: freshScreen)
        let freshPrompt = AgentPermissionPrompt.parse(kind: item.agentKind, screen: freshScreen)

        guard let freshPrompt, freshPrompt == displayedPrompt else {
            entryStates[item.tabID]?.loadState = .loaded
            entryStates[item.tabID]?.screenLines = freshLines
            entryStates[item.tabID]?.prompt = nil
            entryStates[item.tabID]?.notice = NeedYouLogic.promptChangedMessage
            return
        }

        let keyData = allow ? NeedYouLogic.allowData : NeedYouLogic.denyData
        let sent = await sendData(surfaceID, keyData, .human)
        guard entryStates[item.tabID] != nil else { return }
        entryStates[item.tabID]?.loadState = .loaded
        entryStates[item.tabID]?.screenLines = freshLines
        if sent {
            // Clear the parsed prompt immediately so a second click cannot resend before
            // the daemon snapshot clears the waiting state.
            entryStates[item.tabID]?.prompt = nil
        } else {
            entryStates[item.tabID]?.notice = NeedYouLogic.sendFailedMessage
        }
    }

    func refreshScreen(for item: NeedYouItem) {
        readTasks.removeValue(forKey: item.tabID)?.cancel()
        guard let surfaceID = item.surfaceID else {
            entryStates[item.tabID] = EntryState(loadState: .idle)
            return
        }

        let generation = (readGenerations[item.tabID] ?? 0) + 1
        readGenerations[item.tabID] = generation

        var loading = entryStates[item.tabID] ?? EntryState()
        loading.loadState = .loading
        loading.notice = nil
        entryStates[item.tabID] = loading

        readTasks[item.tabID] = Task { @MainActor [weak self] in
            let screen = await self?.readScreen(surfaceID)
            guard !Task.isCancelled,
                  let self,
                  self.readGenerations[item.tabID] == generation,
                  self.items.contains(where: { $0.tabID == item.tabID })
            else { return }
            self.readTasks.removeValue(forKey: item.tabID)
            self.applyScreen(screen, to: item)
        }
    }

    /// Reads an entry's screen directly and awaits completion (useful for deterministic tests).
    func loadScreen(for item: NeedYouItem) async {
        readTasks.removeValue(forKey: item.tabID)?.cancel()
        guard let surfaceID = item.surfaceID else {
            entryStates[item.tabID] = EntryState(loadState: .idle)
            return
        }
        let generation = (readGenerations[item.tabID] ?? 0) + 1
        readGenerations[item.tabID] = generation

        var loading = entryStates[item.tabID] ?? EntryState()
        loading.loadState = .loading
        loading.notice = nil
        entryStates[item.tabID] = loading

        let screen = await readScreen(surfaceID)
        guard readGenerations[item.tabID] == generation,
              items.contains(where: { $0.tabID == item.tabID })
        else { return }
        applyScreen(screen, to: item)
    }

    private func refreshDirty(for item: NeedYouItem) {
        dirtyTasks.removeValue(forKey: item.tabID)?.cancel()
        dirtyStates.removeValue(forKey: item.tabID)
        guard isPopoverPresented else { return }
        guard !item.cwd.isEmpty else {
            dirtyStates[item.tabID] = false
            return
        }

        nextDirtyGeneration += 1
        let generation = nextDirtyGeneration
        let cwd = item.cwd
        let check = checkDirty
        dirtyGenerations[item.tabID] = generation

        dirtyTasks[item.tabID] = Task { @MainActor [weak self] in
            let dirty = await check(cwd)
            guard !Task.isCancelled,
                  let self,
                  self.isPopoverPresented,
                  self.dirtyGenerations[item.tabID] == generation,
                  self.items.contains(where: { $0.tabID == item.tabID && $0.cwd == cwd })
            else { return }
            self.dirtyTasks.removeValue(forKey: item.tabID)
            self.dirtyStates[item.tabID] = dirty
        }
    }

    private func cancelAllDirtyChecks() {
        for task in dirtyTasks.values {
            task.cancel()
        }
        dirtyTasks.removeAll()
        dirtyGenerations.removeAll()
        dirtyStates.removeAll()
    }

    private func applyScreen(_ screen: String?, to item: NeedYouItem) {
        guard let screen else {
            entryStates[item.tabID] = EntryState(loadState: .unreadable)
            return
        }
        let prompt = AgentPermissionPrompt.parse(kind: item.agentKind, screen: screen)
        let lines = prompt?.dialog ?? NeedYouLogic.lastScreenLines(from: screen)
        entryStates[item.tabID] = EntryState(
            loadState: .loaded,
            screenLines: lines,
            prompt: prompt,
            notice: nil,
            isSending: false
        )
    }
}
