// The mail reader: opens an mbox mailbox (or one .eml message) in a window of its own. Messages are listed on
// top, sortable and searchable; the selected one reads below with its attachments. Pictures from the internet
// stay blocked until you ask, so a sender can't tell you opened their mail; scripts never run.

import AppKit
import WebKit
import UniformTypeIdentifiers

@MainActor
final class MailReader: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, WKNavigationDelegate {
    private static var windows: [String: MailReader] = [:]
    static var snapshotDone: ((MailReader) -> Void)?

    static let extensions: Set<String> = ["mbox", "mbx", "eml"]

    /// Elxplorer reads these itself: .mbox, .mbx and .eml files, Apple Mail's exported .mbox folders, and files with
    /// no extension that start like a mailbox (Thunderbird keeps its mail that way).
    static func handles(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
        if isDir.boolValue { return ext == "mbox" && FileManager.default.fileExists(atPath: url.appendingPathComponent("mbox").path) }
        if extensions.contains(ext) { return true }
        guard ext.isEmpty, let h = FileHandle(forReadingAtPath: url.path) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 5)) == Data("From ".utf8)
    }

    @discardableResult
    static func show(_ url: URL) -> MailReader {
        if let w = windows[url.path] { w.window?.makeKeyAndOrderFront(nil); return w }
        let w = MailReader(url)
        windows[url.path] = w
        w.showWindow(nil)
        w.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        w.placeDivider()
        return w
    }

    /// File ▸ Open Mailbox…
    static func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Open"
        panel.message = "Choose a mailbox (.mbox) or an email (.eml)"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { show(url) }
    }

    private let url: URL
    private var box: Mailbox?
    private var all: [MailSummary] = []
    private var shown: [MailSummary] = []
    private var textHits = Set<Int>()
    private var searchToken: Token?
    private var showToken = 0
    private var current: (summary: MailSummary, message: MailPart)?
    private var remoteAllowed = Set<Int>()
    private(set) var loaded = false

    final class Token: @unchecked Sendable { var cancelled = false }

    private let search = NSSearchField()
    private let deepSearch = NSButton(checkboxWithTitle: "Search message text too", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let status = NSTextField(labelWithString: "")
    private let table = MailTable()
    private let headerLabel = NSTextField(wrappingLabelWithString: "")
    private let remoteBar = NSStackView()
    private let attachmentStack = NSStackView()
    private let attachmentRow = NSScrollView()
    private let saveAllButton = NSButton(title: "Save All…", target: nil, action: nil)
    private let web: WKWebView
    private let placeholder = NSTextField(labelWithString: "")
    private let readerStack = NSStackView()
    private var split: NSSplitView?

    private static let dates: DateFormatter = { let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; return f }()
    private static let shortDates: DateFormatter = { let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .short; return f }()

    init(_ url: URL) {
        self.url = url
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: .zero, configuration: config)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = url.deletingPathExtension().lastPathComponent
        window.representedURL = url
        window.minSize = NSSize(width: 700, height: 480)
        super.init(window: window)
        window.setFrameAutosaveName("ElxplorerMail")
        window.delegate = self
        build()
        if window.frame.origin == .zero { window.center() }
        load()
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        searchToken?.cancelled = true
        Self.windows[url.path] = nil
    }

    // MARK: Layout

    private func build() {
        guard let content = window?.contentView else { return }
        search.placeholderString = "Search sender, recipient or subject"
        search.target = self
        search.action = #selector(searchChanged)
        search.sendsWholeSearchString = false
        deepSearch.target = self
        deepSearch.action = #selector(searchChanged)
        deepSearch.toolTip = "Also look inside every message. Slower on a big mailbox."
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let top = NSStackView(views: [search, deepSearch, spinner, status])
        top.spacing = 10
        top.setHuggingPriority(.required, for: .vertical)
        search.widthAnchor.constraint(equalToConstant: 320).isActive = true

        func column(_ id: String, _ title: String, _ width: CGFloat, sort: String?, ascending: Bool = true) {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = width
            c.minWidth = id == "clip" ? 22 : 50
            if let sort { c.sortDescriptorPrototype = NSSortDescriptor(key: sort, ascending: ascending) }
            table.addTableColumn(c)
        }
        column("clip", "", 22, sort: "clip", ascending: false)
        column("from", "From", 230, sort: "from")
        column("subject", "Subject", 520, sort: "subject")
        column("date", "Date", 150, sort: "date", ascending: false)
        column("size", "Size", 80, sort: "size", ascending: false)
        table.tableColumns[0].resizingMask = []
        table.tableColumns[0].headerCell.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: "Attachments")
        table.tableColumns[4].headerCell.alignment = .right
        table.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
        table.rowHeight = 22
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.verticalMotionCanBeginDrag = false
        table.contextMenu = { [weak self] in self?.listMenu() }
        let listScroll = NSScrollView()
        listScroll.documentView = table
        listScroll.hasVerticalScroller = true
        listScroll.borderType = .noBorder

        headerLabel.isSelectable = true
        headerLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        let blocked = NSTextField(wrappingLabelWithString: "Pictures from the internet are blocked, so the sender can't tell you opened this.")
        blocked.textColor = .secondaryLabelColor
        blocked.font = .systemFont(ofSize: 12)
        let load = NSButton(title: "Load Pictures", target: self, action: #selector(loadPictures))
        load.bezelStyle = .rounded
        load.controlSize = .small
        remoteBar.setViews([NSImageView(image: NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)!), blocked, load], in: .leading)
        remoteBar.spacing = 8

        attachmentStack.spacing = 8
        attachmentStack.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        let flipped = FlippedView()
        flipped.addSubview(attachmentStack)
        attachmentStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([attachmentStack.leadingAnchor.constraint(equalTo: flipped.leadingAnchor),
                                     attachmentStack.topAnchor.constraint(equalTo: flipped.topAnchor),
                                     attachmentStack.bottomAnchor.constraint(equalTo: flipped.bottomAnchor),
                                     attachmentStack.trailingAnchor.constraint(equalTo: flipped.trailingAnchor)])
        flipped.translatesAutoresizingMaskIntoConstraints = false
        attachmentRow.documentView = flipped
        attachmentRow.hasHorizontalScroller = true
        attachmentRow.autohidesScrollers = true
        attachmentRow.drawsBackground = false
        attachmentRow.heightAnchor.constraint(equalToConstant: 50).isActive = true
        flipped.heightAnchor.constraint(equalTo: attachmentRow.contentView.heightAnchor).isActive = true
        saveAllButton.bezelStyle = .rounded
        saveAllButton.target = self
        saveAllButton.action = #selector(saveAllPressed)
        let attachments = NSStackView(views: [attachmentRow, saveAllButton])
        attachments.spacing = 8
        attachments.identifier = NSUserInterfaceItemIdentifier("attachments")

        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        let line = NSBox()
        line.boxType = .separator
        readerStack.orientation = .vertical
        readerStack.alignment = .leading
        readerStack.spacing = 8
        readerStack.edgeInsets = NSEdgeInsets(top: 12, left: 18, bottom: 0, right: 18)
        readerStack.setViews([headerLabel, remoteBar, attachments, line, web], in: .top)
        for v in [headerLabel, remoteBar, attachments, line] as [NSView] {
            v.widthAnchor.constraint(equalTo: readerStack.widthAnchor, constant: -36).isActive = true
        }
        web.widthAnchor.constraint(equalTo: readerStack.widthAnchor).isActive = true
        readerStack.setCustomSpacing(0, after: line)
        web.setContentHuggingPriority(.init(1), for: .vertical)
        web.setContentCompressionResistancePriority(.init(1), for: .vertical)
        placeholder.textColor = .secondaryLabelColor
        placeholder.alignment = .center
        let reader = NSView()
        for v in [readerStack, placeholder] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; reader.addSubview(v) }
        NSLayoutConstraint.activate([
            readerStack.leadingAnchor.constraint(equalTo: reader.leadingAnchor),
            readerStack.trailingAnchor.constraint(equalTo: reader.trailingAnchor),
            readerStack.topAnchor.constraint(equalTo: reader.topAnchor),
            readerStack.bottomAnchor.constraint(equalTo: reader.bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: reader.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: reader.centerYAnchor),
        ])

        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(listScroll)
        split.addArrangedSubview(reader)
        split.autosaveName = "ElxplorerMailSplit"
        listScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        reader.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        for v in [top, split] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        NSLayoutConstraint.activate([
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            top.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -14),
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        split.setHoldingPriority(.init(260), forSubviewAt: 0)   // a bigger window gives the message the room
        split.setHoldingPriority(.init(250), forSubviewAt: 1)
        split.setContentHuggingPriority(.init(1), for: .vertical)
        self.split = split
        showMessage()
    }

    /// The list takes about a third of the window, unless you've moved the divider before.
    private func placeDivider() {
        guard let split, let content = window?.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let list = split.subviews[0].frame.height
        if list < 130 || list > split.bounds.height - 220 { split.setPosition(max(160, split.bounds.height * 0.36), ofDividerAt: 0) }
    }

    // MARK: Loading

    private func load() {
        spinner.startAnimation(nil)
        status.stringValue = "Opening…"
        let url = self.url
        DispatchQueue.global(qos: .userInitiated).async {
            let box: Mailbox
            do { box = try Mailbox(url) } catch {
                DispatchQueue.main.async { MainActor.assumeIsolated { self.failed(error.localizedDescription) } }
                return
            }
            let ranges = box.ranges()
            DispatchQueue.main.async { MainActor.assumeIsolated { self.box = box; self.status.stringValue = "Reading \(ranges.count.formatted()) messages…" } }
            var batch: [MailSummary] = []
            for (i, r) in ranges.enumerated() {
                batch.append(box.summary(r))
                if batch.count == 3000 || i == ranges.count - 1 {
                    let b = batch, last = i == ranges.count - 1
                    batch = []
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.add(b, finished: last) } }
                }
            }
            if ranges.isEmpty { DispatchQueue.main.async { MainActor.assumeIsolated { self.add([], finished: true) } } }
        }
    }

    private func failed(_ message: String) {
        spinner.stopAnimation(nil)
        status.stringValue = "Couldn't open this mailbox: " + message
        loaded = true
        Self.snapshotDone?(self)
    }

    private func add(_ batch: [MailSummary], finished: Bool) {
        all += batch
        applyFilter()
        if finished {
            loaded = true
            spinner.stopAnimation(nil)
            if all.count == 1 && shown.count == 1 { table.selectRowIndexes([0], byExtendingSelection: false) }
            if shown.isEmpty { placeholder.stringValue = "This mailbox is empty." }
            Self.snapshotDone?(self)
        }
    }

    // MARK: List

    private func sorted(_ list: [MailSummary]) -> [MailSummary] {
        guard let d = table.sortDescriptors.first, let key = d.key else { return list }
        let up = d.ascending
        func cmp(_ a: String, _ b: String) -> Bool { a.localizedStandardCompare(b) == (up ? .orderedAscending : .orderedDescending) }
        switch key {
        case "from": return list.sorted { cmp($0.from, $1.from) }
        case "subject": return list.sorted { cmp(Self.bareSubject($0.subject), Self.bareSubject($1.subject)) }
        case "size": return list.sorted { up ? $0.size < $1.size : $0.size > $1.size }
        case "clip": return list.sorted { $0.attachments != $1.attachments ? ($0.attachments == !up) : ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        default: return list.sorted { up ? ($0.date ?? .distantPast) < ($1.date ?? .distantPast) : ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        }
    }

    /// "Re: Fwd: Lunch" sorts as "Lunch".
    private static func bareSubject(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        while let r = t.range(of: "^(re|fwd?|aw|sv|tr|wg)\\s*:\\s*", options: [.regularExpression, .caseInsensitive]) { t.removeSubrange(r) }
        return t
    }

    private var query: String { search.stringValue.trimmingCharacters(in: .whitespaces).lowercased() }

    private func applyFilter() {
        let q = query
        let keep = Set(table.selectedRowIndexes.compactMap { $0 < shown.count ? shown[$0].range.lowerBound : nil })
        let list = q.isEmpty ? all : all.filter { $0.haystack.contains(q) || textHits.contains($0.range.lowerBound) }
        shown = sorted(list)
        table.reloadData()
        let rows = IndexSet(shown.indices.filter { keep.contains(shown[$0].range.lowerBound) })
        table.selectRowIndexes(rows, byExtendingSelection: false)
        updateStatus()
        if shown.isEmpty && loaded { placeholder.stringValue = all.isEmpty ? "This mailbox is empty." : "No messages match." }
    }

    private func updateStatus(searching: String? = nil) {
        guard box != nil else { return }
        let size = Format.size(Int64(box?.data.count ?? 0))
        var text = query.isEmpty ? "\(all.count.formatted()) messages · \(size)" : "\(shown.count.formatted()) of \(all.count.formatted()) messages"
        if !loaded { text += " · reading…" }
        if let searching { text += " · " + searching }
        status.stringValue = text
    }

    @objc private func searchChanged() {
        searchToken?.cancelled = true
        searchToken = nil
        textHits = []
        applyFilter()
        guard deepSearch.state == .on, !query.isEmpty, let box, loaded else { return }
        // Looking inside each message is slow on a big mailbox, so it runs in the background and fills in as it goes.
        let token = Token()
        searchToken = token
        let q = query
        let candidates = all.filter { !$0.haystack.contains(q) }.map(\.range)
        spinner.startAnimation(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            var hits: [Int] = []
            for (i, r) in candidates.enumerated() {
                if token.cancelled { return }
                if MailRender.searchableText(box.message(r)).range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil { hits.append(r.lowerBound) }
                if i % 400 == 399 || i == candidates.count - 1 {
                    let found = hits, done = i == candidates.count - 1, n = i + 1
                    hits = []
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard self.searchToken === token else { return }
                            self.textHits.formUnion(found)
                            self.applyFilter()
                            if done { self.spinner.stopAnimation(nil); self.searchToken = nil }
                            else { self.updateStatus(searching: "searching message text, \(n.formatted()) of \(candidates.count.formatted())") }
                        }
                    }
                }
            }
            if candidates.isEmpty { DispatchQueue.main.async { MainActor.assumeIsolated { self.spinner.stopAnimation(nil) } } }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, row < shown.count else { return nil }
        let m = shown[row]
        if id.rawValue == "clip" {
            let v = (tableView.makeView(withIdentifier: id, owner: self) as? NSImageView) ?? {
                let i = NSImageView()
                i.identifier = id
                i.contentTintColor = .secondaryLabelColor
                return i
            }()
            v.image = m.attachments ? NSImage(systemSymbolName: "paperclip", accessibilityDescription: "Has attachments") : nil
            return v
        }
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? Uninstaller.cell(id, withIcon: false)
        cell.textField?.alignment = .left
        cell.textField?.textColor = .labelColor
        cell.textField?.lineBreakMode = .byTruncatingTail
        cell.toolTip = nil
        switch id.rawValue {
        case "from":
            cell.textField?.stringValue = m.from.isEmpty ? "(no sender)" : m.from
            cell.toolTip = m.fromAddress
        case "subject":
            cell.textField?.stringValue = m.subject.isEmpty ? "(no subject)" : m.subject
            if m.subject.isEmpty { cell.textField?.textColor = .secondaryLabelColor }
            cell.toolTip = m.subject
        case "date":
            cell.textField?.stringValue = m.date.map(Self.shortDates.string(from:)) ?? ""
            cell.textField?.textColor = .secondaryLabelColor
        default:
            cell.textField?.stringValue = Format.size(Int64(m.size))
            cell.textField?.alignment = .right
            cell.textField?.textColor = .secondaryLabelColor
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { applyFilter() }

    func tableViewSelectionDidChange(_ notification: Notification) { showMessage() }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard row < shown.count, let box else { return nil }
        let m = shown[row]
        return MailFile.promise(name: Self.emlName(m), type: .emailMessage) { box.raw(m.range) }
    }

    private static func emlName(_ m: MailSummary) -> String {
        Mail.fileName(m.subject.isEmpty ? "Message" : m.subject) + ".eml"
    }

    // MARK: Reading

    private func showMessage() {
        let rows = table.selectedRowIndexes
        showToken += 1
        guard let box, rows.count == 1, let row = rows.first, row < shown.count else {
            current = nil
            readerStack.isHidden = true
            placeholder.isHidden = false
            placeholder.stringValue = rows.count > 1 ? "\(rows.count) messages selected. Drag them out to save them as .eml files." :
                !loaded ? "" : shown.isEmpty ? (all.isEmpty ? "This mailbox is empty." : "No messages match.") : "Select a message to read it."
            return
        }
        let summary = shown[row]
        let token = showToken
        DispatchQueue.global(qos: .userInitiated).async {
            let message = box.message(summary.range)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard token == self.showToken else { return }
                    self.current = (summary, message)
                    self.render()
                }
            }
        }
    }

    private func render() {
        guard let (summary, message) = current else { return }
        readerStack.isHidden = false
        placeholder.isHidden = true
        let allow = remoteAllowed.contains(summary.range.lowerBound)
        let result = MailRender.result(message, allowRemote: allow)

        let text = NSMutableAttributedString(string: (message.header("Subject").flatMap { $0.isEmpty ? nil : $0 } ?? "(no subject)") + "\n",
                                             attributes: [.font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: NSColor.labelColor])
        let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]
        let value: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]
        var lines: [(String, String)] = [("From", message.header("From") ?? "")]
        for name in ["To", "Cc", "Reply-To"] { if let v = message.header(name), !v.isEmpty { lines.append((name, v)) } }
        let date = message.header("Date").flatMap(Mail.date).map(Self.dates.string(from:)) ?? message.header("Date") ?? ""
        if !date.isEmpty { lines.append(("Date", date)) }
        for (i, (k, v)) in lines.enumerated() {
            text.append(NSAttributedString(string: k + ":  ", attributes: label))
            text.append(NSAttributedString(string: v + (i < lines.count - 1 ? "\n" : ""), attributes: value))
        }
        let para = NSMutableParagraphStyle()
        para.paragraphSpacing = 2
        text.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: text.length))
        headerLabel.attributedStringValue = text

        remoteBar.isHidden = !result.hasRemote
        attachmentStack.setViews(result.attachments.map { AttachmentChip(part: $0, reader: self) }, in: .leading)
        readerStack.views.first { $0.identifier?.rawValue == "attachments" }?.isHidden = result.attachments.isEmpty
        saveAllButton.title = result.attachments.count == 1 ? "Save…" : "Save All…"
        web.loadHTMLString(result.html, baseURL: nil)
    }

    @objc private func loadPictures() {
        guard let c = current else { return }
        remoteAllowed.insert(c.summary.range.lowerBound)
        render()
    }

    // Links open in your browser; the reader itself never goes anywhere.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if navigationAction.navigationType == .linkActivated || navigationAction.targetFrame == nil, let url = navigationAction.request.url,
           ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(navigationAction.request.url?.scheme == "about" ? .allow : .cancel)
    }

    /// For the snapshot flag: the rendered message, which a window snapshot can't capture.
    func snapshotMessage(_ done: @escaping (NSImage?) -> Void) {
        web.takeSnapshot(with: nil) { image, _ in done(image) }
    }

    func select(row: Int) {
        guard row < shown.count else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
    }

    // MARK: Saving

    func open(_ part: MailPart) {
        guard let file = try? MailFile.temporary(part.saveName, part.body) else { return }
        NSWorkspace.shared.open(file)
    }

    func save(_ part: MailPart) {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = part.saveName
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let url = panel.url else { return }
            do { try part.body.write(to: url) } catch { NSAlert(error: error).runModal() }
        }
    }

    @objc private func saveAllPressed() {
        guard let c = current else { return }
        let parts = MailRender.result(c.message, allowRemote: false).attachments
        if parts.count == 1 { save(parts[0]); return }
        chooseFolder { folder in
            for p in parts { try? p.body.write(to: MailFile.unique(folder.appendingPathComponent(p.saveName))) }
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }

    private func chooseFolder(_ then: @escaping (URL) -> Void) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        panel.beginSheetModal(for: window) { answer in
            if answer == .OK, let url = panel.url { then(url) }
        }
    }

    private var selectedSummaries: [MailSummary] { table.selectedRowIndexes.compactMap { $0 < shown.count ? shown[$0] : nil } }

    private func listMenu() -> NSMenu? {
        let row = table.clickedRow
        guard row >= 0 else { return nil }
        if !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let n = selectedSummaries.count
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) { menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
        add(n == 1 ? "Save as Email File…" : "Save \(n) Messages as Email Files…", #selector(saveMessages))
        add(n == 1 ? "Save Attachments…" : "Save Attachments of \(n) Messages…", #selector(saveAttachmentsOfSelection))
        menu.addItem(.separator())
        add(n == 1 ? "Copy Sender's Address" : "Copy Senders' Addresses", #selector(copySenders))
        return menu
    }

    @objc private func saveMessages() {
        guard let box else { return }
        let chosen = selectedSummaries
        if chosen.count == 1, let window {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = Self.emlName(chosen[0])
            panel.beginSheetModal(for: window) { answer in
                guard answer == .OK, let url = panel.url else { return }
                try? box.raw(chosen[0].range).write(to: url)
            }
            return
        }
        chooseFolder { folder in
            for m in chosen { try? box.raw(m.range).write(to: MailFile.unique(folder.appendingPathComponent(Self.emlName(m)))) }
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }

    @objc private func saveAttachmentsOfSelection() {
        guard let box else { return }
        let chosen = selectedSummaries
        chooseFolder { folder in
            var count = 0
            for m in chosen {
                for p in MailRender.result(box.message(m.range), allowRemote: false).attachments {
                    if (try? p.body.write(to: MailFile.unique(folder.appendingPathComponent(p.saveName)))) != nil { count += 1 }
                }
            }
            if count == 0, let window = self.window {
                let alert = NSAlert()
                alert.messageText = "No attachments"
                alert.informativeText = chosen.count == 1 ? "This message has no attachments." : "None of these messages have attachments."
                alert.beginSheetModal(for: window)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            }
        }
    }

    @objc private func copySenders() {
        let addresses = Array(NSOrderedSet(array: selectedSummaries.map { Mail.address($0.fromAddress) })) as? [String] ?? []
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(addresses.joined(separator: ", "), forType: .string)
    }
}

/// The message list, with a right-click menu.
final class MailTable: NSTableView {
    var contextMenu: (() -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        _ = super.menu(for: event)   // sets clickedRow
        return contextMenu?()
    }
}

/// Files written out of a mailbox: dragged out (written only where they're dropped), opened, or saved.
final class MailFile: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    static let shared = MailFile()

    final class Promise: @unchecked Sendable {
        let name: String
        let make: () -> Data
        init(name: String, make: @escaping () -> Data) { self.name = name; self.make = make }
    }

    static func promise(name: String, type: UTType, make: @escaping () -> Data) -> NSFilePromiseProvider {
        let p = NSFilePromiseProvider(fileType: type.identifier, delegate: shared)
        p.userInfo = Promise(name: name, make: make)
        return p
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (provider.userInfo as? Promise)?.name ?? "Message.eml"
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let p = provider.userInfo as? Promise else { return completionHandler(nil) }
        do { try p.make().write(to: url); completionHandler(nil) } catch { completionHandler(error) }
    }

    /// "name.pdf", or "name 2.pdf" if that's taken.
    static func unique(_ url: URL) -> URL {
        var candidate = url
        var n = 2
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent().appendingPathComponent(base + " \(n)" + (ext.isEmpty ? "" : "." + ext))
            n += 1
        }
        return candidate
    }

    /// Written to a temporary folder, to open with its app.
    static func temporary(_ name: String, _ data: Data) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Elxplorer Mail").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try data.write(to: file)
        return file
    }
}

