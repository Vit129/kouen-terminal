import AppKit
import KouenCore
import SwiftUI

/// Covers the file editor with the whole file and its old lines when the file has changes. The
/// editor stays as it is underneath. A file opens this way unless the user switched it to its text.
@MainActor
final class FileChangesOverlay: NSView {
    private(set) var isAvailable = false
    var isShown: Bool { !isHidden }
    var onChange: (() -> Void)?
    /// False while the editor holds something the file on disk does not.
    var canCover: () -> Bool = { true }

    private var path: String?
    private var pathsShownAsText: Set<String> = []
    /// Changes come up by themselves only for a file just opened, never under someone reading its text.
    private var isOpening = false
    private var loading: Task<Void, Never>?
    private var host: NSHostingView<AnyView>?
    private var observers: [NSObjectProtocol] = []

    init() {
        super.init(frame: .zero)
        isHidden = true
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("file_changes")
        // Commits and staging leave the file itself alone, so its watcher does not see them.
        for name in [NotificationBus.shared.agentStateChanged, Notification.Name("KouenActiveTabGitBranchDidChange")] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let path = self.path, self.superview?.isHiddenOrHasHiddenAncestor == false else { return }
                    self.load(path: path)
                }
            })
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        loading?.cancel()
    }

    /// Call each time the editor loads a file, also the same one again.
    func load(path newPath: String) {
        if path != newPath {
            path = newPath
            isOpening = true
            update(isAvailable: false, isShown: false)
        }
        loading?.cancel()
        loading = Task { [weak self] in
            let file = await ReviewDiff.changedFile(atPath: newPath)
            guard let self, !Task.isCancelled else { return }
            self.show(file)
        }
    }

    func clear() {
        loading?.cancel()
        path = nil
        update(isAvailable: false, isShown: false)
    }

    func showChanges() {
        guard isAvailable, canCover(), let path else { return }
        pathsShownAsText.remove(path)
        update(isAvailable: true, isShown: true)
    }

    /// The file stays text from here on, also when it is opened again.
    func showText() {
        if let path { pathsShownAsText.insert(path) }
        update(isAvailable: isAvailable, isShown: false)
    }

    private func show(_ file: ReviewDiff.File?) {
        let opens = isOpening && path.map { !pathsShownAsText.contains($0) } == true
        isOpening = false
        if let file { render(file) }
        update(isAvailable: file != nil, isShown: file != nil && canCover() && (isShown || opens))
    }

    private func update(isAvailable: Bool, isShown: Bool) {
        self.isAvailable = isAvailable
        isHidden = !isShown
        onChange?()
    }

    private func render(_ file: ReviewDiff.File) {
        layer?.backgroundColor = KouenDesign.chrome.terminalBackground.cgColor
        let view = AnyView(DiffLinesView(lines: file.lines, startsAtFirstChange: true).id(file.path))
        if let host {
            host.rootView = view
            return
        }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: topAnchor),
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        self.host = host
    }
}
