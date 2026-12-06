// Phones and cameras plugged in by USB: the sidebar lists them (PhoneWatcher) and each opens in an Elxplorer tab,
// where PhoneView takes the place of the file list: browse, copy or move to the Mac, send from the Mac, rename, delete. MTP.swift speaks
// to the phone; every phone call runs on the device's own serial queue, never on the main thread.

import AppKit
import IOKit
import UniformTypeIdentifiers

// MARK: Plugged-in devices

@MainActor
final class PhoneWatcher {
    static let shared = PhoneWatcher()
    static let changed = Notification.Name("PhoneWatcher.changed")
    private(set) var devices: [MTPDeviceInfo] = []
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []

    private init() {
        devices = MTPDeviceInfo.scan()
        guard ProcessInfo.processInfo.environment["ELX_DEMO"] == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let me = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { refcon, iterator in
            while case let s = IOIteratorNext(iterator), s != 0 { IOObjectRelease(s) }   // drain, which also re-arms
            let watcher = Unmanaged<PhoneWatcher>.fromOpaque(refcon!).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.rescan() }
        }
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var it: io_iterator_t = 0
            if IOServiceAddMatchingNotification(port, type, MTPDeviceInfo.matching(), callback, me, &it) == KERN_SUCCESS {
                while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) }
                iterators.append(it)
            }
        }
    }

    private func rescan() {
        // The phone re-plugs itself when you switch its USB mode; give the registry a moment to settle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [self] in
            let now = MTPDeviceInfo.scan()
            let gone = devices.filter { d in !now.contains { $0.id == d.id } }
            let changed = now.filter { d in !devices.contains(d) }
            devices = now
            gone.forEach { PhoneView.unplugged($0.id) }
            changed.forEach { PhoneView.reappeared($0) }
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }
}

// MARK: The view (inside a Browser tab)

