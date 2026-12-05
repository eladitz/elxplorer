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

/// The row of tools under the address bar. Scrolls sideways when the window is too narrow for all of it.
@MainActor
final class ToolsBar: NSView {
    static let height: CGFloat = 50
    static let closedHeight: CGFloat = 22
    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private let handle = NSButton()
    var onToggle: (() -> Void)?

    /// Open shows the icons with "Hide" at the right; closed leaves a slim strip with "Tools" to open it again.
    var isOpen = true { didSet { update() } }

    init() {
        super.init(frame: .zero)
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        scroll.documentView = stack
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        handle.bezelStyle = .inline
        handle.controlSize = .small
        handle.font = .systemFont(ofSize: 11, weight: .medium)
        handle.imagePosition = .imageLeading
        handle.target = self
        handle.action = #selector(handlePressed)
        handle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addSubview(line)
        addSubview(handle)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: line.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: handle.leadingAnchor, constant: -6),
            handle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            handle.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        fill()
        update()
        NotificationCenter.default.addObserver(self, selector: #selector(refill), name: Tools.changed, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func refill() { fill() }
    @objc private func handlePressed() { onToggle?() }

    private func update() {
        scroll.isHidden = !isOpen
        handle.title = isOpen ? "Hide Tools" : "Show Tools"
        handle.image = NSImage(systemSymbolName: isOpen ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
        handle.toolTip = (isOpen ? "Hide" : "Show") + " the row of tools (⌃⌘T)"
    }

    private func fill() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let sections = Tools.sections.filter { $0.0 != "Elxplorer" }   // app settings stay in the menus
        for (n, (_, tools)) in sections.enumerated() {
            if n > 0 {
                let gap = NSBox()
                gap.boxType = .separator
                gap.heightAnchor.constraint(equalToConstant: 30).isActive = true
                stack.addArrangedSubview(gap)
            }
            for t in tools { stack.addArrangedSubview(ToolButton(t)) }
        }
    }
}

/// One tool in the bar: its coloured icon over a short label; the tooltip says what it does.
@MainActor
private final class ToolButton: NSButton {
    private let tool: Tool

    init(_ tool: Tool) {
        self.tool = tool
        super.init(frame: .zero)
        title = tool.short ?? tool.title
        font = .systemFont(ofSize: 10.5)
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium).applying(.init(paletteColors: [tool.tint]))
        image = (NSImage(systemSymbolName: tool.symbol, accessibilityDescription: tool.title)
                 ?? NSImage(systemSymbolName: "wrench.and.screwdriver", accessibilityDescription: tool.title))?.withSymbolConfiguration(config)
        imagePosition = .imageAbove
        isBordered = false
        bezelStyle = .regularSquare
        toolTip = tool.title + " — " + tool.detail
        target = self
        action = #selector(pressed)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(greaterThanOrEqualToConstant: 62).isActive = true
        heightAnchor.constraint(equalToConstant: 42).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func pressed() { Tools.run(tool, from: self) }
}
