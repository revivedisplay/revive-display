// Updates ▸ the update itself, inside the menu: status, versions, a progress bar and the buttons. Buttons in a menu
// item's own view don't close the menu, so the user watches the check, the download and the install right there
// (Mike, 2026-12-21: the menu closed on every click and nothing showed whether an update was there or running).
// One Update button for the Mac app and the iMac (2026-12-24): the status names each part and the step it is on.
import AppKit

final class UpdateMenuView: NSView {
    private let status = NSTextField(wrappingLabelWithString: "")
    private let versions = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let checkButton = NSButton(title: L("Check Now"), target: nil, action: nil)
    private let updateButton = NSButton(title: "", target: nil, action: nil)
    var onCheck: (() -> Void)?
    var onUpdate: (() -> Void)?
    private let width: CGFloat = 340
    /// Always the same height: a view that changes its size while its menu is open was left blank by macOS (0.61, Mike,
    /// 2026-12-22: no status, no button). Room for the step line and four lines of status, the bar, Update and Check Now.
    static let height: CGFloat = 170

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: Self.height))
        status.font = .systemFont(ofSize: 13, weight: .semibold)
        status.preferredMaxLayoutWidth = width - 32
        versions.font = .systemFont(ofSize: 11)
        versions.textColor = .secondaryLabelColor
        bar.style = .bar; bar.minValue = 0; bar.maxValue = 100; bar.isHidden = true
        bar.usesThreadedAnimation = true      // the moving bar also moves while a menu is open
        for (b, sel) in [(checkButton, #selector(check)), (updateButton, #selector(update))] {
            b.target = self; b.action = sel; b.bezelStyle = .rounded; b.controlSize = .regular
        }
        let stack = NSStackView(views: [status, versions, bar, updateButton, checkButton])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            bar.widthAnchor.constraint(equalToConstant: width - 32), status.widthAnchor.constraint(equalToConstant: width - 32),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// MenuBar.refreshUpdates (main thread): the updater's state, also while the menu is open.
    /// updateTitle: the one button ("Update Now", "Try Again"); nil = nothing to install, the button is hidden.
    func refresh(status s: String, busy: Bool, versions v: String, updateTitle: String?) {
        status.stringValue = s
        versions.stringValue = v
        if busy, let pct = Self.percent(in: s) {
            bar.isIndeterminate = false; bar.doubleValue = pct; bar.isHidden = false; bar.stopAnimation(nil)
        } else if busy {
            bar.isIndeterminate = true; bar.isHidden = false; bar.startAnimation(nil)
        } else {
            bar.stopAnimation(nil); bar.isHidden = true
        }
        updateButton.title = updateTitle ?? ""
        updateButton.isHidden = updateTitle == nil; updateButton.isEnabled = !busy
        checkButton.isEnabled = !busy
        checkButton.isHidden = busy                 // the bar takes its place
        needsLayout = true; needsDisplay = true
    }

    private static func percent(in s: String) -> Double? {
        guard let r = s.range(of: #"(\d{1,3}) ?%"#, options: .regularExpression) else { return nil }
        return Double(s[r].filter(\.isNumber))
    }
    @objc private func check() { onCheck?() }
    @objc private func update() { onUpdate?() }
}

/// Tells when a menu is about to open.
final class MenuOpenWatch: NSObject, NSMenuDelegate {
    var onOpen: (() -> Void)?
    func menuWillOpen(_ menu: NSMenu) { onOpen?() }
}

/// The update that is running, at the very top of the Revive Display menu: what it is doing and a bar, as a system update
/// shows it (Mike, 2026-12-23: in the menu while in progress, not in the middle of the screen). Hidden when none runs.
final class UpdateProgressView: NSView {
    private let text = NSTextField(wrappingLabelWithString: "")
    private let bar = NSProgressIndicator()
    static let height: CGFloat = 94

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: Self.height))
        text.font = .systemFont(ofSize: 13, weight: .semibold)
        text.preferredMaxLayoutWidth = 264
        text.maximumNumberOfLines = 4           // "Step 2 of 2: …", then the status (the iMac's takes up to three lines)
        bar.style = .bar; bar.minValue = 0; bar.maxValue = 100; bar.usesThreadedAnimation = true
        addSubview(text); addSubview(bar)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ s: String) {
        text.stringValue = s
        // the words and the bar as one block in the middle of the view (the view itself always keeps its height)
        let h = min(68, ceil(text.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 264, height: 10_000)).height ?? 34))
        let block = h + 6 + 12, y = ((Self.height - block) / 2).rounded()
        bar.frame = NSRect(x: 18, y: y, width: 264, height: 12)
        text.frame = NSRect(x: 18, y: y + 18, width: 264, height: h)
        if let r = s.range(of: #"(\d{1,3}) ?%"#, options: .regularExpression), let p = Double(s[r].filter(\.isNumber)) {
            bar.stopAnimation(nil); bar.isIndeterminate = false; bar.doubleValue = p
        } else { bar.isIndeterminate = true; bar.startAnimation(nil) }
    }
}