@MainActor
final class PhoneView: NSView, NSTableViewDataSource, NSTableViewDelegate,
                         NSFilePromiseProviderDelegate, NSSearchFieldDelegate, NSMenuDelegate, NSTextFieldDelegate {
    private static let live = NSHashTable<PhoneView>.weakObjects()
    /// One open connection per phone, shared by every tab showing it.
    private static var sessions: [UInt64: (device: MTPDevice, users: Int)] = [:]
    /// `--snapshot-phone`: folder names to open one after another once the phone answers.
    static var snapshotWalk: [String] = []
    static var snapshotDone: ((PhoneView) -> Void)?

    static func unplugged(_ id: UInt64) {
        for v in live.allObjects where v.info.id == id { v.lost() }
        if let s = sessions[id] { s.device.cancel(); s.device.queue.async { s.device.close() } }
        sessions[id] = nil
    }

    /// The phone is (back) on the bus, maybe under a new registry entry: tabs that lost it reconnect by themselves.
    static func reappeared(_ info: MTPDeviceInfo) {
        for v in live.allObjects where v.info.id == info.id && v.device == nil && !v.closed {
            v.info = info
            v.connect()
        }
    }

    /// Tells the tab what to show in its address bar and title.
    var onChange: ((_ path: String) -> Void)?
    var name: String { info.name }

    private(set) var info: MTPDeviceInfo
    private var device: MTPDevice?
    private var storage: MTPStorage?
    private var cleanPending = false
    /// Clean Up from the Tools drawer: right away if the phone is ready, else as soon as it is.
    func cleanWhenReady() {
        if device != nil, storage != nil { cleanUp() } else { cleanPending = true }
    }
    private var storages: [MTPStorage] = []
    /// The folders from the storage's top down to the one shown; empty = the top.
    private var path: [MTPObject] = []
    private var history: [[MTPObject]] = []
    private var items: [MTPObject] = []
    private var shown: [MTPObject] = []
    private var generation = 0
    private var thumbs: [UInt32: NSImage] = [:]
    private var thumbWanted: Set<UInt32> = []
    private var busy = false
    /// The last copy off the phone, by name (handles can change when the phone reconnects), to carry on with.
    private struct CopyRequest { let folders: [String]; let names: [String]; let to: URL; let move: Bool }
    private var lastCopy: CopyRequest?
    private var resumeAfterReconnect: CopyRequest?
    private var currentJob: CopyJob?
    private var retry: Timer?

    private let table = NSTableView()
    private let preview = PhoneMediaPreview()
    private var previewWidth: NSLayoutConstraint!
    private let previewToggle = NSButton()
    private var previewOn: Bool { UserDefaults.standard.object(forKey: "phonePreview") as? Bool ?? true }
    private let filter = NSSearchField()
    private let status = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let showButton = NSButton(title: "Show", target: nil, action: nil)
    private var lastCopied: URL?
    private let overlay = NSStackView()
    private let overlayText = NSTextField(wrappingLabelWithString: "")
    private let overlayButton = NSButton(title: "", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let storagePopup = NSPopUpButton()
    private var actionButtons: [NSButton] = []

    init(_ info: MTPDeviceInfo) {
        self.info = info
        super.init(frame: .zero)
        Self.live.add(self)
        build()
        connect()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func build() {
        let content = self
        func button(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!, target: self, action: action)
            b.bezelStyle = .texturedRounded
            b.toolTip = tip
            return b
        }
        func labelled(_ title: String, _ symbol: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: title, image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!, target: self, action: action)
            b.bezelStyle = .texturedRounded
            b.imagePosition = .imageLeading
            actionButtons.append(b)
            return b
        }
        storagePopup.target = self
        storagePopup.action = #selector(storageChosen)
        storagePopup.isHidden = true
        filter.placeholderString = "Filter"
        filter.delegate = self
        filter.widthAnchor.constraint(equalToConstant: 160).isActive = true

        let actions = NSStackView(views: [
            labelled("Copy to Mac…", "arrow.down.to.line", #selector(copyToMac)),
            labelled("Move to Mac…", "arrow.down.doc", #selector(moveToMac)),
            labelled("Send to Phone…", "arrow.up.to.line", #selector(sendToPhone)),
            labelled("New Folder", "folder.badge.plus", #selector(newFolder)),
            labelled("Delete", "trash", #selector(deleteSelection)),
            labelled("Clean Up Phone…", "sparkles", #selector(cleanUp)),
            NSView(), storagePopup, filter, previewToggle,   // back, up and the path are the tab's own toolbar and address bar
        ])
        actions.spacing = 6
        actions.setHuggingPriority(.required, for: .vertical)

        for (id, title, width) in [("name", "Name", 360.0), ("date", "Date modified", 170.0), ("size", "Size", 90.0), ("kind", "Type", 140.0)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = width
            c.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name")
            table.addTableColumn(c)
        }
        table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        table.rowHeight = 30
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.style = .fullWidth
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.menu = NSMenu()
        table.menu?.delegate = self
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true

        progress.style = .bar
        progress.isIndeterminate = false
        progress.isHidden = true
        progress.widthAnchor.constraint(equalToConstant: 180).isActive = true
        cancelButton.target = self; cancelButton.action = #selector(cancelTransfer); cancelButton.isHidden = true
        cancelButton.bezelStyle = .rounded; cancelButton.controlSize = .small
        showButton.target = self; showButton.action = #selector(showCopied); showButton.isHidden = true
        showButton.bezelStyle = .rounded; showButton.controlSize = .small
        status.lineBreakMode = .byTruncatingMiddle
        status.textColor = .secondaryLabelColor
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bottom = NSStackView(views: [status, showButton, NSView(), progress, cancelButton])
        bottom.spacing = 8

        spinner.style = .spinning
        spinner.controlSize = .regular
        overlayText.alignment = .center
        overlayText.font = .systemFont(ofSize: 14)
        overlayText.textColor = .secondaryLabelColor
        overlayText.preferredMaxLayoutWidth = 420
        overlayButton.bezelStyle = .rounded
        overlayButton.target = self
        overlayButton.action = #selector(overlayAction)
        overlay.orientation = .vertical
        overlay.spacing = 14
        overlay.alignment = .centerX
        overlay.setViews([spinner, overlayText, overlayButton], in: .center)

        previewToggle.bezelStyle = .texturedRounded
        previewToggle.setButtonType(.pushOnPushOff)
        previewToggle.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "Preview")
        previewToggle.toolTip = "Show or hide the preview of photos and videos"
        previewToggle.target = self
        previewToggle.action = #selector(togglePreview)
        previewToggle.state = previewOn ? .on : .off
        previewWidth = preview.widthAnchor.constraint(equalToConstant: previewOn ? 340 : 0)
        preview.isHidden = !previewOn
        for v in [actions, scroll, bottom, overlay, preview] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            actions.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            actions.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            actions.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: preview.leadingAnchor),
            preview.topAnchor.constraint(equalTo: scroll.topAnchor),
            preview.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            preview.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            previewWidth,
            bottom.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 6),
            bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
            overlay.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            overlay.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            overlay.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
        ])
        updateButtons()
    }

    /// The message over the list: a spinner while waiting, or text and an optional button.
    private func say(_ text: String?, spinning: Bool = false, button: String? = nil) {
        overlay.isHidden = text == nil
        overlayText.stringValue = text ?? ""
        spinner.isHidden = !spinning
        spinning ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        overlayButton.isHidden = button == nil
        overlayButton.title = button ?? ""
        table.alphaValue = text == nil ? 1 : 0.25
    }

    // MARK: Connecting

    private enum Blocked { case none, owner(pid_t), locked }
    private var blocked = Blocked.none

    fileprivate func connect() {
        retry?.invalidate()
        say("Connecting to \(info.name)…", spinning: true)
        let info = self.info
        if device == nil, let shared = Self.sessions[info.id] {
            Self.sessions[info.id]?.users += 1
            let d = shared.device
            d.queue.async {
                let list = (try? d.storages()) ?? []
                DispatchQueue.main.async { MainActor.assumeIsolated { self.connected(d, list) } }
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let d = try MTPDevice(info)
                let list = (try? d.queue.sync { try d.storages() }) ?? []
                DispatchQueue.main.async { MainActor.assumeIsolated { self.connected(d, list) } }
            } catch {
                let owner = MTPDeviceInfo.scan().first { $0.id == info.id }?.owner
                DispatchQueue.main.async { MainActor.assumeIsolated { self.failed(error, owner: owner) } }
            }
        }
    }

    private func connected(_ d: MTPDevice, _ list: [MTPStorage]) {
        guard !closed else { return }
        if device == nil, Self.sessions[info.id]?.device !== d { Self.sessions[info.id] = (d, 1) }
        device = d
        storages = list
        guard let first = list.first else {
            // Android lists no storage until the phone is unlocked and set to File transfer.
            blocked = .locked
            say("Unlock \(info.name).\nIf it still doesn't show its files, pull down the phone's notifications, tap the USB notice and choose File transfer.", spinning: true, button: "Try Again")
            retry = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.recheckStorage() }
            }
            return
        }
        blocked = .none
        storagePopup.removeAllItems()
        storagePopup.addItems(withTitles: list.map(\.name))
        storagePopup.isHidden = list.count < 2
        let previous = storage
        storage = list.first { $0.id == previous?.id } ?? first
        if path.isEmpty || previous == nil {
            navigate([], record: false)
        } else {
            // Back after a disconnect: find the same folder again by name (the phone may have renumbered things).
            let names = path.map(\.name), id = storage!.id
            d.queue.async {
                let chain = (try? Self.find(names, storage: id, on: d)) ?? []
                DispatchQueue.main.async { MainActor.assumeIsolated { self.navigate(chain, record: false) } }
            }
        }
        if cleanPending { cleanPending = false; cleanUp() }
        if let request = resumeAfterReconnect, let storage {
            resumeAfterReconnect = nil
            start(request, objects: nil, on: d, storage: storage)
        }
    }

    private func recheckStorage() {
        guard let d = device else { return connect() }
        d.queue.async {
            let list = (try? d.storages()) ?? []
            DispatchQueue.main.async { MainActor.assumeIsolated { self.connected(d, list) } }
        }
    }

    private func failed(_ error: Error, owner: String?) {
        if let owner, let pid = owner.split(separator: ",").first?.split(separator: " ").last.flatMap({ pid_t($0) }) {
            blocked = .owner(pid)
            let name = MTPDevice.ownerName(owner)
            say("\(name) is using \(info.name), and only one app can at a time.", button: "Quit \(name)")
        } else {
            blocked = .none
            say(error.localizedDescription, button: "Try Again")
        }
    }

    @objc private func overlayAction() {
        if case .owner(let pid) = blocked {
            NSRunningApplication(processIdentifier: pid)?.terminate()
            say("Waiting for it to quit…", spinning: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { MainActor.assumeIsolated { self.connect() } }
        } else if case .locked = blocked {
            recheckStorage()
        } else {
            connect()
        }
    }

    /// The phone left the USB bus. Often it's back a moment later (it re-plugs itself), so wait for it rather
    /// than declare it gone; PhoneWatcher calls reappeared() when it returns.
    private func lost() {
        retry?.invalidate()
        preview.clear()
        device = nil
        items = []; shown = []
        table.reloadData()
        let wasCopying = busy
        endTransfer(nil, quiet: true)
        if wasCopying, let job = lastCopy { resumeAfterReconnect = job }
        say("\(info.name) disconnected. Waiting for it to come back…\nIf it's still plugged in, unlock it; if not, plug it in again."
            + (resumeAfterReconnect != nil ? "\nThe copy carries on from where it stopped once it's back." : ""), spinning: true)
        updateButtons()
    }

    fileprivate var closed = false

    /// The tab closed or went elsewhere: let go of the phone (when no other tab shows it).
    func close() {
        guard !closed else { return }
        closed = true
        retry?.invalidate()
        preview.clear()
        guard let d = device else { return }
        device = nil
        if busy { d.cancel() }
        Self.giveBack(info.id, d)
    }

    /// Borrow the open connection (the phone cleaner does): one more user, so it stays open until given back.
    static func borrow(_ id: UInt64) -> MTPDevice? {
        guard let s = sessions[id] else { return nil }
        sessions[id]?.users += 1
        return s.device
    }

    static func giveBack(_ id: UInt64, _ d: MTPDevice) {
        guard let s = sessions[id], s.device === d else { return }
        if s.users <= 1 {
            sessions[id] = nil
            d.queue.async { d.close() }
        } else {
            sessions[id]?.users -= 1
        }
    }

    @objc func cleanUp() {
        guard device != nil, let storage else { return }
        PhoneCleaner.show(info, storage: storage)
    }

    // MARK: Browsing

    private var folderHandle: UInt32 { path.last?.handle ?? 0xFFFFFFFF }

    private func navigate(_ to: [MTPObject], record: Bool = true) {
        guard let d = device, let storage else { return }
        if record { history.append(path) }
        path = to
        generation += 1
        let gen = generation
        thumbs = [:]; thumbWanted = []
        items = []; shown = []
        table.reloadData()
        updatePath()
        say("Reading \(to.last?.name ?? storage.name)…", spinning: true)
        let parent = folderHandle
        d.queue.async {
            let result = Result { try d.list(storage: storage.id, parent: parent) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard gen == self.generation else { return }
                    switch result {
                    case .success(let list):
                        self.items = list.filter { !$0.name.hasPrefix(".") || Settings.shared.showHidden }
                        self.say(nil)
                        self.applySort()
                        if !Self.snapshotWalk.isEmpty {
                            let next = Self.snapshotWalk.removeFirst()
                            if let o = self.items.first(where: { $0.name == next }) { self.navigate(self.path + [o]) }
                        } else if let done = Self.snapshotDone {
                            Self.snapshotDone = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated { done(self) } }
                        }
                    case .failure(let e):
                        self.say(e.localizedDescription, button: "Try Again")
                        self.blocked = .locked
                    }
                }
            }
        }
    }

    private func updatePath() {
        onChange?(([info.name] + (storages.count > 1 ? [storage?.name ?? ""] : []) + path.map(\.name)).joined(separator: "  ›  "))
        updateButtons()
    }

    var canGoBack: Bool { !history.isEmpty }
    var canGoUp: Bool { !path.isEmpty }
    @objc func goBack() { if let last = history.popLast() { navigate(last, record: false) } }
    @objc func goUp() { if !path.isEmpty { navigate(Array(path.dropLast())) } }
    @objc func refresh() { if device == nil { connect() } else { navigate(path, record: false) } }
    func openSelected() { if selected.count == 1 { open(selected[0]) } }
    func renameSelected() { if table.selectedRow >= 0 { table.editColumn(0, row: table.selectedRow, with: nil, select: true) } }
    func selectAll() { table.selectAll(nil) }
    func focus() { window?.makeFirstResponder(table) }

    @objc private func storageChosen() {
        let i = storagePopup.indexOfSelectedItem
        guard storages.indices.contains(i) else { return }
        storage = storages[i]
        history = []
        navigate([], record: false)
    }

    private func applySort() {
        let key = table.sortDescriptors.first?.key ?? "name"
        let ascending = table.sortDescriptors.first?.ascending ?? true
        let text = filter.stringValue.trimmingCharacters(in: .whitespaces)
        shown = items.filter { text.isEmpty || $0.name.localizedCaseInsensitiveContains(text) }.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            let order: ComparisonResult
            switch key {
            case "date": order = (a.modified ?? .distantPast).compare(b.modified ?? .distantPast)
            case "size": order = a.size == b.size ? .orderedSame : (a.size < b.size ? .orderedAscending : .orderedDescending)
            case "kind": order = Self.kind(a).localizedStandardCompare(Self.kind(b))
            default: order = .orderedSame
            }
            if order != .orderedSame { return ascending ? order == .orderedAscending : order == .orderedDescending }
            let byName = a.name.localizedStandardCompare(b.name)
            return key == "name" && !ascending ? byName == .orderedDescending : byName == .orderedAscending
        }
        table.reloadData()
        updateStatus()
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { applySort() }
    func controlTextDidChange(_ obj: Notification) { if obj.object as? NSSearchField === filter { applySort() } }

    private func updateStatus() {
        guard progress.isHidden else { return }
        var parts = ["\(shown.count) item\(shown.count == 1 ? "" : "s")"]
        let chosen = selected
        if !chosen.isEmpty {
            let bytes = chosen.filter { !$0.isFolder }.reduce(UInt64(0)) { $0 + $1.size }
            parts.append("\(chosen.count) selected" + (bytes > 0 ? " (\(Format.size(Int64(bytes))))" : ""))
        }
        if let storage, storage.capacity > 0 {
            parts.append("\(Format.size(Int64(storage.free))) free of \(Format.size(Int64(storage.capacity)))")
        }
        status.stringValue = parts.joined(separator: "   ·   ")
    }

    private var selected: [MTPObject] { table.selectedRowIndexes.compactMap { shown.indices.contains($0) ? shown[$0] : nil } }
    /// What a command acts on: the selection, or the clicked row when right-clicking outside it.
    private var targets: [MTPObject] {
        let clicked = table.clickedRow
        if clicked >= 0, !table.selectedRowIndexes.contains(clicked), shown.indices.contains(clicked) { return [shown[clicked]] }
        return selected
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateStatus(); updateButtons(); updatePreview() }

    @objc private func togglePreview() {
        UserDefaults.standard.set(!previewOn, forKey: "phonePreview")
        previewToggle.state = previewOn ? .on : .off
        previewWidth.constant = previewOn ? 340 : 0
        preview.isHidden = !previewOn
        if previewOn { updatePreview() } else { preview.stopVideo() }
    }

    private func updatePreview() {
        guard previewOn else { return }
        let rows = table.selectedRowIndexes
        guard rows.count == 1, let i = rows.first, shown.indices.contains(i), let d = device else {
            return preview.clear(rows.count > 1 ? "\(rows.count) items selected" : "Select a photo or video to see it here.")
        }
        preview.show(shown[i], on: d)
    }

    private func updateButtons() {
        let ready = device != nil && storage != nil && !busy
        for b in actionButtons {
            switch b.action {
            case #selector(copyToMac), #selector(moveToMac), #selector(deleteSelection): b.isEnabled = ready && !selected.isEmpty
            default: b.isEnabled = ready
            }
        }
    }

    // MARK: Rows

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, shown.indices.contains(row) else { return nil }
        let o = shown[row]
        let id = column.identifier
        if id.rawValue == "name" {
            let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? {
                let c = NSTableCellView()
                c.identifier = id
                let image = NSImageView()
                image.imageScaling = .scaleProportionallyUpOrDown
                let text = NSTextField(labelWithString: "")
                text.lineBreakMode = .byTruncatingMiddle
                text.isEditable = true
                text.delegate = self
                text.focusRingType = .none
                c.imageView = image; c.textField = text
                for v in [image, text] { v.translatesAutoresizingMaskIntoConstraints = false; c.addSubview(v) }
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                    image.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 26), image.heightAnchor.constraint(equalToConstant: 26),
                    text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 8),
                    text.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -4),
                    text.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                ])
                return c
            }()
            cell.textField?.stringValue = o.name
            cell.imageView?.image = thumbs[o.handle] ?? Self.icon(o)
            if thumbs[o.handle] == nil, o.isImage || o.isVideo { wantThumb(o.handle) }
            return cell
        }
        let text: String
        switch id.rawValue {
        case "date": text = o.modified.map { Self.dateFormat.string(from: $0) } ?? ""
        case "size": text = o.isFolder ? "" : Format.size(Int64(o.size))
        default: text = Self.kind(o)
        }
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let l = NSTextField(labelWithString: "")
            l.textColor = .secondaryLabelColor
            l.lineBreakMode = .byTruncatingTail
            l.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(l)
            c.textField = l
            NSLayoutConstraint.activate([l.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                                         l.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -4),
                                         l.centerYAnchor.constraint(equalTo: c.centerYAnchor)])
            return c
        }()
        cell.textField?.alignment = id.rawValue == "size" ? .right : .left
        cell.textField?.stringValue = text
        return cell
    }

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private static func kind(_ o: MTPObject) -> String {
        if o.isFolder { return "Folder" }
        return UTType(filenameExtension: o.ext)?.localizedDescription?.capitalizedFirst ?? (o.ext.isEmpty ? "File" : o.ext.uppercased() + " file")
    }

    private static func icon(_ o: MTPObject) -> NSImage {
        if o.isFolder { return Icons.forType(UTType.folder.identifier) }
        return NSWorkspace.shared.icon(for: UTType(filenameExtension: o.ext) ?? .data)
    }

    /// Thumbnails come from the phone one at a time, only for rows that get drawn.
    private func wantThumb(_ handle: UInt32) {
        guard let d = device, !thumbWanted.contains(handle) else { return }
        thumbWanted.insert(handle)
        let gen = generation
        d.queue.async {
            let data = try? d.thumbnail(handle)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard gen == self.generation, let data, let image = NSImage(data: data) else { return }
                    self.thumbs[handle] = image
                    if let row = self.shown.firstIndex(where: { $0.handle == handle }),
                       let cell = self.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView {
                        cell.imageView?.image = image
                    }
                }
            }
        }
    }

    // MARK: Opening

    @objc private func openClicked() {
        let row = table.clickedRow
        guard row >= 0, shown.indices.contains(row) else { return }
        open(shown[row])
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch (event.keyCode, mods.contains(.command)) {
        case (36, false), (76, false): if selected.count == 1 { open(selected[0]) } else { super.keyDown(with: event) }   // Return
        case (125, true): if selected.count == 1 { open(selected[0]) }                                                    // ⌘↓
        case (126, true): goUp()                                                                                         // ⌘↑
        case (51, true), (117, _): deleteSelection()                                                                     // ⌘⌫, Delete
        case (33, true): goBack()                                                                                        // ⌘[
        case (15, true): refresh()                                                                                       // ⌘R
        default: super.keyDown(with: event)
        }
    }

    private func open(_ o: MTPObject) {
        if o.isFolder { return navigate(path + [o]) }
        // A file: copy it to a cache folder and open it with its usual app.
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.itzkin.elxplorer/Phone/\(o.handle)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let target = cache.appendingPathComponent(o.name)
        if let size = try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize, UInt64(size) == o.size {
            NSWorkspace.shared.open(target)
            return
        }
        run("Opening \(o.name)", total: o.size) { d, step in
            try d.download(o, to: target) { step($0) }
            return { NSWorkspace.shared.open(target) }
        }
    }

    // MARK: Transfers

    private var transferStart = Date()
    private var runToken = 0

    /// Runs `work` on the device's queue with the progress bar showing; `step` reports bytes done in this job.
    /// `work` returns what to do on the main thread when it finished.
    private func run(_ title: String, total: UInt64, _ work: @escaping (MTPDevice, @escaping (UInt64) -> Void) throws -> (() -> Void)?) {
        guard let d = device, !busy else { return }
        busy = true
        d.resetCancel()
        updateButtons()
        progress.isHidden = false
        progress.isIndeterminate = total == 0
        progress.doubleValue = 0
        progress.maxValue = Double(max(total, 1))
        if total == 0 { progress.startAnimation(nil) }
        cancelButton.isHidden = false
        showButton.isHidden = true
        status.stringValue = title + "…"
        transferStart = Date()
        runToken += 1
        let token = runToken
        var lastShown = Date.distantPast
        let step: (UInt64) -> Void = { done in
            let now = Date()
            guard now.timeIntervalSince(lastShown) > 0.1 else { return }
            lastShown = now
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let job = self.currentJob {
                        self.progress.isIndeterminate = false
                        self.progress.maxValue = 1
                        self.progress.doubleValue = job.fraction
                        self.status.stringValue = job.line
                        return
                    }
                    self.progress.doubleValue = Double(done)
                    let seconds = max(Date().timeIntervalSince(self.transferStart), 0.1)
                    let rate = Double(done) / seconds
                    var text = "\(title)…  \(Format.size(Int64(done))) of \(Format.size(Int64(total)))"
                    if rate > 0, total > done { text += "  ·  \(Self.remaining(Double(total - done) / rate)) left" }
                    self.status.stringValue = text
                }
            }
        }
        d.queue.async {
            let result = Result { try work(d, step) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // A copy that died with a disconnect may report after its resumed successor started: ignore it.
                    guard token == self.runToken, self.device === d else { return }
                    switch result {
                    case .success(let then): self.endTransfer(nil); then?()
                    case .failure(let e): self.endTransfer(e)
                    }
                }
            }
        }
    }

    private static func remaining(_ s: Double) -> String {
        s < 60 ? "\(Int(s.rounded(.up))) s" : s < 3600 ? "\(Int((s / 60).rounded(.up))) min" : String(format: "%.1f h", s / 3600)
    }

    private func endTransfer(_ error: Error?, quiet: Bool = false) {
        guard busy || !quiet else { return }
        busy = false
        progress.isHidden = true
        progress.stopAnimation(nil)
        cancelButton.isHidden = true
        updateButtons()
        updateStatus()
        if !quiet, device != nil, let error, (error as? MTPError)?.message != MTPError.cancelled.message, let window, window.isVisible {
            let alert = NSAlert()
            alert.messageText = "That didn't finish"
            alert.informativeText = error.localizedDescription
            alert.beginSheetModal(for: window)
        }
    }

    @objc private func cancelTransfer() { device?.cancel(); status.stringValue = "Stopping…" }

    /// Every file under the given items, with the folder path it goes in (on the Mac side).
    private nonisolated static func expand(_ objects: [MTPObject], on d: MTPDevice, into folder: String = "") throws -> [(MTPObject, String)] {
        var out: [(MTPObject, String)] = []
        for o in objects {
            if o.isFolder {
                out.append((o, folder))
                out += try expand(d.list(storage: o.storage, parent: o.handle), on: d, into: folder + o.name + "/")
            } else {
                out.append((o, folder))
            }
        }
        return out
    }

    @objc func copyToMac() { chooseMacFolder(move: false) }
    @objc func moveToMac() { chooseMacFolder(move: true) }

    private func chooseMacFolder(move: Bool) {
        let chosen = targets
        guard !chosen.isEmpty, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = move ? "Move Here" : "Copy Here"
        panel.message = move ? "The items are copied here, checked, then deleted from \(info.name)." : "Copy to this folder"
        panel.directoryURL = Settings.shared.phoneDestination ?? Home.url.appendingPathComponent("Downloads")
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let folder = panel.url else { return }
                Settings.shared.phoneDestination = folder
                self.copy(chosen, to: folder, move: move)
            }
        }
    }

    func copy(_ chosen: [MTPObject], to folder: URL, move: Bool, done: ((Bool) -> Void)? = nil) {
        guard let d = device, !busy, let storage else { return }
        let request = CopyRequest(folders: path.map(\.name), names: chosen.map(\.name), to: folder, move: move)
        lastCopy = request
        start(request, objects: chosen, on: d, storage: storage, done: done)
    }

    /// Runs a copy. With `objects` nil (carrying on after a reconnect) the items are found again by name.
    private func start(_ request: CopyRequest, objects: [MTPObject]?, on d: MTPDevice, storage: MTPStorage, done: ((Bool) -> Void)? = nil) {
        let folder = request.to, move = request.move
        let verb = move ? "Moving" : "Copying"
        let job = CopyJob(source: info.name, destination: folder, verb: verb, cancel: { [weak d] in d?.cancel() })
        currentJob = job
        CopyJobs.begin(job)
        let title = request.names.count == 1 ? "\(verb) \(request.names[0])" : "\(verb) \(request.names.count) items"
        let asker = ConflictAsker(), source = info.name
        run(title, total: 0) { d, step in
            defer { DispatchQueue.main.async { MainActor.assumeIsolated { CopyJobs.end(job); if self.currentJob === job { self.currentJob = nil } } } }
            var chosen = objects ?? []
            if objects == nil {
                let parent = try Self.find(request.folders, storage: storage.id, on: d).last?.handle ?? 0xFFFFFFFF
                let here = try d.list(storage: storage.id, parent: parent)
                chosen = request.names.compactMap { n in here.first { $0.name == n } }
                if chosen.isEmpty { throw MTPError(message: "Those items aren't on the phone any more.") }
            }
            let all = try Self.expand(chosen, on: d)
            let files = all.filter { !$0.0.isFolder }
            job.add(files: files.count, bytes: files.reduce(UInt64(0)) { $0 + $1.0.size })
            var base: UInt64 = 0
            var tops: [URL] = []
            var made: [String: URL] = ["": folder]
            var copiedFiles = 0
            for (o, sub) in all {
                guard let parent = made[sub] else { continue }
                if o.isFolder {
                    // A folder of that name already there is filled in (that's how a copy carries on), not doubled.
                    let dir = Self.folder(o.name, in: parent)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    made[sub + o.name + "/"] = dir
                    if sub.isEmpty { tops.append(dir) }
                    continue
                }
                guard let (target, have) = try Self.place(o, in: parent, on: d, asker: asker, source: source) else {
                    job.skipped(0)
                    base += o.size
                    step(base)
                    continue
                }
                if have == o.size {
                    job.skipped(o.size)
                    step(base + o.size)
                } else {
                    job.starting(o.name)
                    if have > 0 { job.resumed(have) }
                    var last: UInt64 = 0
                    try d.download(o, to: target, offset: have) { n in job.progress(n - last); last = n; step(base + have + n) }
                    let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init) ?? 0
                    guard size == o.size else { throw MTPError(message: "\(o.name) arrived incomplete (\(size) of \(o.size) bytes). Nothing was deleted from the phone.") }
                    if let m = o.modified { try? FileManager.default.setAttributes([.modificationDate: m], ofItemAtPath: target.path) }
                    job.fileDone()
                }
                base += o.size
                copiedFiles += 1
                if sub.isEmpty { tops.append(target) }
            }
            if move {
                // Only after everything arrived whole: delete the top items (a folder takes its contents with it).
                for o in chosen { try d.delete(o.handle) }
            }
            let skipped = job.snapshot.skipped
            return {
                self.lastCopy = nil
                self.lastCopied = tops.count == 1 ? tops[0] : folder
                self.status.stringValue = "\(move ? "Moved" : "Copied") \(copiedFiles) file\(copiedFiles == 1 ? "" : "s") to \(folder.lastPathComponent)"
                    + (skipped > 0 ? " (\(skipped) were already there)" : "")
                self.showButton.isHidden = false
                if move {
                    let gone = Set(chosen.map(\.handle))
                    self.items.removeAll { gone.contains($0.handle) }
                    self.applySort()
                }
                done?(true)
            }
        }
    }

    /// The folders named, from the top of the storage down.
    private nonisolated static func find(_ names: [String], storage: UInt32, on d: MTPDevice) throws -> [MTPObject] {
        var parent: UInt32 = 0xFFFFFFFF
        var chain: [MTPObject] = []
        for n in names {
            guard let o = try d.list(storage: storage, parent: parent).first(where: { $0.name == n && $0.isFolder }) else {
                throw MTPError(message: "The folder \(n) isn't on the phone any more.")
            }
            chain.append(o)
            parent = o.handle
        }
        return chain
    }

    /// The Mac folder for a phone folder: the one already there if there is one.
    private nonisolated static func folder(_ name: String, in parent: URL) -> URL {
        let dir = parent.appendingPathComponent(name)
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) || isDir.boolValue { return dir }
        return FileOps.freeName(for: name, in: parent, copySuffix: false)
    }

    /// Where a phone file goes in `parent`, and how many of its bytes are already there: all of them (copied
    /// before: skip it), some (a copy that was cut off: carry on), or none. That only counts when what's there
    /// matches the phone's file byte for byte at its start (and end, when whole). Anything else of that name is
    /// a real clash and the person is asked. nil = skip it.
    private nonisolated static func place(_ o: MTPObject, in parent: URL, on d: MTPDevice, asker: ConflictAsker, source: String) throws -> (URL, UInt64)? {
        let url = parent.appendingPathComponent(o.name)
        guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]) else { return (url, 0) }
        if v.isDirectory == true { return (FileOps.freeName(for: o.name, in: parent, copySuffix: false), 0) }   // a folder of that name: never replaced
        let size = UInt64(v.fileSize ?? 0)
        if size > 0, size <= o.size, Self.sameStart(url, o, size, on: d) { return (url, size) }
        switch asker.ask(o.name, in: parent, existing: url, incoming: (o.size, o.modified), source: source) {
        case .replace: return (url, 0)
        case .skip: return nil
        case .keepBoth: return (FileOps.freeName(for: o.name, in: parent, copySuffix: false), 0)
        case .stop: throw MTPError.cancelled
        }
    }

    private nonisolated static func sameStart(_ url: URL, _ o: MTPObject, _ size: UInt64, on d: MTPDevice) -> Bool {
        let n = Int(min(size, 65_536))
        guard let h = try? FileHandle(forReadingFrom: url), let mine = try? h.read(upToCount: n) else { return false }
        try? h.close()
        guard let theirs = try? d.partial(o, offset: 0, length: UInt32(n)) else { return false }
        if mine != theirs { return false }
        // A whole file: check its end too.
        guard size == o.size, size > UInt64(n) else { return true }
        guard let h2 = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h2.close() }
        try? h2.seek(toOffset: size - UInt64(n))
        guard let mineEnd = try? h2.read(upToCount: n), let theirEnd = try? d.partial(o, offset: size - UInt64(n), length: UInt32(n)) else { return false }
        return mineEnd == theirEnd
    }

    @objc private func showCopied() {
        guard let url = lastCopied else { return }
        (NSApp.delegate as? AppDelegate)?.reveal(url)
    }

    @objc func sendToPhone() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Send"
        panel.message = "Send to \(([storage?.name ?? info.name] + path.map(\.name)).joined(separator: " › "))"
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { if response == .OK { self.send(panel.urls, into: self.path.last) } }
        }
    }

    /// Sends Mac files and folders to a folder on the phone (nil = the folder shown).
    private func send(_ urls: [URL], into target: MTPObject?) {
        guard let storage else { return }
        let fm = FileManager.default
        var files: [(URL, String)] = []   // every item with its folder path relative to the drop
        for url in urls {
            files.append((url, ""))
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                let base = url.deletingLastPathComponent().path
                for case let item as URL in walker {
                    let rel = String(item.deletingLastPathComponent().path.dropFirst(base.count + 1)) + "/"
                    files.append((item, rel))
                }
            }
        }
        let total = files.reduce(UInt64(0)) { $0 + UInt64((try? $1.0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let parentHandle = target?.handle ?? folderHandle
        let showing = target == nil
        let title = urls.count == 1 ? "Sending \(urls[0].lastPathComponent)" : "Sending \(urls.count) items"
        let existingHere = Set(items.map { $0.name.lowercased() })
        run(title, total: total) { d, step in
            var base: UInt64 = 0
            var folders: [String: UInt32] = ["": parentHandle]
            var taken: [UInt32: Set<String>] = [:]
            func names(in handle: UInt32) -> Set<String> {
                if let t = taken[handle] { return t }
                let t = handle == parentHandle && showing ? existingHere : Set(((try? d.list(storage: storage.id, parent: handle)) ?? []).map { $0.name.lowercased() })
                taken[handle] = t
                return t
            }
            var added: [UInt32] = []
            for (url, sub) in files {
                guard let parent = folders[sub] else { continue }
                let name = Self.freeName(url.lastPathComponent, among: names(in: parent))
                taken[parent, default: []].insert(name.lowercased())
                let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                let handle: UInt32
                if isFolder {
                    handle = try d.makeFolder(name, storage: storage.id, parent: parent)
                    folders[sub + url.lastPathComponent + "/"] = handle
                    taken[handle] = []
                } else {
                    handle = try d.upload(url, name: name, storage: storage.id, parent: parent) { step(base + $0) }
                    base += UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
                if sub.isEmpty { added.append(handle) }
            }
            let objects = showing ? added.compactMap { try? d.object($0) } : []
            return {
                self.items += objects
                self.applySort()
                let rows = IndexSet(self.shown.indices.filter { i in objects.contains { $0.handle == self.shown[i].handle } })
                self.table.selectRowIndexes(rows, byExtendingSelection: false)
                if let first = rows.first { self.table.scrollRowToVisible(first) }
                self.status.stringValue = "Sent \(files.count) item\(files.count == 1 ? "" : "s") to \(self.info.name)"
            }
        }
    }

    /// "photo.jpg" → "photo (2).jpg" when the name is taken (names on a phone are case-insensitive).
    private nonisolated static func freeName(_ name: String, among taken: Set<String>) -> String {
        guard taken.contains(name.lowercased()) else { return name }
        let ext = (name as NSString).pathExtension, base = (name as NSString).deletingPathExtension
        for n in 2... {
            let candidate = "\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
            if !taken.contains(candidate.lowercased()) { return candidate }
        }
        return name
    }

    @objc func newFolder() {
        guard let d = device, let storage, !busy else { return }
        let name = Self.freeName("New Folder", among: Set(items.map { $0.name.lowercased() }))
        let parent = folderHandle
        d.queue.async {
            let result = Result { () -> MTPObject in let h = try d.makeFolder(name, storage: storage.id, parent: parent); return try d.object(h) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch result {
                    case .success(let o):
                        self.items.append(o)
                        self.applySort()
                        if let row = self.shown.firstIndex(where: { $0.handle == o.handle }) {
                            self.table.selectRowIndexes([row], byExtendingSelection: false)
                            self.table.scrollRowToVisible(row)
                            self.table.editColumn(0, row: row, with: nil, select: true)
                        }
                    case .failure(let e): self.endTransfer(e)
                    }
                }
            }
        }
    }

    @objc func deleteSelection() {
        let chosen = targets
        guard !chosen.isEmpty, let window, device != nil, !busy else { return }
        let alert = NSAlert()
        alert.messageText = chosen.count == 1 ? "Delete “\(chosen[0].name)” from \(info.name)?" : "Delete \(chosen.count) items from \(info.name)?"
        alert.informativeText = "This can't be undone: a phone has no Trash to restore from." + (chosen.contains { $0.isFolder } ? " Folders are deleted with everything in them." : "")
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .alertFirstButtonReturn else { return }
                self.run(chosen.count == 1 ? "Deleting \(chosen[0].name)" : "Deleting \(chosen.count) items", total: 0) { d, _ in
                    var gone: Set<UInt32> = []
                    var failure: Error?
                    for o in chosen {
                        do { try d.delete(o.handle); gone.insert(o.handle) } catch { failure = error }
                    }
                    if let failure, gone.isEmpty { throw failure }
                    return {
                        self.items.removeAll { gone.contains($0.handle) }
                        self.applySort()
                        if let failure { self.endTransfer(failure) }
                    }
                }
            }
        }
    }

    // Rename: edit the name in place.
    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field !== filter else { return }
        let row = table.row(for: field)
        guard shown.indices.contains(row), let d = device else { return }
        let o = shown[row]
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != o.name, !name.contains("/") else { field.stringValue = o.name; return }
        d.queue.async {
            let result = Result { try d.rename(o.handle, to: name) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch result {
                    case .success:
                        if let i = self.items.firstIndex(where: { $0.handle == o.handle }) { self.items[i].name = name }
                        self.applySort()
                    case .failure(let e):
                        field.stringValue = o.name
                        self.endTransfer(e)
                    }
                }
            }
        }
    }

    // MARK: Right-click

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let chosen = targets
        func add(_ title: String, _ action: Selector) { menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
        if chosen.count == 1 { add(chosen[0].isFolder ? "Open" : "Open on the Mac", #selector(openTargets)) }
        if !chosen.isEmpty {
            add("Copy to Mac…", #selector(copyToMac))
            add("Move to Mac…", #selector(moveToMac))
            if chosen.count == 1 { add("Rename", #selector(renameTarget)) }
            menu.addItem(.separator())
            add("Delete…", #selector(deleteSelection))
            menu.addItem(.separator())
        }
        add("Send to Phone…", #selector(sendToPhone))
        add("New Folder", #selector(newFolder))
        add("Refresh", #selector(refresh))
        if busy { menu.items.forEach { $0.isEnabled = $0.action == #selector(refresh) } }
    }

    @objc private func openTargets() { if let o = targets.first { open(o) } }
    @objc private func renameTarget() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        if row >= 0 { table.editColumn(0, row: row, with: nil, select: true) }
    }

    // MARK: Drag out (file promises: the copy happens when dropped) and in (send to the phone)

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard shown.indices.contains(row), device != nil else { return nil }
        let o = shown[row]
        let type = o.isFolder ? UTType.folder : (UTType(filenameExtension: o.ext) ?? .data)
        let provider = PhonePromise(fileType: type.identifier, delegate: self)
        provider.userInfo = ["handle": o.handle]
        provider.token = "\(info.id):\(o.handle)"
        return provider
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        Self.onMain { self.object(for: provider)?.name ?? "File" }
    }

    /// Drags into the same folder share one job in that window's bottom bar; it ends with the last of them.
    private static var dragJobs: [URL: (job: CopyJob, pending: Int)] = [:]

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        let (found, device, name) = Self.onMain { (self.object(for: provider), self.device, self.info.name) }
        guard let o = found, let d = device else { return completionHandler(MTPError(message: "That item is gone.")) }
        let folder = url.deletingLastPathComponent().standardizedFileURL
        let job: CopyJob = Self.onMain {
            if let j = Self.dragJobs[folder] { Self.dragJobs[folder]!.pending += 1; return j.job }
            let j = CopyJob(source: name, destination: folder, verb: "Copying", cancel: { [weak d] in d?.cancel() })
            Self.dragJobs[folder] = (j, 1)
            CopyJobs.begin(j)
            return j
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.status.stringValue = "Copying \(o.name)…" } }
        let asker = ConflictAsker()
        // macOS names the drop "Name 2" when Name is taken. If Name is this same item (a folder to fill in, or the
        // same file whole or half-copied), carry on there instead, and leave nothing behind as "Name 2".
        var url = url
        let original = folder.appendingPathComponent(o.name)
        if url.lastPathComponent != o.name, let v = try? original.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) {
            let size = UInt64(v.fileSize ?? 0)
            let same = o.isFolder ? v.isDirectory == true
                : v.isDirectory != true && size > 0 && size <= o.size && d.queue.sync { Self.sameStart(original, o, size, on: d) }
            if same { url = original }
        }
        let result = Result {
            try d.queue.sync {
                func one(_ item: MTPObject, at proposed: URL) throws {
                    let parent = proposed.deletingLastPathComponent()
                    guard var (target, have) = try Self.place(item, in: parent, on: d, asker: asker, source: name) else { job.skipped(0); return }
                    // "Keep Both" on the dropped item itself: use the name macOS already picked for it.
                    if have == 0, target.lastPathComponent != item.name, proposed.lastPathComponent != item.name { target = proposed }
                    if have == item.size { job.skipped(item.size); return }
                    job.starting(item.name)
                    if have > 0 { job.resumed(have) }
                    var last: UInt64 = 0
                    try d.download(item, to: target, offset: have) { n in job.progress(n - last); last = n }
                    if let m = item.modified { try? FileManager.default.setAttributes([.modificationDate: m], ofItemAtPath: target.path) }
                    job.fileDone()
                }
                if !o.isFolder { job.add(files: 1, bytes: o.size); return try one(o, at: url) }
                var made: [String: URL] = ["": url]
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                let all = try Self.expand(d.list(storage: o.storage, parent: o.handle), on: d)
                let files = all.filter { !$0.0.isFolder }
                job.add(files: files.count, bytes: files.reduce(UInt64(0)) { $0 + $1.0.size })
                for (item, sub) in all {
                    guard let parent = made[sub] else { continue }
                    let target = parent.appendingPathComponent(item.name)
                    if item.isFolder {
                        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                        made[sub + item.name + "/"] = target
                    } else {
                        try one(item, at: target)
                    }
                }
            }
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let j = Self.dragJobs[folder], j.job === job {
                    if j.pending <= 1 { Self.dragJobs[folder] = nil; CopyJobs.end(job) } else { Self.dragJobs[folder]!.pending -= 1 }
                }
                self.updateStatus()
            }
        }
        if case .failure(let e) = result { completionHandler(e) } else { completionHandler(nil) }
    }

    // AppKit asks for the queue (and the names) from its file-coordination threads, not the main one: answering
    // must not insist on the main thread (that crashed, 2026-12-06).
    private nonisolated(unsafe) static let promiseQueue: OperationQueue = {
        let q = OperationQueue(); q.qualityOfService = .userInitiated; return q
    }()
    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.promiseQueue }

    /// Runs on the main thread whichever thread asks, without deadlocking when that already is the main thread.
    private nonisolated static func onMain<T>(_ work: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated(work) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(work) }
    }

    /// Phone items dropped on an Elxplorer folder: copied by Elxplorer itself (folders filled in, copies carried
    /// on, clashes asked about) rather than through macOS, which renames clashes "Name 2" without asking.
    static func drop(_ tokens: [String], into folder: URL) -> Bool {
        let pairs = tokens.compactMap { t -> (UInt64, UInt32)? in
            let p = t.split(separator: ":")
            guard p.count == 2, let id = UInt64(p[0]), let h = UInt32(p[1]) else { return nil }
            return (id, h)
        }
        guard let id = pairs.first?.0, let view = live.allObjects.first(where: { $0.info.id == id && $0.device != nil && !$0.busy }) else { return false }
        let handles = Set(pairs.map(\.1))
        let objects = view.items.filter { handles.contains($0.handle) }
        guard !objects.isEmpty else { return false }
        view.copy(objects, to: folder, move: false)
        return true
    }

    private func object(for provider: NSFilePromiseProvider) -> MTPObject? {
        guard let handle = (provider.userInfo as? [String: UInt32])?["handle"] else { return nil }
        return items.first { $0.handle == handle }
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        guard device != nil, !busy, (info.draggingSource as? NSTableView) !== table else { return [] }
        if op == .on, shown.indices.contains(row), shown[row].isFolder { return .copy }
        tableView.setDropRow(-1, dropOperation: .on)
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        let target = dropOperation == .on && shown.indices.contains(row) && shown[row].isFolder ? shown[row] : nil
        send(urls, into: target)
        return true
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// A phone item being dragged: a file promise for other apps, plus a note Elxplorer's own folders recognise.
final class PhonePromise: NSFilePromiseProvider {
    static let type = NSPasteboard.PasteboardType("com.itzkin.elxplorer.phone-item")
    var token = ""
    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [Self.type]
    }
    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == Self.type ? token : super.pasteboardPropertyList(forType: type)
    }
}
