// What you see of a comparison: a bar across the window with the verdict and the numbers side by side, a Compare
// column in both file lists, and a window listing everything inside, side by side.

import AppKit

@MainActor
final class CompareSession: NSObject {
    private weak var owner: Browser?
    let left: URL, right: URL
    private let bar: CompareBar
    private(set) var root: CompareNode?
    private(set) var summary = CompareSummary()
    private var run: CompareRun?
    private var copying: Transfer?
    private var byPath: [String: (node: CompareNode, isLeft: Bool)] = [:]
    private var details: CompareWindow?
    private var readContents = false

    init(owner: Browser, left: URL, right: URL, bar: CompareBar) {
        self.owner = owner
        self.left = left
        self.right = right
        self.bar = bar
        super.init()
        bar.session = self
    }

    func start() {
        run?.stop()
        let run = CompareRun()
        self.run = run
        root = nil
        byPath = [:]
        bar.showWorking("Comparing “\(left.lastPathComponent)” and “\(right.lastPathComponent)”…", facts: nil)
        owner?.compareChanged()
        let reading = readContents
        run.start(left: left, right: right, readContents: reading, scanned: { [weak self] top in
            MainActor.assumeIsolated {
                guard let self, self.run === run else { return }
                self.root = top
                self.summary = Comparer.summarize(top)
                self.index(top)
                if reading { self.bar.showWorking("Reading the contents of every file…", facts: self.facts()) }
                self.owner?.compareChanged()
                self.details?.reload()
            }
        }, progress: { [weak self] p in
            MainActor.assumeIsolated {
                guard let self, self.run === run else { return }
                self.bar.showWorking("Reading the contents of every file: \(Format.size(p.read)) of \(Format.size(p.total))…", facts: self.facts())
            }
        }, done: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.run === run, let top = self.root else { return }
                self.run = nil
                self.summary = Comparer.summarize(top)
                self.showResult(stopped: run.isStopped)
                self.owner?.compareChanged()
                self.details?.reload()
            }
        })
    }

    func close() {
        run?.stop()
        copying?.stop()
        run = nil
        details?.close()
        details = nil
    }

    private func index(_ node: CompareNode) {
        if let l = node.left { byPath[l.url.standardizedFileURL.path] = (node, true) }
        if let r = node.right { byPath[r.url.standardizedFileURL.path] = (node, false) }
        node.children.forEach(index)
    }

    /// What the Compare column says about a file in one of the lists.
    func mark(_ url: URL) -> (String, NSColor)? {
        guard let (node, _) = byPath[url.standardizedFileURL.path] else { return nil }
        switch node.state {
        case .pending: return ("Checking…", .secondaryLabelColor)
        case .same: return node.hasDifference ? ("Dates differ", .systemOrange) : ("Same", .systemGreen)
        case .different: return ("Different", .systemRed)
        case .onlyLeft, .onlyRight: return ("Only here", .systemOrange)
        case .unreadable: return ("Can't read", .systemRed)
        }
    }

    // MARK: The bar

    private func facts() -> NSAttributedString {
        let s = summary
        let line = NSMutableAttributedString()
        let font = NSFont.systemFont(ofSize: 12)
        func add(_ name: String, _ value: String, _ color: NSColor) {
            if line.length > 0 { line.append(NSAttributedString(string: "    ")) }
            line.append(NSAttributedString(string: name + " ", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
            line.append(NSAttributedString(string: value, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: color]))
        }
        func both(_ name: String, _ a: Int, _ b: Int) {
            add(name, a == b ? "\(a) = \(b)" : "\(a) ≠ \(b)", a == b ? .systemGreen : .systemRed)
        }
        both("Files", s.leftFiles, s.rightFiles)
        both("Folders", s.leftFolders, s.rightFolders)
        var a = Format.size(s.leftBytes), b = Format.size(s.rightBytes)
        if a == b && s.leftBytes != s.rightBytes { a = "\(s.leftBytes) bytes"; b = "\(s.rightBytes) bytes" }   // rounding mustn't hide it
        add("Data", s.leftBytes == s.rightBytes ? "\(a) = \(b)" : "\(a) ≠ \(b)", s.leftBytes == s.rightBytes ? .systemGreen : .systemRed)
        if s.unreadable > 0 { add("Can't read", "\(s.unreadable)", .systemRed) }
        if readContents {
            if s.different > 0 { add("Contents", "\(s.different) differ", .systemRed) }
            else if run != nil || s.pending > 0 { add("Contents", "not fully read", .secondaryLabelColor) }
            else if s.unreadable == 0 { add("Contents", "every byte same", .systemGreen) }
        } else if s.different > 0 {
            add("Changed", "\(s.different) file\(s.different == 1 ? "" : "s")", .systemRed)
        }
        add("Created", s.createdDiffer == 0 ? "same" : "\(s.createdDiffer) differ", s.createdDiffer == 0 ? .systemGreen : .systemOrange)
        add("Modified", s.modifiedDiffer == 0 ? "same" : "\(s.modifiedDiffer) differ", s.modifiedDiffer == 0 ? .systemGreen : .systemOrange)
        return line
    }

    private func showResult(stopped: Bool) {
        let s = summary
        let title: String, symbol: String, color: NSColor
        if !s.sameFiles {
            (title, symbol, color) = ("These folders are different", "xmark.circle.fill", .systemRed)
        } else if stopped || s.pending > 0 {
            (title, symbol, color) = ("Stopped before every file was read, so this isn't a full answer", "questionmark.circle.fill", .systemOrange)
        } else if s.unreadable > 0 {
            (title, symbol, color) = ("No differences found, but some items couldn't be read", "exclamationmark.triangle.fill", .systemOrange)
        } else if s.datesSame {
            (title, symbol, color) = (readContents ? "These folders are exactly the same, every byte checked" : "These folders are the same: same files, sizes and dates", "checkmark.circle.fill", .systemGreen)
        } else {
            (title, symbol, color) = (readContents ? "Same files and same contents, but some dates differ" : "Same files and sizes, but some created dates differ", "checkmark.circle.fill", .systemOrange)
        }
        bar.showResult(title, symbol: symbol, color: color, facts: facts(),
                       copyRight: s.onlyLeftItems > 0 ? "Copy \(s.onlyLeftItems) Missing to Right →" : nil,
                       copyLeft: s.onlyRightItems > 0 ? "← Copy \(s.onlyRightItems) Missing to Left" : nil,
                       canCheck: !readContents,
                       note: "Left: \(Home.abbreviate(left.path))\nRight: \(Home.abbreviate(right.path))\n" + (readContents ? "The contents of every file were compared byte by byte." : "Files are compared by name, size and modified date. Check Contents reads every byte too.") + " .DS_Store files are ignored; they're Finder's own.")
    }

    // MARK: Buttons

    @objc func stop() {
        run?.stop()
        copying?.stop()
    }

    @objc func again() { start() }

    /// The slow, certain check: reads both copies of every file of equal size.
    @objc func checkContents() {
        readContents = true
        start()
    }
    @objc func dismiss() { owner?.closeCompare() }

    @objc func showDetails() {
        guard let root else { return }
        let window = details ?? CompareWindow(root: root, left: left, right: right) { [weak self] node in self?.reveal(node) }
        details = window
        window.update(root: root)
        window.showWindow(nil)
    }

    private func reveal(_ node: CompareNode) {
        owner?.compareReveal(left: node.left?.url, right: node.right?.url)
    }

    @objc func copyMissingToRight() { copyMissing(toRight: true) }
    @objc func copyMissingToLeft() { copyMissing(toRight: false) }

    private func copyMissing(toRight: Bool) {
        let nodes = toRight ? summary.onlyLeft : summary.onlyRight
        let items = toRight ? summary.onlyLeftItems : summary.onlyRightItems
        let bytes = toRight ? summary.onlyLeftBytes : summary.onlyRightBytes
        let target = toRight ? right : left
        let free = (try? target.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        let alert = NSAlert()
        if let free, free < bytes {
            alert.messageText = "There isn't enough room"
            alert.informativeText = "These \(items) items need \(Format.size(bytes)), and “\(target.lastPathComponent)”'s disk has \(Format.size(free)) free."
            alert.alertStyle = .warning
            alert.runModal()
            return
        }
        alert.messageText = "Copy \(items) missing item\(items == 1 ? "" : "s") to “\(target.lastPathComponent)”?"
        alert.informativeText = "\(Format.size(bytes)) in total, each going to the same place inside that folder. Nothing that's already there is overwritten or changed."
        alert.addButton(withTitle: "Copy")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let plan = Comparer.copyPlan(nodes, toRight: toRight)
        bar.showWorking("Copying \(plan.count) item\(plan.count == 1 ? "" : "s") to “\(target.lastPathComponent)”…", facts: nil)
        let job = Transfer(title: "Copying \(items) missing item\(items == 1 ? "" : "s") to “\(target.lastPathComponent)”", plan: plan, move: false)
        copying = job
        Transfers.start(job) { [weak self] result in
            guard let self else { return }
            self.copying = nil
            if !result.errors.isEmpty {
                let alert = NSAlert()
                alert.messageText = "\(result.errors.count) item\(result.errors.count == 1 ? "" : "s") couldn't be copied"
                alert.informativeText = result.errors.prefix(8).joined(separator: "\n")
                alert.alertStyle = .warning
                alert.runModal()
            }
            self.owner?.compareCopied()
            self.start()   // the answer that counts is a fresh look at both folders
        }
    }
}

/// The verdict across the top of the window.
@MainActor
final class CompareBar: NSView {
    weak var session: CompareSession? { didSet { wire() } }
    static let height: CGFloat = 54
    private let icon = NSImageView()
    private let spinner = NSProgressIndicator()
    private let title = NSTextField(labelWithString: "")
    private let facts = NSTextField(labelWithString: "")
    private let copyRight = NSButton(title: "", target: nil, action: nil)
    private let copyLeft = NSButton(title: "", target: nil, action: nil)
    private let details = NSButton(title: "Details…", target: nil, action: nil)
    private let check = NSButton(title: "Check Contents", target: nil, action: nil)
    private let again = NSButton(title: "Compare Again", target: nil, action: nil)
    private let stop = NSButton(title: "Stop", target: nil, action: nil)
    private let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close comparison")!, target: nil, action: nil)
    private var tint = NSColor.clear

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        facts.lineBreakMode = .byTruncatingTail
        spinner.style = .spinning
        spinner.controlSize = .small
        close.isBordered = false
        let text = NSStackView(views: [title, facts])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        facts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spring = NSView()
        spring.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [icon, spinner, text, spring, copyLeft, copyRight, details, check, again, stop, close])
        row.orientation = .horizontal
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            icon.widthAnchor.constraint(equalToConstant: 22), icon.heightAnchor.constraint(equalToConstant: 22),
        ])
        for b in [copyRight, copyLeft, details, check, again, stop] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        copyRight.keyEquivalent = ""
    }

    required init?(coder: NSCoder) { fatalError() }

    private func wire() {
        let pairs: [(NSButton, Selector)] = [(copyRight, #selector(CompareSession.copyMissingToRight)), (copyLeft, #selector(CompareSession.copyMissingToLeft)),
                                             (details, #selector(CompareSession.showDetails)), (check, #selector(CompareSession.checkContents)), (again, #selector(CompareSession.again)),
                                             (stop, #selector(CompareSession.stop)), (close, #selector(CompareSession.dismiss))]
        for (button, action) in pairs { button.target = session; button.action = action }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = tint.withAlphaComponent(0.14).cgColor
    }

    func showWorking(_ text: String, facts line: NSAttributedString?) {
        tint = .clear
        needsDisplay = true
        icon.isHidden = true
        spinner.isHidden = false
        spinner.startAnimation(nil)
        title.stringValue = text
        facts.attributedStringValue = line ?? NSAttributedString()
        facts.isHidden = line == nil
        copyRight.isHidden = true; copyLeft.isHidden = true; again.isHidden = true; check.isHidden = true
        details.isHidden = line == nil
        stop.isHidden = false
    }

    func showResult(_ text: String, symbol: String, color: NSColor, facts line: NSAttributedString, copyRight right: String?, copyLeft left: String?, canCheck: Bool, note: String) {
        tint = color
        needsDisplay = true
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        icon.isHidden = false
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 18, weight: .medium))
        icon.contentTintColor = color
        title.stringValue = text
        title.toolTip = note
        facts.attributedStringValue = line
        facts.isHidden = false
        facts.toolTip = note
        copyRight.isHidden = right == nil
        copyRight.title = right ?? ""
        copyLeft.isHidden = left == nil
        copyLeft.title = left ?? ""
        again.isHidden = false
        check.isHidden = !canCheck
        check.toolTip = "Reads every byte of both copies. This can take a long time on a big folder."
        details.isHidden = false
        stop.isHidden = true
    }
}

/// Everything inside both folders, side by side.
@MainActor
final class CompareWindow: NSWindowController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let outline = NSOutlineView()
    private let onlyDifferences = NSButton(checkboxWithTitle: "Only show differences", target: nil, action: nil)
    private var root: CompareNode
    private let reveal: (CompareNode) -> Void
    private static let date: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .medium   // seconds: two copies can differ by less than a minute
        return f
    }()
    private static let columns: [(id: String, title: String, width: CGFloat)] = [
        ("name", "Name", 300), ("state", "Result", 90),
        ("sizeL", "Left size", 80), ("sizeR", "Right size", 80),
        ("countL", "Left inside", 110), ("countR", "Right inside", 110),
        ("createdL", "Left created", 140), ("createdR", "Right created", 140),
        ("modifiedL", "Left modified", 140), ("modifiedR", "Right modified", 140),
    ]

    init(root: CompareNode, left: URL, right: URL, reveal: @escaping (CompareNode) -> Void) {
        self.root = root
        self.reveal = reveal
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 620), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Compare: \(left.lastPathComponent) and \(right.lastPathComponent)"
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        for c in Self.columns {
            let column = NSTableColumn(identifier: .init(c.id))
            column.title = c.title
            column.width = c.width
            column.minWidth = 50
            outline.addTableColumn(column)
            if c.id == "name" { outline.outlineTableColumn = column }
        }
        outline.dataSource = self
        outline.delegate = self
        outline.usesAlternatingRowBackgroundColors = true
        outline.style = .fullWidth
        outline.rowHeight = 22
        outline.target = self
        outline.doubleAction = #selector(openRow)
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        onlyDifferences.target = self
        onlyDifferences.action = #selector(filterChanged)
        let paths = NSTextField(wrappingLabelWithString: "Left: \(Home.abbreviate(left.path))     Right: \(Home.abbreviate(right.path))")
        paths.textColor = .secondaryLabelColor
        paths.font = .systemFont(ofSize: 12)
        paths.lineBreakMode = .byTruncatingMiddle
        paths.maximumNumberOfLines = 1
        paths.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let top = NSStackView(views: [onlyDifferences, paths])
        top.orientation = .horizontal
        top.spacing = 16
        let content = NSView()
        for v in [top, scroll] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
        onlyDifferences.state = root.hasDifference ? .on : .off
        reload()
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(root: CompareNode) {
        self.root = root
        reload()
    }

    func reload() {
        outline.reloadData()
        // Differences are what you came for: open everything that leads to one.
        func open(_ node: CompareNode) {
            guard node.hasDifference || node === root else { return }
            outline.expandItem(node)
            node.children.forEach(open)
        }
        open(root)
    }

    @objc private func filterChanged() { reload() }

    @objc private func openRow() {
        if let node = outline.item(atRow: outline.clickedRow) as? CompareNode { reveal(node) }
    }

    private func shown(_ node: CompareNode) -> [CompareNode] {
        onlyDifferences.state == .on ? node.children.filter(\.hasDifference) : node.children
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? CompareNode).map { shown($0).count } ?? 1
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? CompareNode).map { shown($0)[index] } ?? root
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !shown(item as! CompareNode).isEmpty
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue, let node = item as? CompareNode else { return nil }
        let cell = NSTextField(labelWithString: "")
        cell.lineBreakMode = .byTruncatingMiddle
        cell.font = .systemFont(ofSize: 12)
        cell.textColor = .labelColor
        func inside(_ s: CompareSide?) -> String {
            guard let s else { return "" }
            return s.isFolder ? "\(s.files) file\(s.files == 1 ? "" : "s"), \(s.folders) folder\(s.folders == 1 ? "" : "s")" : ""
        }
        func date(_ d: Date?) -> String { d.map(Self.date.string(from:)) ?? "" }
        let sizesDiffer = node.left != nil && node.right != nil && node.left?.bytes != node.right?.bytes
        let countsDiffer = node.left?.files != node.right?.files || node.left?.folders != node.right?.folders
        switch id {
        case "name":
            cell.stringValue = (node.isFolder ? "📁 " : "") + node.name
        case "state":
            switch node.state {
            case .pending: cell.stringValue = "Checking…"; cell.textColor = .secondaryLabelColor
            case .same:
                let dates = node.createdDiffers || node.modifiedDiffers
                cell.stringValue = dates ? "Dates differ" : node.hasDifference ? "Dates inside" : "Same"
                cell.textColor = dates || node.hasDifference ? .systemOrange : .systemGreen
            case .different: cell.stringValue = "Different"; cell.textColor = .systemRed
            case .onlyLeft: cell.stringValue = "Only on left"; cell.textColor = .systemOrange
            case .onlyRight: cell.stringValue = "Only on right"; cell.textColor = .systemOrange
            case .unreadable: cell.stringValue = "Can't read"; cell.textColor = .systemRed
            }
        case "sizeL": cell.stringValue = Format.size(node.left?.bytes); if sizesDiffer { cell.textColor = .systemRed }
        case "sizeR": cell.stringValue = Format.size(node.right?.bytes); if sizesDiffer { cell.textColor = .systemRed }
        case "countL": cell.stringValue = inside(node.left); if countsDiffer && node.right != nil { cell.textColor = .systemRed }
        case "countR": cell.stringValue = inside(node.right); if countsDiffer && node.left != nil { cell.textColor = .systemRed }
        case "createdL": cell.stringValue = date(node.left?.created); if node.createdDiffers { cell.textColor = .systemOrange }
        case "createdR": cell.stringValue = date(node.right?.created); if node.createdDiffers { cell.textColor = .systemOrange }
        case "modifiedL": cell.stringValue = date(node.left?.modified); if node.modifiedDiffers { cell.textColor = .systemOrange }
        case "modifiedR": cell.stringValue = date(node.right?.modified); if node.modifiedDiffers { cell.textColor = .systemOrange }
        default: break
        }
        return cell
    }
}

