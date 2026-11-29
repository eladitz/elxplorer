// The Uninstall Apps window: every installed app with what it is, who made it, how big it is and when you last
// opened it. Uninstalling shows every file that will go before anything moves: untick what you want to keep,
// copy anything out first (Copy To… or drag it), then Move to Trash. Everything lands in the Trash with Put Back.

import AppKit

@MainActor
final class Uninstaller: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    static var shared: Uninstaller?
    static var snapshotting = false      // --snapshot-uninstall: never quit or move anything

    static func show(uninstalling app: URL? = nil) {
        let w = shared ?? Uninstaller()
        shared = w
        w.showWindow(nil)
        w.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let app { w.pending = app; w.runPending() }
    }

    private var apps: [InstalledApp] = []
    private var shown: [InstalledApp] = []
    private var sizes: [String: Int64] = [:]
    private var icons: [String: NSImage] = [:]
    private var pending: URL?
    private var scanning = false
    private var review: UninstallReview?
    private var reloadTimer: Timer?
    private let sizeQueue: OperationQueue = { let q = OperationQueue(); q.maxConcurrentOperationCount = 3; q.qualityOfService = .utility; return q }()

    private let table = NSTableView()
    private let search = NSSearchField()
    private let summary = NSTextField(labelWithString: "Looking for apps…")
    private let spinner = NSProgressIndicator()
    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let about = NSTextField(wrappingLabelWithString: "")
    private let facts = NSTextField(wrappingLabelWithString: "")
    private let hint = NSTextField(labelWithString: "Select an app to see what it is and to uninstall it.")
    private let uninstallButton = NSButton(title: "Uninstall…", target: nil, action: nil)
    private let revealButton = NSButton(title: "Show in Elxplorer", target: nil, action: nil)
    private let ownButton = NSButton(title: "", target: nil, action: nil)
    private let detail = NSStackView()

    private static let dateFormat: DateFormatter = { let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .none; return f }()

    convenience init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Uninstall Apps"
        window.minSize = NSSize(width: 760, height: 460)
        window.setFrameAutosaveName("ElxplorerUninstall")
        self.init(window: window)
        window.delegate = self
        build()
        if window.frame.origin == .zero { window.center() }
        rescan()
    }

    func windowWillClose(_ notification: Notification) {
        sizeQueue.cancelAllOperations()
        Self.shared = nil
    }

    // MARK: Layout

    private func build() {
        guard let content = window?.contentView else { return }
        search.placeholderString = "Search apps, developers or descriptions"
        search.delegate = self
        search.sendsSearchStringImmediately = true
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        let refresh = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")!, target: self, action: #selector(refreshPressed))
        refresh.bezelStyle = .texturedRounded
        refresh.toolTip = "Look for apps again"
        let top = NSStackView(views: [search, spinner, summary, NSView(), refresh])
        top.spacing = 10
        search.widthAnchor.constraint(equalToConstant: 300).isActive = true

        func column(_ id: String, _ title: String, _ width: CGFloat, sort: String? = nil, ascending: Bool = true) {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = width
            c.minWidth = 60
            if let sort { c.sortDescriptorPrototype = NSSortDescriptor(key: sort, ascending: ascending) }
            table.addTableColumn(c)
        }
        column("name", "Name", 220, sort: "name")
        column("about", "What it is", 380)
        column("developer", "Developer", 170, sort: "developer")
        column("size", "Size", 80, sort: "size", ascending: false)
        column("used", "Last opened", 110, sort: "used", ascending: false)
        table.tableColumns[3].headerCell.alignment = .right
        table.usesAlternatingRowBackgroundColors = true
        table.style = .inset
        table.rowHeight = 26
        table.allowsMultipleSelection = false
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(uninstallPressed)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autosaveName = "ElxplorerUninstallColumns"
        table.autosaveTableColumns = true
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder

        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 64).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 64).isActive = true
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        about.font = .systemFont(ofSize: 13)
        facts.font = .systemFont(ofSize: 11)
        facts.textColor = .secondaryLabelColor
        facts.isSelectable = true
        for b in [uninstallButton, revealButton, ownButton] { b.bezelStyle = .rounded; b.target = self }
        uninstallButton.action = #selector(uninstallPressed)
        uninstallButton.keyEquivalent = "\u{8}"
        uninstallButton.keyEquivalentModifierMask = .command
        revealButton.action = #selector(revealPressed)
        ownButton.action = #selector(ownUninstallerPressed)
        let text = NSStackView(views: [titleLabel, about, facts])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [uninstallButton, revealButton, ownButton])
        buttons.orientation = .vertical
        buttons.alignment = .trailing
        buttons.spacing = 6
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        detail.setViews([icon, text, buttons], in: .leading)
        detail.alignment = .top
        detail.spacing = 14
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center

        let bottom = NSView()
        for v in [detail, hint] { v.translatesAutoresizingMaskIntoConstraints = false; bottom.addSubview(v) }
        NSLayoutConstraint.activate([
            detail.leadingAnchor.constraint(equalTo: bottom.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: bottom.trailingAnchor),
            detail.topAnchor.constraint(equalTo: bottom.topAnchor),
            detail.bottomAnchor.constraint(lessThanOrEqualTo: bottom.bottomAnchor),
            hint.centerXAnchor.constraint(equalTo: bottom.centerXAnchor),
            hint.centerYAnchor.constraint(equalTo: bottom.centerYAnchor),
            bottom.heightAnchor.constraint(equalToConstant: 112),
        ])

        let line = NSBox()
        line.boxType = .separator
        for v in [top, scroll, line, bottom] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        NSLayoutConstraint.activate([
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
            line.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            line.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            bottom.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 14),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        showDetail()
    }

    // MARK: Data

    func rescan() {
        guard !scanning else { return }
        scanning = true
        spinner.startAnimation(nil)
        summary.stringValue = "Looking for apps…"
        sizeQueue.cancelAllOperations()
        DispatchQueue.global(qos: .userInitiated).async {
            let found = Uninstall.scan()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let keep = self.selected?.url
                    self.scanning = false
                    self.spinner.stopAnimation(nil)
                    self.apps = found
                    self.sizes = self.sizes.filter { path, _ in found.contains { $0.url.path == path } }
                    self.applyFilter()
                    if let keep, let row = self.shown.firstIndex(where: { $0.url == keep }) { self.table.selectRowIndexes([row], byExtendingSelection: false) }
                    self.measureSizes()
                    self.runPending()
                }
            }
        }
    }

    private func measureSizes() {
        for app in apps where sizes[app.url.path] == nil {
            let url = app.url
            sizeQueue.addOperation { [weak self] in
                let n = Uninstall.size(of: url)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.sizes[url.path] = n
                        self.scheduleReload()
                    }
                }
            }
        }
    }

    private func scheduleReload() {
        guard reloadTimer == nil else { return }
        reloadTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reloadTimer = nil
                let sortingBySize = self.table.sortDescriptors.first?.key == "size"
                if sortingBySize { self.applyFilter() } else {
                    self.table.reloadData(forRowIndexes: IndexSet(0..<self.shown.count), columnIndexes: [3])
                }
                self.updateSummary()
                if self.selected != nil { self.showDetail() }
            }
        }
    }

    private func applyFilter() {
        let keep = selected?.url
        let q = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        var list = q.isEmpty ? apps : apps.filter { app in
            [app.name, app.developer ?? "", app.bundleID, AppDescriptions.describe(app)].contains { $0.lowercased().contains(q) }
        }
        if let sort = table.sortDescriptors.first, let key = sort.key {
            let asc = sort.ascending
            list.sort { a, b in
                switch key {
                case "developer":
                    let x = a.developer ?? "\u{FFFF}", y = b.developer ?? "\u{FFFF}"
                    return x == y ? a.name.localizedStandardCompare(b.name) == .orderedAscending : (x.localizedStandardCompare(y) == .orderedAscending) == asc
                case "size":
                    let x = sizes[a.url.path] ?? -1, y = sizes[b.url.path] ?? -1
                    return asc ? x < y : x > y
                case "used":
                    let x = a.lastUsed ?? .distantPast, y = b.lastUsed ?? .distantPast
                    return asc ? x < y : x > y
                default:
                    return (a.name.localizedStandardCompare(b.name) == .orderedAscending) == asc
                }
            }
        }
        shown = list
        table.reloadData()
        if let keep, let row = shown.firstIndex(where: { $0.url == keep }) { table.selectRowIndexes([row], byExtendingSelection: false) }
        updateSummary()
        showDetail()
    }

    private func updateSummary() {
        guard !scanning else { return }
        let total = apps.reduce(Int64(0)) { $0 + (sizes[$1.url.path] ?? 0) }
        let measuring = apps.contains { sizes[$0.url.path] == nil }
        var text = "\(apps.count) apps"
        if total > 0 { text += " · " + Format.size(total) + (measuring ? " so far" : "") }
        if shown.count != apps.count { text = "\(shown.count) of " + text }
        summary.stringValue = text
    }

    private var selected: InstalledApp? { table.selectedRow >= 0 && table.selectedRow < shown.count ? shown[table.selectedRow] : nil }

    private func iconFor(_ url: URL) -> NSImage {
        if let i = icons[url.path] { return i }
        let i = NSWorkspace.shared.icon(forFile: url.path)
        icons[url.path] = i
        return i
    }

    private func showDetail() {
        guard let app = selected else { detail.isHidden = true; hint.isHidden = false; return }
        detail.isHidden = false
        hint.isHidden = true
        icon.image = iconFor(app.url)
        titleLabel.stringValue = app.version.isEmpty ? app.name : "\(app.name)  \(app.version)"
        about.stringValue = AppDescriptions.describe(app)
        var bits: [String] = []
        if let d = app.developer { bits.append("By \(d)") }
        if app.fromAppStore { bits.append("Mac App Store") }
        if let s = sizes[app.url.path] { bits.append(Format.size(s)) }
        if let used = app.lastUsed { bits.append("Last opened " + Self.dateFormat.string(from: used)) } else { bits.append("No record of being opened") }
        var text = bits.joined(separator: " · ") + "\n" + Home.abbreviate(app.url.path)
        if !app.bundleID.isEmpty { text += " · " + app.bundleID }
        if let why = app.whyNot { text += "\n" + why }
        facts.stringValue = text
        uninstallButton.isEnabled = app.canRemove
        if let own = app.ownUninstaller {
            ownButton.title = "Open “\(own.deletingPathExtension().lastPathComponent)”"
            ownButton.toolTip = "The developer's own uninstaller; it can also remove drivers and system parts."
            ownButton.isHidden = false
        } else {
            ownButton.isHidden = true
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, row < shown.count else { return nil }
        let app = shown[row]
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? Self.cell(id, withIcon: id.rawValue == "name")
        let dim = !app.canRemove
        switch id.rawValue {
        case "name":
            cell.imageView?.image = iconFor(app.url)
            cell.textField?.stringValue = app.name
        case "about":
            cell.textField?.stringValue = AppDescriptions.describe(app)
            cell.toolTip = AppDescriptions.describe(app)
        case "developer":
            cell.textField?.stringValue = app.developer ?? "—"
        case "size":
            cell.textField?.stringValue = sizes[app.url.path].map(Format.size) ?? "…"
            cell.textField?.alignment = .right
        default:
            cell.textField?.stringValue = app.lastUsed.map(Self.dateFormat.string(from:)) ?? "—"
        }
        cell.textField?.textColor = dim || id.rawValue != "name" ? .secondaryLabelColor : .labelColor
        if id.rawValue == "about" && !dim { cell.textField?.textColor = .labelColor }
        return cell
    }

    static func cell(_ id: NSUserInterfaceItemIdentifier, withIcon: Bool) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        if withIcon {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 20), image.heightAnchor.constraint(equalToConstant: 20),
                text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
            ])
        } else {
            text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2).isActive = true
        }
        NSLayoutConstraint.activate([
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { showDetail() }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { applyFilter() }
    func controlTextDidChange(_ obj: Notification) { applyFilter() }

    // MARK: Actions

    @objc private func refreshPressed() { rescan() }

    @objc private func revealPressed() {
        guard let app = selected else { return }
        (NSApp.delegate as? AppDelegate)?.reveal(app.url)
    }

    @objc private func ownUninstallerPressed() {
        guard let own = selected?.ownUninstaller else { return }
        NSWorkspace.shared.open(own)
    }

    private func runPending() {
        guard let url = pending, !scanning, !apps.isEmpty else { return }
        pending = nil
        let path = url.resolvingSymlinksInPath().path
        guard let row = shown.firstIndex(where: { $0.url.resolvingSymlinksInPath().path == path }) else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        uninstallPressed()
    }

    @objc private func uninstallPressed() {
        guard let app = selected, let window, review == nil else { return }
        if let why = app.whyNot {
            let alert = NSAlert()
            alert.messageText = "\(app.name) can't be uninstalled"
            alert.informativeText = why
            alert.beginSheetModal(for: window)
            return
        }
        if !Self.snapshotting, Uninstall.isRunning(app) {
            let alert = NSAlert()
            alert.messageText = "\(app.name) is open"
            alert.informativeText = "It has to quit before it can be uninstalled. If it has unsaved work, it will ask you first."
            alert.addButton(withTitle: "Quit \(app.name)")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] answer in
                guard answer == .alertFirstButtonReturn, let self else { return }
                if Uninstall.quit(app) { self.openReview(app) } else { self.offerForceQuit(app) }
            }
            return
        }
        openReview(app)
    }

    private func offerForceQuit(_ app: InstalledApp) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "\(app.name) didn't quit"
        alert.informativeText = "It may be waiting for you to save something. Force quitting loses anything unsaved in it."
        alert.addButton(withTitle: "Force Quit")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .alertFirstButtonReturn, let self else { return }
            if Uninstall.quit(app, force: true) { self.openReview(app) }
        }
    }

    private func openReview(_ app: InstalledApp) {
        guard let window else { return }
        let review = UninstallReview(app: app, among: apps)
        self.review = review
        review.finished = { [weak self] outcome in
            guard let self else { return }
            self.review = nil
            if let outcome { self.report(app, outcome) }
        }
        window.beginSheet(review.window)
    }

    private func report(_ app: InstalledApp, _ outcome: UninstallReview.Outcome) {
        guard let window else { return }
        let alert = NSAlert()
        let appGone = !outcome.failed.contains { $0.path == app.url.path || app.url.path.hasPrefix($0.path + "/") }
        alert.messageText = appGone ? "\(app.name) is uninstalled" : "\(app.name) wasn't removed"
        var text = "\(outcome.moved) item\(outcome.moved == 1 ? "" : "s")"
        if outcome.bytes > 0 { text += " (\(Format.size(outcome.bytes)))" }
        text += outcome.moved == 1 ? " is in the Trash." : " are in the Trash."
        text += " You can put them back from there until you empty it."
        if !outcome.failed.isEmpty {
            text += "\n\nThese couldn't be moved:\n" + outcome.failed.prefix(8).map { "• " + Home.abbreviate($0.path) }.joined(separator: "\n")
            if outcome.failed.count > 8 { text += "\n…and \(outcome.failed.count - 8) more" }
            if let reason = outcome.reason { text += "\n\n" + reason }
        }
        alert.informativeText = text
        alert.beginSheetModal(for: window)
        rescan()
    }
}