/// One attachment: double-click opens it, drag it out to save it, right-click for more.
@MainActor
final class AttachmentChip: NSView, NSDraggingSource {
    let part: MailPart
    weak var reader: MailReader?
    private var down: NSEvent?

    init(part: MailPart, reader: MailReader) {
        self.part = part
        self.reader = reader
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        let name = part.saveName
        let ext = (name as NSString).pathExtension
        let icon = NSImageView(image: NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? UTType(mimeType: part.type) ?? .data))
        icon.widthAnchor.constraint(equalToConstant: 28).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let title = NSTextField(labelWithString: name)
        title.lineBreakMode = .byTruncatingMiddle
        title.font = .systemFont(ofSize: 12)
        let size = NSTextField(labelWithString: Format.size(Int64(part.body.count)))
        size.font = .systemFont(ofSize: 11)
        size.textColor = .secondaryLabelColor
        let text = NSStackView(views: [title, size])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        let row = NSStackView(views: [icon, text])
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     widthAnchor.constraint(lessThanOrEqualToConstant: 260)])
        toolTip = name + "\nDouble-click to open, drag out to save."
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
    override var wantsUpdateLayer: Bool { true }

    override func mouseDown(with event: NSEvent) {
        down = event
        if event.clickCount == 2 { reader?.open(part) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = down else { return }
        down = nil
        let data = part.body
        let type = UTType(filenameExtension: (part.saveName as NSString).pathExtension) ?? .data
        let provider = MailFile.promise(name: part.saveName, type: type) { data }
        let item = NSDraggingItem(pasteboardWriter: provider)
        let image = NSWorkspace.shared.icon(for: type)
        image.size = NSSize(width: 32, height: 32)
        let p = convert(start.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: p.x - 16, y: p.y - 16, width: 32, height: 32), contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open", action: #selector(openPressed), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Save As…", action: #selector(savePressed), keyEquivalent: "").target = self
        return menu
    }
    @objc private func openPressed() { reader?.open(part) }
    @objc private func savePressed() { reader?.save(part) }
}
