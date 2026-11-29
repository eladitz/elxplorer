// The Clean Up window: pick a folder or drive, scan, then four lists: Biggest Files, Duplicates, Junk and Ticked. Every
// row says what the file is. Tick what should go and Move to Trash; "More Info" asks Claude whether the selected
// item is safe to remove. Junk that's known to be safe starts ticked; nothing else does.

import AppKit
import Quartz

@MainActor
final class Cleaner: NSWindowController, NSWindowDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate {
    static var shared: Cleaner?
    static var snapshotDone: (() -> Void)?

    static func show(_ folder: URL? = nil) {
        let w = shared ?? Cleaner()
        shared = w
        w.showWindow(nil)
        w.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let folder { w.root = folder; w.fillPlaces(); w.startScan() }
    }

    final class Node: NSObject {
        let item: CleanItem?
        let group: DuplicateGroup?
        var children: [Node]
        init(item: CleanItem) { self.item = item; group = nil; children = [] }
        init(group: DuplicateGroup) { item = nil; self.group = group; children = group.copies.map(Node.init(item:)) }
    }

    enum Mode: Int { case biggest, duplicates, junk, ticked }

    private var root = Home.url
    private var result: CleanScan.Result?
    private var scan: CleanScan?
    private var timer: Timer?
    private var mode = Mode.biggest
    private var nodes: [Node] = []
    private var ticked = Set<String>()
    private var answers: [String: AICheck.Answer] = [:]
    private var asking = Set<String>()

    private let places = NSPopUpButton()
    private let scanButton = NSButton(title: "Scan", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let status = NSTextField(labelWithString: "")
    private let tabs = NSSegmentedControl(labels: ["Biggest Files", "Duplicates", "Junk", "Ticked"], trackingMode: .selectOne, target: nil, action: nil)
    private let outline = CleanOutline()
    private let icon = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let whyLabel = NSTextField(wrappingLabelWithString: "")
    private let aiLabel = NSTextField(wrappingLabelWithString: "")
    private let moreButton = NSButton(title: "More Info", target: nil, action: nil)
    private let showButton = NSButton(title: "Show in Elxplorer", target: nil, action: nil)
    private let extraButton = NSButton(title: "Tick Extra Copies", target: nil, action: nil)
    private let tickAllButton = NSButton(title: "Tick All", target: nil, action: nil)
    private let untickAllButton = NSButton(title: "Untick All", target: nil, action: nil)
    private let total = NSTextField(labelWithString: "")
    private let trashButton = NSButton(title: "Move to Trash…", target: nil, action: nil)
    private let detail = NSStackView()
    private let empty = NSTextField(labelWithString: "")

    private static let dates: DateFormatter = { let f = DateFormatter(); f.dateStyle = .medium; return f }()

    convenience init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Clean Up"
        window.minSize = NSSize(width: 800, height: 500)
        window.setFrameAutosaveName("ElxplorerCleanUp")
        self.init(window: window)
        window.delegate = self
        build()
        if window.frame.origin == .zero { window.center() }
        fillPlaces()
        refresh()
    }

    func windowWillClose(_ notification: Notification) {
        scan?.stop()
        timer?.invalidate()
        Self.shared = nil
    }

    // MARK: Layout