/// Splits the window between the two sides: the file lists get equal room unless you drag the divider, with the
/// sidebar counted on top of the left side.
@MainActor
final class DuoLayout: NSObject, NSSplitViewDelegate {
    var ratio: CGFloat = 0.5
    var sidebarWidth: () -> CGFloat = { 0 }
    private let least: CGFloat = 280

    func layout(_ duo: NSSplitView) {
        let panes = duo.subviews
        guard panes.count == 2 else { panes.first?.frame = duo.bounds; return }
        let area = max(0, duo.bounds.width - sidebarWidth() - duo.dividerThickness)
        let left = sidebarWidth() + area * ratio
        panes[0].frame = NSRect(x: 0, y: 0, width: left, height: duo.bounds.height)
        panes[1].frame = NSRect(x: left + duo.dividerThickness, y: 0, width: duo.bounds.width - left - duo.dividerThickness, height: duo.bounds.height)
    }

    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) { layout(splitView) }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat { sidebarWidth() + least }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat { splitView.bounds.width - least }

    func splitView(_ splitView: NSSplitView, effectiveRect proposed: NSRect, forDrawnRect drawn: NSRect, ofDividerAt index: Int) -> NSRect { proposed.insetBy(dx: -4, dy: 0) }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard NSApp.currentEvent?.type == .leftMouseDragged, let duo = notification.object as? NSSplitView, duo.subviews.count == 2 else { return }
        let area = duo.bounds.width - sidebarWidth() - duo.dividerThickness
        if area > 0 { ratio = min(0.9, max(0.1, (duo.subviews[0].frame.width - sidebarWidth()) / area)) }
    }
}