/// The sheet listing everything that will go.
@MainActor
final class UninstallReview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Outcome { var moved: Int; var bytes: Int64; var failed: [URL]; var reason: String? }

    let app: InstalledApp
    let window: NSWindow
    var finished: ((Outcome?) -> Void)?
    private var items: [Leftover] = []
    private var loading = true
    private var copying = false
    private let table = ReviewTable()
    private let info = NSTextField(wrappingLabelWithString: "")
    private let total = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let trashButton = NSButton(title: "Move to Trash", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy To…", target: nil, action: nil)
    private let showButton = NSButton(title: "Show in Elxplorer", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    init(app: InstalledApp, among apps: [InstalledApp]) {
        self.app = app
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 560), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.minSize = NSSize(width: 700, height: 380)
        super.init()
        build()
        DispatchQueue.global(qos: .userInitiated).async {
            var found = Uninstall.leftovers(for: app, among: apps)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.items = found
                    self.loading = false
                    self.spinner.stopAnimation(nil)
                    self.table.reloadData()
                    self.refresh()
                }
            }
            for i in found.indices { found[i].size = Uninstall.size(of: found[i].url) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    for (i, item) in found.enumerated() where i < self.items.count && self.items[i].url == item.url { self.items[i].size = item.size }
                    self.table.reloadData(forRowIndexes: IndexSet(0..<self.items.count), columnIndexes: [3])
                    self.refresh()
                }
            }
        }
    }

    private func build() {
        guard let content = window.contentView else { return }
        let image = NSImageView(image: NSWorkspace.shared.icon(forFile: app.url.path))
        image.widthAnchor.constraint(equalToConstant: 48).isActive = true
        image.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let title = NSTextField(labelWithString: "Uninstall \(app.name)")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        info.stringValue = "Looking for the files \(app.name) keeps on this Mac…"
        info.textColor = .secondaryLabelColor
        let heading = NSStackView(views: [title, info])
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 3
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let head = NSStackView(views: [image, heading, NSView(), spinner])
        head.alignment = .centerY
        head.spacing = 12

        func column(_ id: String, _ title: String, _ width: CGFloat) {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = width
            c.minWidth = id == "check" ? 24 : 60
            table.addTableColumn(c)
        }
        column("check", "", 24)
        column("item", "Item", 420)
        column("kind", "Kind", 160)
        column("size", "Size", 80)
        column("note", "Note", 220)
        table.tableColumns[0].resizingMask = []
        table.tableColumns[3].headerCell.alignment = .right
        table.rowHeight = 36
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(showPressed)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.toggle = { [weak self] in self?.toggleSelected() }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        for b in [trashButton, copyButton, showButton, cancelButton] { b.bezelStyle = .rounded; b.target = self }
        trashButton.action = #selector(trashPressed)
        trashButton.keyEquivalent = "\r"
        trashButton.hasDestructiveAction = true
        copyButton.action = #selector(copyPressed)
        copyButton.toolTip = "Copy the selected items (or all of them) to a folder before they go"
        showButton.action = #selector(showPressed)
        cancelButton.action = #selector(cancelPressed)
        cancelButton.keyEquivalent = "\u{1b}"
        total.textColor = .secondaryLabelColor
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [copyButton, showButton, status, NSView(), total, cancelButton, trashButton])
        buttons.spacing = 8

        for v in [head, scroll, buttons] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        NSLayoutConstraint.activate([
            head.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            head.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            head.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 14),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 14),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
        ])
        refresh()
    }

    private func refresh() {
        let ticked = items.filter(\.remove)
        let bytes = ticked.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
        let measuring = ticked.contains { $0.size == nil }
        if !loading {
            var text = "\(items.count) item\(items.count == 1 ? "" : "s") found. Ticked items go to the Trash; untick anything you want to keep. "
            text += "To keep a copy, select rows and choose Copy To…, or drag them to a folder."
            if items.contains(where: { !$0.remove && $0.note != nil }) { text += " Unticked ones may be shared with other apps." }
            if ticked.contains(where: \.needsPassword) { text += " Some are system files: Finder will ask for your password." }
            info.stringValue = text
        }
        total.stringValue = loading ? "" : "\(ticked.count) of \(items.count) to remove" + (bytes > 0 ? " · \(Format.size(bytes))" + (measuring ? "+" : "") : "")
        trashButton.isEnabled = !loading && !copying && !ticked.isEmpty
        copyButton.isEnabled = !loading && !copying && !items.isEmpty
        showButton.isEnabled = !loading && !items.isEmpty
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, row < items.count else { return nil }
        let item = items[row]
        switch id.rawValue {
        case "check":
            let box = (tableView.makeView(withIdentifier: id, owner: self) as? NSButton) ?? {
                let b = NSButton(checkboxWithTitle: "", target: self, action: #selector(checkPressed(_:)))
                b.identifier = id
                return b
            }()
            box.state = item.remove ? .on : .off
            box.tag = row
            return box
        case "item":
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? ItemCell) ?? ItemCell(id)
            cell.imageView?.image = NSWorkspace.shared.icon(forFile: item.url.path)
            cell.textField?.stringValue = item.url.lastPathComponent
            cell.path.stringValue = Home.abbreviate(item.url.deletingLastPathComponent().path)
            cell.toolTip = item.url.path
            return cell
        default:
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? Uninstaller.cell(id, withIcon: false)
            switch id.rawValue {
            case "kind": cell.textField?.stringValue = item.kind + (item.needsPassword ? " 🔒" : "")
            case "size":
                cell.textField?.stringValue = item.size.map(Format.size) ?? "…"
                cell.textField?.alignment = .right
            default:
                cell.textField?.stringValue = item.note ?? ""
                cell.toolTip = item.note
            }
            cell.textField?.textColor = .secondaryLabelColor
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        row < items.count ? items[row].url as NSURL : nil
    }

    @objc private func checkPressed(_ sender: NSButton) {
        guard sender.tag < items.count else { return }
        let rows = table.selectedRowIndexes.contains(sender.tag) ? table.selectedRowIndexes : [sender.tag]
        for r in rows where r < items.count { items[r].remove = sender.state == .on }
        table.reloadData(forRowIndexes: rows, columnIndexes: [0])
        refresh()
    }

    /// Space bar: tick or untick the selected rows together.
    private func toggleSelected() {
        let rows = table.selectedRowIndexes.filter { $0 < items.count }
        guard let first = rows.first else { return }
        let on = !items[first].remove
        for r in rows { items[r].remove = on }
        table.reloadData(forRowIndexes: IndexSet(rows), columnIndexes: [0])
        refresh()
    }

    private var chosen: [Leftover] {
        let rows = table.selectedRowIndexes.filter { $0 < items.count }
        return rows.isEmpty ? items : rows.map { items[$0] }
    }

    // MARK: Actions

    @objc private func showPressed() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRowIndexes.first ?? 0
        guard row < items.count else { return }
        (NSApp.delegate as? AppDelegate)?.reveal(items[row].url)
    }

    @objc private func copyPressed() {
        let picked = chosen
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Copy Here"
        panel.message = "Choose where to save copies of \(picked.count == items.count ? "all \(picked.count) items" : picked.count == 1 ? "“\(picked[0].url.lastPathComponent)”" : "\(picked.count) items")."
        panel.directoryURL = Home.url.appendingPathComponent("Desktop")
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .OK, let dest = panel.url, let self else { return }
            self.copy(picked, to: dest)
        }
    }

    private func copy(_ picked: [Leftover], to dest: URL) {
        // Two items can share a name ("com.foo.app" in Caches and in WebKit): the second gets its kind added.
        var used = Set<String>()
        var plan: [(from: URL, to: URL)] = []
        for item in picked {
            var name = item.url.lastPathComponent
            if used.contains(name.lowercased()) || FileManager.default.fileExists(atPath: dest.appendingPathComponent(name).path) {
                let ext = item.url.pathExtension, stem = item.url.deletingPathExtension().lastPathComponent
                name = stem + " (\(item.kind))" + (ext.isEmpty ? "" : "." + ext)
                var n = 2
                while used.contains(name.lowercased()) || FileManager.default.fileExists(atPath: dest.appendingPathComponent(name).path) {
                    name = stem + " (\(item.kind) \(n))" + (ext.isEmpty ? "" : "." + ext); n += 1
                }
            }
            used.insert(name.lowercased())
            plan.append((item.url, dest.appendingPathComponent(name)))
        }
        copying = true
        status.stringValue = "Copying…"
        refresh()
        Transfers.start(Transfer(title: "Copies from \(app.name)", plan: plan, move: false)) { [weak self] result in
            guard let self else { return }
            self.copying = false
            let made = result.made.count
            self.status.stringValue = made > 0 ? "Copied \(made) item\(made == 1 ? "" : "s") to “\(dest.lastPathComponent)”." : ""
            self.refresh()
            if !result.errors.isEmpty {
                let alert = NSAlert()
                alert.messageText = "Some items couldn't be copied"
                alert.informativeText = result.errors.prefix(8).joined(separator: "\n") + "\n\nSystem files may need to be copied in Elxplorer with your password, or left in place."
                alert.beginSheetModal(for: self.window)
            }
        }
    }

    @objc private func cancelPressed() { close(nil) }

    @objc private func trashPressed() {
        let ticked = items.filter(\.remove)
        guard !ticked.isEmpty else { return }
        if Uninstaller.snapshotting { return close(nil) }
        for b in [trashButton, copyButton, cancelButton] { b.isEnabled = false }
        status.stringValue = "Moving to the Trash…"
        spinner.startAnimation(nil)
        // Inner items first, so a folder's contents never vanish under a file listed separately.
        let urls = ticked.map(\.url).sorted { $0.path.count > $1.path.count }
        Uninstall.trash(urls) { [weak self] failed, reason in
            guard let self else { return }
            let failedPaths = Set(failed.map(\.path))
            let moved = ticked.filter { !failedPaths.contains($0.url.path) }
            self.close(Outcome(moved: moved.count, bytes: moved.reduce(Int64(0)) { $0 + ($1.size ?? 0) }, failed: failed, reason: reason))
        }
    }

    private func close(_ outcome: Outcome?) {
        window.sheetParent?.endSheet(window)
        window.orderOut(nil)
        finished?(outcome)
        finished = nil
    }
}

/// Space ticks the selection; the rest is a plain table.
final class ReviewTable: NSTableView {
    var toggle: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " { toggle?() } else { super.keyDown(with: event) }
    }
}

/// Icon, name, and the folder it's in underneath.
final class ItemCell: NSTableCellView {
    let path = NSTextField(labelWithString: "")
    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        let image = NSImageView()
        let name = NSTextField(labelWithString: "")
        name.lineBreakMode = .byTruncatingMiddle
        path.lineBreakMode = .byTruncatingMiddle
        path.font = .systemFont(ofSize: 11)
        path.textColor = .secondaryLabelColor
        for v in [image, name, path] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        imageView = image
        textField = name
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            image.centerYAnchor.constraint(equalTo: centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 24), image.heightAnchor.constraint(equalToConstant: 24),
            name.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 8),
            name.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            name.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            path.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            path.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            path.topAnchor.constraint(equalTo: centerYAnchor, constant: 1),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}
