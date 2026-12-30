import AppKit
import KouenCore
import SwiftUI

/// Lays a phone job's conversation over the terminals. They stay alive below it, so what is typed must not
/// reach them: the conversation takes the keyboard, and closes as soon as a terminal gets it back.
@MainActor
final class PhoneJobPresenter {
    private var cover: Cover?
    private var model: PhoneJobConversationModel?
    private var focusObservation: NSKeyValueObservation?
    private var onClose: () -> Void = {}

    var shownJobID: String? { model?.job.id }

    func show(
        _ job: PhoneJob, over terminals: NSView,
        onContinue: @escaping (PhoneJob) -> Void, onOpenFile: @escaping (String) -> Void, onClose: @escaping () -> Void
    ) {
        guard shownJobID != job.id, let container = terminals.superview else { return }
        close()
        let model = PhoneJobConversationModel(job: job)
        let cover = Cover(rootView: AnyView(PhoneJobConversationView(
            model: model, onContinue: onContinue, onOpenFile: onOpenFile, onClose: { [weak self] in self?.close() })))
        cover.onCancel = { [weak self] in self?.close() }
        cover.sizingOptions = []
        cover.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(cover, positioned: .above, relativeTo: terminals)
        NSLayoutConstraint.activate([
            cover.topAnchor.constraint(equalTo: terminals.topAnchor),
            cover.bottomAnchor.constraint(equalTo: terminals.bottomAnchor),
            cover.leadingAnchor.constraint(equalTo: terminals.leadingAnchor),
            cover.trailingAnchor.constraint(equalTo: terminals.trailingAnchor),
        ])
        self.cover = cover
        self.model = model
        self.onClose = onClose
        guard let window = container.window else { return }
        window.makeFirstResponder(cover)
        focusObservation = window.observe(\.firstResponder) { [weak self, weak terminals] window, _ in
            MainActor.assumeIsolated {
                guard let self, let terminals, let view = window.firstResponder as? NSView, view.isDescendant(of: terminals) else { return }
                self.close()
            }
        }
    }

    func update(from jobs: [PhoneJob]) { model?.update(from: jobs) }

    func close() {
        guard let cover else { return }
        focusObservation = nil
        self.cover = nil
        model = nil
        cover.removeFromSuperview()
        let onClose = onClose
        self.onClose = {}
        onClose()
    }

    private final class Cover: NSHostingView<AnyView> {
        var onCancel: () -> Void = {}
        override var acceptsFirstResponder: Bool { true }
        override func cancelOperation(_ sender: Any?) { onCancel() }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { onCancel() } else { super.keyDown(with: event) }
        }
    }
}