    private func build() {
        guard let content = window?.contentView else { return }
        places.target = self
        places.action = #selector(placeChosen)
        scanButton.bezelStyle = .rounded
        scanButton.target = self
        scanButton.action = #selector(scanPressed)
        scanButton.keyEquivalent = "\r"
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingMiddle
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let top = NSStackView(views: [NSTextField(labelWithString: "Scan:"), places, scanButton, spinner, status])
        top.spacing = 8
        places.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        tabs.target = self
        tabs.action = #selector(tabChosen)
        tabs.selectedSegment = 0
        tabs.segmentDistribution = .fillEqually

        func column(_ id: String, _ title: String, _ width: CGFloat) {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = width
            c.minWidth = id == "check" ? 24 : 60
            outline.addTableColumn(c)
        }
        column("check", "", 24)
        column("item", "Name", 340)
        column("why", "What it is", 420)
        column("size", "Size", 90)
        column("date", "Modified", 110)
        outline.tableColumns[0].resizingMask = []
        outline.tableColumns[1].sortDescriptorPrototype = NSSortDescriptor(key: "name", ascending: true)
        outline.tableColumns[3].sortDescriptorPrototype = NSSortDescriptor(key: "size", ascending: false)
        outline.tableColumns[4].sortDescriptorPrototype = NSSortDescriptor(key: "date", ascending: false)
        outline.tableColumns[3].headerCell.alignment = .right
        outline.outlineTableColumn = outline.tableColumns[1]
        outline.rowHeight = 36
        outline.style = .inset
        outline.usesAlternatingRowBackgroundColors = true
        outline.allowsMultipleSelection = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(showPressed)
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.indentationPerLevel = 14
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        // Dragging up or down marks rows; dragging sideways drags the files out.
        outline.verticalMotionCanBeginDrag = false
        outline.toggle = { [weak self] in self?.spacePressed() }
        outline.contextMenu = { [weak self] in self?.contextMenu() }
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        empty.textColor = .secondaryLabelColor
        empty.alignment = .center

        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 48).isActive = true
        nameLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        aiLabel.font = .systemFont(ofSize: 12)
        let text = NSStackView(views: [nameLabel, whyLabel, aiLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        detail.setViews([icon, text], in: .leading)
        detail.alignment = .top
        detail.spacing = 12

        for b in [moreButton, showButton, tickAllButton, untickAllButton, extraButton, trashButton] { b.bezelStyle = .rounded; b.target = self }
        tickAllButton.action = #selector(tickAllPressed)
        tickAllButton.toolTip = "Tick everything in this list"
        untickAllButton.action = #selector(untickAllPressed)
        untickAllButton.toolTip = "Untick everything in this list"
        moreButton.action = #selector(morePressed)
        moreButton.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        moreButton.imagePosition = .imageLeading
        moreButton.toolTip = "Ask Claude whether the selected item is safe to remove"
        showButton.action = #selector(showPressed)
        extraButton.action = #selector(extraPressed)
        extraButton.toolTip = "In every group, tick all copies but the oldest"
        trashButton.action = #selector(trashPressed)
        trashButton.hasDestructiveAction = true
        total.textColor = .secondaryLabelColor
        let bar = NSStackView(views: [moreButton, showButton, tickAllButton, untickAllButton, extraButton, NSView(), total, trashButton])
        bar.spacing = 8

        let line = NSBox()
        line.boxType = .separator
        for v in [top, tabs, scroll, empty, line, detail, bar] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        NSLayoutConstraint.activate([
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -16),
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            tabs.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 8),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            line.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            line.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            detail.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            detail.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            detail.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 12),
            detail.heightAnchor.constraint(equalToConstant: 96),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            bar.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 8),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
    }

    /// Home, the startup disk, each other drive, the folder last scanned, and Choose Folder….
    private func fillPlaces() {
        places.removeAllItems()
        var urls = [Home.url, URL(fileURLWithPath: "/")]
        let drives = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        urls += drives.filter { $0.path.hasPrefix("/Volumes/") }
        if !urls.contains(root) { urls.append(root) }
        for url in urls {
            let title = url.path == "/" ? "Startup Disk (\(FileManager.default.displayName(atPath: "/")))" : url == Home.url ? "Home Folder" : FileManager.default.displayName(atPath: url.path)
            places.addItem(withTitle: title)
            places.lastItem?.representedObject = url
            places.lastItem?.image = { let i = NSWorkspace.shared.icon(forFile: url.path); i.size = NSSize(width: 16, height: 16); return i }()
            places.lastItem?.toolTip = url.path
        }
        places.menu?.addItem(.separator())
        places.addItem(withTitle: "Choose Folder…")
        places.selectItem(at: urls.firstIndex(of: root) ?? 0)
    }

    @objc private func placeChosen() {
        guard let url = places.selectedItem?.representedObject as? URL else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.prompt = "Scan"
            panel.beginSheetModal(for: window!) { [weak self] answer in
                guard let self else { return }
                if answer == .OK, let url = panel.url { self.root = url }
                self.fillPlaces()
            }
            return
        }
        root = url
    }

    // MARK: Scanning

    @objc private func scanPressed() {
        if let scan { scan.stop(); return }
        startScan()
    }

    func startScan() {
        let job = CleanScan(root: root)
        scan = job
        result = nil
        ticked = []
        answers = [:]
        scanButton.title = "Stop"
        spinner.startAnimation(nil)
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let p = self.scan?.progress else { return }
                self.status.stringValue = "\(p.phase): \(p.files.formatted()) files, \(Format.size(p.bytes))" + (p.folder.isEmpty ? "" : " · " + Home.abbreviate(p.folder))
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            Explain.loadApps()
            var r = job.run()
            // What each file is, worked out here so the list never waits on it.
            // Junk already says best what it is ("an unfinished download"); duplicates say they are one.
            var junkWhy: [String: String] = [:]
            for j in r.junk { junkWhy[j.url.path] = j.why }
            var copies: [String: Int] = [:]
            for g in r.duplicates { for c in g.copies { copies[c.url.path] = g.copies.count } }
            for i in r.biggest.indices {
                let it = r.biggest[i]
                var why = junkWhy[it.url.path] ?? Explain.describe(it.url, isFolder: it.isFolder)
                if let n = copies[it.url.path] { why = "One of \(n) identical copies (see Duplicates). " + why }
                r.biggest[i].why = why
            }
            for g in r.duplicates.indices {
                for c in r.duplicates[g].copies.indices {
                    r.duplicates[g].copies[c].why = Explain.describe(r.duplicates[g].copies[c].url, isFolder: false)
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.finished(r, job) }
            }
        }
    }

    private func finished(_ r: CleanScan.Result, _ job: CleanScan) {
        guard job === scan else { return }
        scan = nil
        timer?.invalidate()
        timer = nil
        spinner.stopAnimation(nil)
        scanButton.title = "Scan"
        result = r
        ticked = Set(r.junk.filter(\.safe).map(\.url.path))
        var text = r.stopped ? "Stopped after \(r.files.formatted()) files." : "Looked at \(r.files.formatted()) files in \(Home.abbreviate(root.path))."
        if r.unreadable > 50 { text += " Some folders couldn't be read; Full Disk Access lets Elxplorer see them." }
        status.stringValue = text
        refresh()
        Self.snapshotDone?()
    }

    // MARK: Lists

    @objc private func tabChosen() {
        mode = Mode(rawValue: tabs.selectedSegment) ?? .biggest
        refresh()
    }

    private func updateLabels() {
        let r = result
        tabs.setLabel("Biggest Files" + (r.map { " (\($0.biggest.count))" } ?? ""), forSegment: 0)
        let wasted = r?.duplicates.reduce(Int64(0)) { $0 + $1.wasted } ?? 0
        tabs.setLabel("Duplicates" + (r.map { " (\($0.duplicates.count) group\($0.duplicates.count == 1 ? "" : "s") · \(Format.size(wasted)) extra)" } ?? ""), forSegment: 1)
        let junk = r?.junk.reduce(Int64(0)) { $0 + $1.size } ?? 0
        tabs.setLabel("Junk" + (r == nil ? "" : " (\(Format.size(junk)))"), forSegment: 2)
        let chosen = tickedItems
        tabs.setLabel("Ticked" + (r == nil ? "" : " (\(chosen.count) · \(Format.size(chosen.reduce(Int64(0)) { $0 + $1.size })))"), forSegment: 3)
    }

    /// The list's order, from the column header the user clicked (biggest first until then).
    private func sorted(_ items: [CleanItem]) -> [CleanItem] {
        guard let d = outline.sortDescriptors.first, let key = d.key else { return items }
        let up = d.ascending
        switch key {
        case "name": return items.sorted { ($0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending) == up }
        case "date": return items.sorted { (($0.modified ?? .distantPast) < ($1.modified ?? .distantPast)) == up }
        default: return items.sorted { ($0.size < $1.size) == up }
        }
    }

    private func refresh() {
        let r = result
        updateLabels()
        switch mode {
        case .biggest: nodes = sorted(r?.biggest ?? []).map(Node.init(item:))
        case .duplicates:
            var groups = r?.duplicates ?? []
            if let d = outline.sortDescriptors.first, let key = d.key {
                let firsts = Dictionary(uniqueKeysWithValues: groups.indices.map { ($0, groups[$0].copies[0]) })
                let order = sorted(Array(firsts.values)).map(\.url.path)
                let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
                groups.sort { key == "size" ? (($0.wasted < $1.wasted) == d.ascending) : (rank[$0.copies[0].url.path] ?? 0) < (rank[$1.copies[0].url.path] ?? 0) }
            }
            nodes = groups.map(Node.init(group:))
        case .junk: nodes = sorted(r?.junk ?? []).map(Node.init(item:))
        case .ticked: nodes = sorted(tickedItems.sorted { $0.size > $1.size }).map(Node.init(item:))
        }
        outline.reloadData()
        if mode == .duplicates { outline.expandItem(nil, expandChildren: true) }
        empty.isHidden = !nodes.isEmpty
        empty.stringValue = scan != nil ? "Scanning…" : r == nil ? "Choose a folder or drive and press Scan." :
            mode == .duplicates ? "No duplicate files of 1 MB or more." : mode == .junk ? "No junk found here." :
            mode == .ticked ? "Nothing is ticked. Tick files in the other lists and they'll gather here." : "No files of 1 MB or more."
        extraButton.isHidden = mode != .duplicates
        updateTotal()
        showDetail()
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        let keep = Set(selectedItems.map(\.url.path))
        refresh()
        let rows = IndexSet((0..<outline.numberOfRows).filter { keep.contains((outline.item(atRow: $0) as? Node)?.item?.url.path ?? "") })
        outline.selectRowIndexes(rows, byExtendingSelection: false)
    }

    /// Everything ticked, each file once.
    private var tickedItems: [CleanItem] {
        var seen = Set<String>()
        return allItems.filter { ticked.contains($0.url.path) && seen.insert($0.url.path).inserted }
    }

    /// The files in the rows given; a duplicate group's row stands for all its copies.
    private func items(inRows rows: IndexSet) -> [CleanItem] {
        rows.flatMap { r -> [CleanItem] in
            guard let node = outline.item(atRow: r) as? Node else { return [] }
            return node.item.map { [$0] } ?? node.group?.copies ?? []
        }
    }

    private func setTicked(_ items: [CleanItem], _ on: Bool) {
        for it in items { if on { ticked.insert(it.url.path) } else { ticked.remove(it.url.path) } }
        outline.reloadData(forRowIndexes: IndexSet(0..<outline.numberOfRows), columnIndexes: [0])
        updateTotal()
    }

    private var allItems: [CleanItem] {
        guard let r = result else { return [] }
        return r.biggest + r.duplicates.flatMap(\.copies) + r.junk
    }

    private func updateTotal() {
        var seen = Set<String>()
        let chosen = allItems.filter { ticked.contains($0.url.path) && seen.insert($0.url.path).inserted }
        let bytes = chosen.reduce(Int64(0)) { $0 + $1.size }
        updateLabels()
        let shown = items(inRows: IndexSet(0..<outline.numberOfRows))
        tickAllButton.isEnabled = shown.contains { !ticked.contains($0.url.path) }
        untickAllButton.isEnabled = shown.contains { ticked.contains($0.url.path) }
        total.stringValue = chosen.isEmpty ? "Nothing ticked" : "\(chosen.count) ticked · \(Format.size(bytes))"
        trashButton.isEnabled = !chosen.isEmpty && scan == nil
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Node)?.children.count ?? (item == nil ? nodes.count : 0)
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Node)?.children[index] ?? nodes[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.group != nil }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node, let id = tableColumn?.identifier else { return nil }
        if let group = node.group {
            switch id.rawValue {
            case "item":
                let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? ItemCell) ?? ItemCell(id)
                let first = group.copies[0].url
                cell.imageView?.image = NSWorkspace.shared.icon(forFile: first.path)
                cell.textField?.stringValue = first.lastPathComponent
                cell.path.stringValue = "\(group.copies.count) identical copies"
                return cell
            case "why", "size":
                let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? Uninstaller.cell(id, withIcon: false)
                cell.textField?.stringValue = id.rawValue == "size" ? Format.size(group.wasted) + " extra" : group.copies[0].why
                cell.textField?.alignment = id.rawValue == "size" ? .right : .left
                cell.textField?.textColor = .secondaryLabelColor
                cell.toolTip = nil
                return cell
            default: return nil
            }
        }
        guard let it = node.item else { return nil }
        switch id.rawValue {
        case "check":
            let box = (outlineView.makeView(withIdentifier: id, owner: self) as? NSButton) ?? {
                let b = NSButton(checkboxWithTitle: "", target: self, action: #selector(checkPressed(_:)))
                b.identifier = id
                return b
            }()
            box.state = ticked.contains(it.url.path) ? .on : .off
            box.tag = outlineView.row(forItem: node)
            return box
        case "item":
            let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? ItemCell) ?? ItemCell(id)
            cell.imageView?.image = NSWorkspace.shared.icon(forFile: it.url.path)
            cell.textField?.stringValue = it.url.lastPathComponent
            cell.path.stringValue = Home.abbreviate(it.url.deletingLastPathComponent().path)
            cell.toolTip = it.url.path
            return cell
        default:
            let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? Uninstaller.cell(id, withIcon: false)
            cell.textField?.alignment = .left
            cell.textField?.textColor = .secondaryLabelColor
            cell.toolTip = nil
            switch id.rawValue {
            case "why":
                var text = it.why
                if let a = answers[it.url.path] { text = "AI: \(a.verdict.rawValue). " + text }
                cell.textField?.stringValue = text
                cell.textField?.textColor = .labelColor
                cell.toolTip = it.why
            case "size":
                cell.textField?.stringValue = Format.size(it.size)
                cell.textField?.alignment = .right
            default:
                cell.textField?.stringValue = it.modified.map(Self.dates.string(from:)) ?? ""
            }
            return cell
        }
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        (item as? Node)?.item.map { $0.url as NSURL }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) { showDetail() }

    @objc private func checkPressed(_ sender: NSButton) {
        let rows = outline.selectedRowIndexes.contains(sender.tag) ? outline.selectedRowIndexes : [sender.tag]
        setTicked(items(inRows: rows), sender.state == .on)
    }

    /// Space: tick the selected rows, or untick them if they're all ticked already.
    private func spacePressed() {
        let chosen = items(inRows: outline.selectedRowIndexes)
        guard !chosen.isEmpty else { return }
        setTicked(chosen, !chosen.allSatisfy { ticked.contains($0.url.path) })
    }

    @objc private func tickAllPressed() { setTicked(items(inRows: IndexSet(0..<outline.numberOfRows)), true) }
    @objc private func untickAllPressed() {
        setTicked(items(inRows: IndexSet(0..<outline.numberOfRows)), false)
        if mode == .ticked { refresh() }
    }
    @objc private func tickSelected() { setTicked(items(inRows: outline.selectedRowIndexes), true) }
    @objc private func untickSelected() { setTicked(items(inRows: outline.selectedRowIndexes), false) }
    @objc private func copyPaths() {
        let paths = items(inRows: outline.selectedRowIndexes).map(\.url.path)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }
    @objc private func quickLookPressed() {
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible { panel.orderOut(nil) } else { panel.makeKeyAndOrderFront(nil) }
    }

    /// Right-click: works on the clicked row, or on every selected row if it's one of them.
    private func contextMenu() -> NSMenu? {
        let row = outline.clickedRow
        guard row >= 0 else { return nil }
        if !outline.selectedRowIndexes.contains(row) { outline.selectRowIndexes([row], byExtendingSelection: false) }
        let chosen = items(inRows: outline.selectedRowIndexes)
        let n = chosen.count == 1 ? "" : " \(chosen.count) Items"
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ on: Bool = true) {
            let i = menu.addItem(withTitle: title, action: on ? action : nil, keyEquivalent: "")
            i.target = self
        }
        add("Tick" + n, #selector(tickSelected), chosen.contains { !ticked.contains($0.url.path) })
        add("Untick" + n, #selector(untickSelected), chosen.contains { ticked.contains($0.url.path) })
        menu.addItem(.separator())
        add("Tick All in This List", #selector(tickAllPressed), tickAllButton.isEnabled)
        add("Untick All in This List", #selector(untickAllPressed), untickAllButton.isEnabled)
        menu.addItem(.separator())
        add("More Info", #selector(morePressed), moreButton.isEnabled)
        add("Quick Look", #selector(quickLookPressed), chosen.count == 1)
        add("Show in Elxplorer", #selector(showPressed))
        add(chosen.count == 1 ? "Copy Path" : "Copy Paths", #selector(copyPaths))
        return menu
    }

    // Quick Look for the selected file.
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self; panel.delegate = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil; panel.delegate = nil }

    private var selectedItems: [CleanItem] {
        outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? Node)?.item }
    }

    private func showDetail() {
        let chosen = selectedItems
        guard let it = chosen.first else {
            detail.isHidden = result == nil
            icon.image = nil
            nameLabel.stringValue = result == nil ? "" : "Select a file to see what it is."
            whyLabel.stringValue = ""
            aiLabel.stringValue = ""
            moreButton.isEnabled = false
            showButton.isEnabled = false
            return
        }
        detail.isHidden = false
        icon.image = NSWorkspace.shared.icon(forFile: it.url.path)
        nameLabel.stringValue = chosen.count > 1 ? "\(chosen.count) items selected" : it.url.lastPathComponent
        whyLabel.stringValue = chosen.count > 1 ? "" : it.why + "  " + Format.size(it.size) + " · " + Home.abbreviate(it.url.path)
        moreButton.isEnabled = chosen.count == 1 && !asking.contains(it.url.path)
        showButton.isEnabled = true
        if asking.contains(it.url.path) {
            aiLabel.attributedStringValue = NSAttributedString(string: "Asking Claude…", attributes: [.foregroundColor: NSColor.secondaryLabelColor])
        } else if let a = answers[it.url.path], chosen.count == 1 {
            let color: NSColor = a.verdict == .safe ? .systemGreen : a.verdict == .keep ? .systemRed : .systemOrange
            let s = NSMutableAttributedString(string: "Claude: \(a.verdict.rawValue)  ", attributes: [.foregroundColor: color, .font: NSFont.boldSystemFont(ofSize: 12)])
            s.append(NSAttributedString(string: a.text, attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 12)]))
            aiLabel.attributedStringValue = s
        } else {
            aiLabel.stringValue = ""
        }
    }

    // MARK: Actions

    @objc private func morePressed() {
        guard let it = selectedItems.first, selectedItems.count == 1 else { return }
        if !AICheck.askedBefore, let window {
            let alert = NSAlert()
            alert.messageText = "Ask Claude about this file?"
            alert.informativeText = "Elxplorer sends Claude the file's path, size, dates and kind (for a folder, the names of up to 20 items inside), never its contents. It uses your Claude Code login, so there's no separate charge."
            alert.addButton(withTitle: "Ask")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] answer in
                guard answer == .alertFirstButtonReturn else { return }
                AICheck.askedBefore = true
                self?.ask(it)
            }
            return
        }
        ask(it)
    }

    private func ask(_ it: CleanItem) {
        let path = it.url.path
        asking.insert(path)
        showDetail()
        AICheck.ask(it) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.asking.remove(path)
                switch result {
                case .success(let a): self.answers[path] = a
                case .failure(let e): self.answers[path] = AICheck.Answer(verdict: .unknown, text: e.localizedDescription)
                }
                self.outline.reloadData()
                if self.mode == .duplicates { self.outline.expandItem(nil, expandChildren: true) }
                self.showDetail()
            }
        }
    }

    @objc private func showPressed() {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        guard let node = outline.item(atRow: row) as? Node else { return }
        guard let url = node.item?.url ?? node.group?.copies.first?.url else { return }
        (NSApp.delegate as? AppDelegate)?.reveal(url)
    }

    @objc private func extraPressed() {
        for group in result?.duplicates ?? [] {
            for (i, copy) in group.copies.enumerated() {
                if i == 0 { ticked.remove(copy.url.path) } else { ticked.insert(copy.url.path) }
            }
        }
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        updateTotal()
    }

    @objc private func trashPressed() {
        guard let window, let r = result else { return }
        var seen = Set<String>()
        let chosen = allItems.filter { ticked.contains($0.url.path) && seen.insert($0.url.path).inserted }
        guard !chosen.isEmpty else { return }
        // Every copy ticked is allowed, just said plainly in the confirmation.
        let allGone = r.duplicates.filter { g in g.copies.allSatisfy { ticked.contains($0.url.path) } }
        let bytes = chosen.reduce(Int64(0)) { $0 + $1.size }
        let alert = NSAlert()
        alert.messageText = "Move \(chosen.count) item\(chosen.count == 1 ? "" : "s") (\(Format.size(bytes))) to the Trash?"
        var text = chosen.prefix(10).map { "• " + Home.abbreviate($0.url.path) }.joined(separator: "\n")
        if chosen.count > 10 { text += "\n…and \(chosen.count - 10) more" }
        if !allGone.isEmpty {
            let names = allGone.prefix(3).map { "“" + $0.copies[0].url.lastPathComponent + "”" }.joined(separator: ", ")
            text += "\n\nEvery copy of " + names + (allGone.count > 3 ? " and \(allGone.count - 3) more" : "") + " is ticked, so none will be left."
        }
        alert.informativeText = text + "\n\nYou can put them back from the Trash until you empty it. Quit the apps whose caches you remove."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .alertFirstButtonReturn, let self else { return }
            let urls = chosen.map(\.url).sorted { $0.path.count > $1.path.count }
            Uninstall.trash(urls) { failed, reason in self.trashed(chosen, failed, reason) }
        }
    }

    private func trashed(_ chosen: [CleanItem], _ failed: [URL], _ reason: String?) {
        let failedPaths = Set(failed.map(\.path))
        let gone = Set(chosen.map(\.url.path)).subtracting(failedPaths)
        func keep(_ i: CleanItem) -> Bool { !gone.contains(i.url.path) && !gone.contains { i.url.path.hasPrefix($0 + "/") } }
        if var r = result {
            r.biggest = r.biggest.filter(keep)
            r.junk = r.junk.filter(keep)
            r.duplicates = r.duplicates.compactMap { g in
                var g = g
                g.copies = g.copies.filter(keep)
                return g.copies.count > 1 ? g : nil
            }
            result = r
        }
        ticked.subtract(gone)
        refresh()
        let bytes = chosen.filter { gone.contains($0.url.path) }.reduce(Int64(0)) { $0 + $1.size }
        status.stringValue = "Moved \(gone.count) item\(gone.count == 1 ? "" : "s") (\(Format.size(bytes))) to the Trash."
        guard !failed.isEmpty, let window else { return }
        let alert = NSAlert()
        alert.messageText = "\(failed.count) item\(failed.count == 1 ? "" : "s") couldn't be moved"
        alert.informativeText = failed.prefix(8).map { "• " + Home.abbreviate($0.path) }.joined(separator: "\n") + (reason.map { "\n\n" + $0 } ?? "")
        alert.beginSheetModal(for: window)
    }
}

extension Cleaner: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { selectedPreviewURL == nil ? 0 : 1 }
    }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated { selectedPreviewURL as NSURL? }
    }
    var selectedPreviewURL: URL? {
        (outline.item(atRow: outline.selectedRow) as? Node)?.item?.url
    }
}

/// The Clean Up list: Space ticks the selected rows, right-click offers the usual actions.
final class CleanOutline: NSOutlineView {
    var toggle: (() -> Void)?
    var contextMenu: (() -> NSMenu?)?
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " { toggle?() } else { super.keyDown(with: event) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        _ = super.menu(for: event)   // sets clickedRow
        return contextMenu?()
    }
}
