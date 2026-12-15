import AppKit

/// A small borderless list under the composition. Drawn by us rather than
/// IMKCandidates so the selection and paging follow the composer exactly.
final class CandidatePanel {
    static let shared = CandidatePanel()

    private let panel: NSPanel
    private let stack = NSStackView()
    private let font = NSFont.systemFont(ofSize: 15)

    private init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)))
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 6
        background.layer?.masksToBounds = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        panel.contentView = background
    }

    /// `line` is the composition's line rectangle in screen coordinates.
    /// `numbered`: digits pick a row (converting); otherwise the list only
    /// shows what Enter and Space would give (typing), without numbers or a count.
    func show(_ candidates: [String], selected: Int, first: Int, total: Int, numbered: Bool, below line: NSRect) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (offset, candidate) in candidates.enumerated() {
            let label = NSTextField(labelWithString: numbered ? "\(offset + 1)  \(candidate)" : candidate)
            label.font = font
            label.wantsLayer = true
            label.layer?.cornerRadius = 4
            if offset == selected {
                label.textColor = .selectedMenuItemTextColor
                label.backgroundColor = .selectedContentBackgroundColor
                label.drawsBackground = true
            }
            stack.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -8).isActive = true
        }
        if numbered {
            let footer = NSTextField(labelWithString: "\(first + selected + 1)/\(total)")
            footer.font = NSFont.systemFont(ofSize: 11)
            footer.textColor = .secondaryLabelColor
            footer.alignment = .right
            stack.addArrangedSubview(footer)
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -8).isActive = true
        }

        let size = stack.fittingSize
        let width = max(size.width, 120)
        var origin = NSPoint(x: line.minX, y: line.minY - size.height - 4)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(line.origin) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            if origin.y < visible.minY { origin.y = line.maxY + 4 }
            origin.x = min(max(origin.x, visible.minX), visible.maxX - width)
        }
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: size.height)), display: true)
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }
}
