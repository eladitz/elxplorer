// Every tool Elxplorer has, in one place: a bar of icons under the address bar, across the whole window (shown
// from the start; the Tools button in the toolbar or ⌃⌘T hides and shows it). The same list makes the Tools menu,
// so the two never disagree.

import AppKit

struct Tool {
    let title: String
    var short: String? = nil        // the bar's label, when the title is too long for it
    let detail: String
    let symbol: String
    let tint: NSColor
    let action: Selector
    var app = false                 // handled by the AppDelegate rather than the window
}

@MainActor
enum Tools {
    static var sections: [(String, [Tool])] {
        let qs = QuickShare.shared.enabled
        var clean: [Tool] = []
        if !Distribution.appStore {
            clean.append(Tool(title: "Clean Up Drive", short: "Clean Drive", detail: "Biggest files, exact duplicates and leftovers on your Mac", symbol: "sparkles",
                              tint: .systemPurple, action: #selector(AppDelegate.cleanUp(_:)), app: true))
        }
        clean.append(Tool(title: "Clean Up Phone", short: "Clean Phone", detail: "The same for an Android phone plugged in by USB", symbol: "iphone.gen3.radiowaves.left.and.right",
                          tint: .systemPink, action: #selector(Browser.cleanUpPhone(_:))))
        if !Distribution.appStore {
            clean.append(Tool(title: "Uninstall Apps", short: "Uninstall", detail: "Remove an app and everything it left around", symbol: "xmark.app",
                              tint: .systemRed, action: #selector(AppDelegate.uninstallApps(_:)), app: true))
        }
        clean.append(Tool(title: "Sort Files", detail: "Swipe through this folder: keep or trash, one at a time", symbol: "rectangle.stack",
                          tint: .systemOrange, action: #selector(Browser.swipeSort(_:))))

        let folders = [
            Tool(title: "Side by Side", detail: "Two folders in one window, drag between them", symbol: "rectangle.split.2x1",
                 tint: .systemBlue, action: #selector(Browser.toggleSideBySide(_:))),
            Tool(title: "Compare Folders", short: "Compare", detail: "What's only on one side, and what differs", symbol: "arrow.left.arrow.right",
                 tint: .systemTeal, action: #selector(Browser.compareFolders(_:))),
            Tool(title: "Compress to ZIP", short: "ZIP", detail: "Put the selected files in one .zip", symbol: "doc.zipper",
                 tint: .systemBrown, action: #selector(Browser.compress(_:))),
            Tool(title: "Open in Terminal", short: "Terminal", detail: "A Terminal window already in this folder", symbol: "terminal",
                 tint: .systemGray, action: #selector(Browser.openTerminal(_:))),
        ]

        var phones = [
            Tool(title: "Browse Phone", short: "Phone", detail: "An Android phone's files in a tab, no extra app needed", symbol: "smartphone",
                 tint: .systemGreen, action: #selector(Browser.browsePhone(_:))),
            Tool(title: "Receive from Phones: \(qs ? "On" : "Off")", short: "Quick Share",
                 detail: qs ? "Android Quick Share can send to this Mac. Click to turn off" : "Click to let Android Quick Share send to this Mac",
                 symbol: "dot.radiowaves.left.and.right", tint: qs ? .systemGreen : .systemGray,
                 action: #selector(AppDelegate.toggleQuickShare(_:)), app: true),
        ]
        if Elconvo.isInstalled {
            phones.append(Tool(title: "Convert with Elconvo", short: "Convert", detail: "Change the selected files to another format", symbol: "arrow.triangle.2.circlepath",
                               tint: .systemIndigo, action: #selector(Browser.elconvoFromTools(_:))))
        }
        phones.append(Tool(title: "Open Mailbox", short: "Mailbox", detail: "Read an .mbox or a mail export without a mail app", symbol: "envelope.open",
                           tint: .systemYellow, action: #selector(AppDelegate.openMailbox(_:)), app: true))

        var app = [Tool(title: Distribution.appStore ? "Allow Access to Another Drive" : "Full Disk Access",
                        detail: "Let Elxplorer see every folder", symbol: "lock.open", tint: .systemGray,
                        action: #selector(AppDelegate.grantAccess(_:)), app: true)]
        if !Distribution.appStore {
            app.append(Tool(title: "Check for Updates", detail: "Get the newest Elxplorer", symbol: "arrow.down.circle", tint: .systemGray,
                            action: #selector(AppDelegate.checkForUpdates(_:)), app: true))
        }
        if Donation.enabled {
            app.append(Tool(title: "Support Elxplorer", detail: "Buy me a coffee on Ko-fi", symbol: "cup.and.saucer", tint: .systemGray,
                            action: #selector(AppDelegate.donate(_:)), app: true))
        }
        return [("Clean Up", clean), ("Folders", folders), ("Phones and More", phones), ("Elxplorer", app)]
    }

    static let changed = Notification.Name("ElxplorerToolsChanged")

    static func run(_ tool: Tool, from sender: Any?) {
        NSApp.sendAction(tool.action, to: tool.app ? NSApp.delegate : nil, from: sender)
    }

    /// The Tools menu: the same list, plus the drawer itself.
    static func menu() -> NSMenu {
        let m = NSMenu(title: "Tools")
        m.autoenablesItems = false
        let show = NSMenuItem(title: "Show or Hide Tools Bar", action: #selector(Browser.toggleTools(_:)), keyEquivalent: "t")
        show.keyEquivalentModifierMask = [.command, .control]
        show.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
        m.addItem(show)
        for (_, tools) in sections {
            m.addItem(.separator())
            for t in tools {
                let quickShare = t.action == #selector(AppDelegate.toggleQuickShare(_:))
                let i = NSMenuItem(title: quickShare ? "Receive from Phones (Quick Share)" : t.title + "…", action: t.action, keyEquivalent: "")
                if quickShare { i.state = QuickShare.shared.enabled ? .on : .off }
                if t.app { i.target = NSApp.delegate }
                i.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: nil)
                i.toolTip = t.detail
                m.addItem(i)
            }
        }
        return m
    }
}

/// The row of tools above the file list, from the sidebar's edge to the window's right. Browser places it (the
/// panes are laid out by hand) and owns the floating button that shows and hides it. Scrolls sideways when narrow.
@MainActor
final class ToolsBar: NSView {
    static let height: CGFloat = 54
    private let stack = NSStackView()

    init() {
        super.init(frame: .zero)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        // Room on the right for the floating show/hide button.
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 44)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        scroll.documentView = stack
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addSubview(line)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: line.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        fill()
        NotificationCenter.default.addObserver(self, selector: #selector(refill), name: Tools.changed, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func refill() { fill() }

    private func fill() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let sections = Tools.sections.filter { $0.0 != "Elxplorer" }   // app settings stay in the menus
        for (n, (_, tools)) in sections.enumerated() {
            if n > 0 {
                let gap = NSBox()
                gap.boxType = .separator
                gap.heightAnchor.constraint(equalToConstant: 28).isActive = true
                stack.addArrangedSubview(gap)
            }
            for t in tools { stack.addArrangedSubview(ToolButton(t)) }
        }
    }
}

/// One tool in the bar: its coloured icon over a short label, a gap between; the tooltip says what it does.
@MainActor
private final class ToolButton: NSView {
    private let tool: Tool
    private var hovering = false { didSet { needsDisplay = true } }

    init(_ tool: Tool) {
        self.tool = tool
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = tool.title + " — " + tool.detail
        setAccessibilityRole(.button)
        setAccessibilityLabel(tool.title)
        let icon = NSImageView(image: (NSImage(systemSymbolName: tool.symbol, accessibilityDescription: nil)
                                       ?? NSImage(systemSymbolName: "wrench.and.screwdriver", accessibilityDescription: nil)!)
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .medium).applying(.init(paletteColors: [tool.tint])))!)
        let label = NSTextField(labelWithString: tool.short ?? tool.title)
        label.font = .systemFont(ofSize: 10.5)
        label.alignment = .center
        for v in [icon, label] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            icon.heightAnchor.constraint(equalToConstant: 20),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            label.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 60),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { Tools.run(tool, from: self) }
    }
    override func accessibilityPerformPress() -> Bool { Tools.run(tool, from: self); return true }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering else { return }
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }
}
