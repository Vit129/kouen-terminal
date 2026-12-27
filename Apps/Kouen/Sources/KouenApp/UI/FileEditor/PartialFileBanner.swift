import AppKit
import KouenCore

/// Strip under a file view that says how much of a large file is loaded and offers more.
@MainActor
final class PartialFileBanner: NSView {
    static let height: CGFloat = 28

    private let label = NSTextField(labelWithString: "")
    private let moreButton = NSButton(title: "Load more", target: nil, action: nil)
    var onLoadMore: (() -> Void)?
    var text: String { label.stringValue }
    var canLoadMore: Bool { !moreButton.isHidden }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = KouenDesign.Typography.sidebarLabel
        label.textColor = KouenDesign.chrome.textSecondary
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        moreButton.translatesAutoresizingMaskIntoConstraints = false
        moreButton.controlSize = .small
        moreButton.bezelStyle = .rounded
        moreButton.target = self
        moreButton.action = #selector(loadMore)
        addSubview(label)
        addSubview(moreButton)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: KouenDesign.Spacing.md),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: moreButton.leadingAnchor, constant: -KouenDesign.Spacing.sm),
            moreButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -KouenDesign.Spacing.md),
            moreButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Hidden when the whole file is loaded (`nil` or a complete part).
    func update(_ part: PartialFileText?, window: Int) {
        guard let part, !part.isComplete else {
            isHidden = true
            return
        }
        isHidden = false
        func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
        let edge = part.edge == .end ? "Last" : "First"
        label.stringValue = "\(edge) \(size(part.loadedBytes)) of \(size(part.fileSize)) · read-only"
        label.toolTip = "Editing is off because saving a partly loaded file would lose the rest."
        moreButton.isHidden = window >= PartialFileReader.maxWindow
    }

    @objc func loadMore() { onLoadMore?() }
}
