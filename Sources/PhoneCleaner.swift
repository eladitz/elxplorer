// Clean Up for a phone: one walk over the phone's storage (over USB, MTP) that finds the biggest files, exact
// duplicates and what Android leaves behind. Duplicates go size → first and last 64 KB → SHA-256 of the whole
// file, read straight from the phone, so nothing counts as a copy unless every byte matches (like Clean Up on the
// Mac). Ticked items can be moved to the Mac (copied, checked, then deleted from the phone) or deleted. A phone has
// no Trash: deleting there is for good, and the confirmation says so.

import AppKit
import UniformTypeIdentifiers

struct PhoneItem {
    let object: MTPObject
    let path: String             // folder on the phone, "DCIM/Camera"
    var why: String
    var safe = false             // known leftovers: ticked from the start
    var size: Int64 { Int64(object.size) }
}

final class PhoneScan: @unchecked Sendable {
    struct Result {
        var all: [PhoneItem] = []
        var biggest: [PhoneItem] = []
        var duplicates: [[PhoneItem]] = []
        var junk: [PhoneItem] = []
        var files = 0
        var bytes: Int64 = 0
        var stopped = false
    }
    private let lock = NSLock()
    private var status = "Reading the phone's folders…"
    private var stopFlag = false
    func stop() { lock.lock(); stopFlag = true; lock.unlock() }
    var stopped: Bool { lock.lock(); defer { lock.unlock() }; return stopFlag }
    var progress: String { lock.lock(); defer { lock.unlock() }; return status }
    private func say(_ s: String) { lock.lock(); status = s; lock.unlock() }

    /// Runs on the device's queue.
    func run(_ d: MTPDevice, storage: MTPStorage) -> Result {
        var r = Result()
        var all: [PhoneItem] = []
        var folders: [(UInt32, String)] = [(0xFFFFFFFF, "")]
        while let (handle, path) = folders.popLast() {
            if stopped { r.stopped = true; return r }
            say("Reading \(path.isEmpty ? storage.name : path)…  \(r.files) files so far")
            guard let list = try? d.list(storage: storage.id, parent: handle) else { continue }
            for o in list {
                let inside = path.isEmpty ? o.name : path + "/" + o.name
                if o.isFolder {
                    if let why = Self.junkFolder(o.name, path: path) {
                        // A thumbnail cache: one item with everything in it (sized by walking it).
                        let size = (try? Self.size(of: o, d)) ?? 0
                        var folder = o
                        folder.size = UInt64(size)
                        if size > 0 { r.junk.append(PhoneItem(object: folder, path: path, why: why, safe: true)) }
                        continue
                    }
                    folders.append((o.handle, inside))
                    continue
                }
                r.files += 1
                r.bytes += Int64(o.size)
                let item = PhoneItem(object: o, path: path, why: Self.describe(o, path: path))
                all.append(item)
                if let junk = Self.junk(o, path: path) { r.junk.append(junk) }
            }
        }
        r.all = all
        r.biggest = Array(all.filter { $0.size >= 1_000_000 }.sorted { $0.size > $1.size }.prefix(400))

        // Duplicates: same size, then the same first and last 64 KB, then the same SHA-256.
        let junkHandles = Set(r.junk.map(\.object.handle))
        let bySize = Dictionary(grouping: all.filter { $0.size >= 100_000 && !junkHandles.contains($0.object.handle) }, by: \.size).filter { $0.value.count > 1 }
        var checked = 0
        let candidates = bySize.values.reduce(0) { $0 + $1.count }
        for (size, same) in bySize.sorted(by: { $0.key > $1.key }) {
            if stopped { r.stopped = true; break }
            var byEnds: [Data: [PhoneItem]] = [:]
            for it in same {
                checked += 1
                say("Comparing possible duplicates…  \(checked) of \(candidates)")
                let n = UInt32(min(Int64(65_536), size))
                guard let head = try? d.partial(it.object, offset: 0, length: n),
                      let tail = try? d.partial(it.object, offset: UInt64(size) - UInt64(n), length: n) else { continue }
                byEnds[head + tail, default: []].append(it)
            }
            for group in byEnds.values where group.count > 1 {
                var byHash: [Data: [PhoneItem]] = [:]
                for it in group {
                    if stopped { break }
                    say("Checking \(it.object.name) byte for byte (\(Format.size(it.size)))…")
                    if let h = try? d.sha256(it.object, progress: { _ in }) { byHash[h, default: []].append(it) }
                }
                for copies in byHash.values where copies.count > 1 {
                    // Oldest first: that's the one "Tick Extra Copies" keeps.
                    r.duplicates.append(copies.sorted { ($0.object.modified ?? .distantFuture) < ($1.object.modified ?? .distantFuture) })
                }
            }
        }
        r.duplicates.sort { $0[0].size * Int64($0.count - 1) > $1[0].size * Int64($1.count - 1) }
        return r
    }

    private static func size(of folder: MTPObject, _ d: MTPDevice) throws -> Int64 {
        try d.list(storage: folder.storage, parent: folder.handle).reduce(0) { $0 + ($1.isFolder ? (try size(of: $1, d)) : Int64($1.size)) }
    }

    // MARK: What things are

    /// Which app (or source) a file belongs to, and the part of it: ("WhatsApp", "WhatsApp Video"),
    /// ("Camera", "Videos"), ("Telegram", "Telegram Documents"), ("Downloads", "PDF files").
    static func owner(_ item: PhoneItem) -> (app: String, part: String) {
        let parts = item.path.split(separator: "/").map(String.init)
        let o = item.object
        func at(_ i: Int, or fallback: String = "Loose files") -> String { parts.count > i ? parts[i] : fallback }
        let kind = o.isVideo ? "Videos" : o.isImage ? "Photos" : (o.ext.isEmpty ? "Other files" : o.ext.uppercased() + " files")
        guard let top = parts.first else { return ("Loose files", kind) }
        switch top.lowercased() {
        case "android" where parts.count >= 3:
            let area = parts[1].lowercased()
            let app = appName(parts[2])
            if area == "obb" { return (app, "Game and app data") }
            // Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Video/Sent
            if parts.count > 3, parts[3].lowercased().hasPrefix("whatsapp") {
                return (app, Self.whatsAppPart(Array(parts.dropFirst(4))))
            }
            // Apps that keep their own folder inside (…/org.telegram.messenger/Telegram/Telegram Video): go past it.
            if parts.count > 4, parts[3].lowercased() == app.lowercased() { return (app, parts[4]) }
            return (app, at(3, or: kind))
        case "telegram":
            return ("Telegram", at(1, or: kind))
        case "whatsapp", "whatsapp business":
            return (top, Self.whatsAppPart(Array(parts.dropFirst(1))))
        case "dcim":
            let sub = at(1, or: "Camera")
            if sub.lowercased() == "camera" { return ("Camera", kind) }
            if sub.lowercased() == "screenshots" { return ("Screenshots", kind) }
            return (sub, kind)
        case "pictures", "movies", "music", "documents":
            guard parts.count > 1 else { return (top, kind) }
            if parts[1].lowercased() == "screenshots" { return ("Screenshots", kind) }
            return (parts[1], at(2, or: kind))
        case "download", "downloads": return ("Downloads", kind)
        case "recordings": return ("Recordings", kind)
        default: return (top, parts.count > 1 ? parts[1] : kind)
        }
    }

    /// "Media/WhatsApp Video/Sent" → "WhatsApp Video (sent)"; "Databases" → "Chat backups".
    private static func whatsAppPart(_ rest: [String]) -> String {
        guard let first = rest.first else { return "Loose files" }
        switch first.lowercased() {
        case "media":
            guard rest.count > 1 else { return "Media" }
            let name = rest[1] == ".Statuses" ? "Statuses you viewed" : rest[1]
            return rest.count > 2 && rest[2].lowercased() == "sent" ? name + " (sent by you)" : name
        case "databases": return "Chat backups"
        case "backups": return "Settings backups"
        default: return first
        }
    }

    static func appName(_ package: String) -> String {
        let known = ["com.whatsapp": "WhatsApp", "com.whatsapp.w4b": "WhatsApp Business", "org.telegram.messenger": "Telegram",
                     "org.thunderdog.challegram": "Telegram X", "com.instagram.android": "Instagram", "com.facebook.orca": "Messenger",
                     "com.facebook.katana": "Facebook", "com.snapchat.android": "Snapchat", "com.zhiliaoapp.musically": "TikTok",
                     "com.google.android.apps.photos": "Google Photos", "com.google.android.youtube": "YouTube",
                     "com.spotify.music": "Spotify", "com.viber.voip": "Viber", "org.thoughtcrime.securesms": "Signal",
                     "com.google.android.gm": "Gmail", "com.android.chrome": "Chrome", "com.discord": "Discord",
                     "com.google.android.apps.messaging": "Messages", "com.netflix.mediaclient": "Netflix",
                     "com.google.android.GoogleCamera": "Pixel Camera", "com.google.android.apps.recorder": "Recorder"]
        if let name = known[package] { return name }
        // com.example.someapp → "someapp"
        return package.split(separator: ".").last.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? package
    }

    static func junkFolder(_ name: String, path: String) -> String? {
        name == ".thumbnails" ? "Small preview pictures Android keeps of your photos and videos. Android makes them again when needed." : nil
    }

    static func junk(_ o: MTPObject, path: String) -> PhoneItem? {
        let n = o.name.lowercased()
        if n.hasPrefix(".trashed-") {
            return PhoneItem(object: o, path: path, why: "Already in the phone's trash (Photos or Files deleted it; Android empties it after 30 days).", safe: true)
        }
        if n.hasPrefix(".pending-") {
            let old = (o.modified ?? Date()) < Date().addingTimeInterval(-86_400)
            return PhoneItem(object: o, path: path, why: "A file an app started writing and never finished.", safe: old)
        }
        if n.hasSuffix(".apk") || n.hasSuffix(".apks") || n.hasSuffix(".xapk") {
            return PhoneItem(object: o, path: path, why: "An app installer. Once the app is installed, the installer isn't needed.")
        }
        if n.hasSuffix(".tmp") || n.hasSuffix(".temp") || n == ".escheck.tmp" {
            return PhoneItem(object: o, path: path, why: "A temporary file.", safe: true)
        }
        return nil
    }

    static func describe(_ o: MTPObject, path: String) -> String {
        let p = path.lowercased()
        let kind = UTType(filenameExtension: o.ext)?.localizedDescription?.lowercased() ?? (o.ext.isEmpty ? "file" : o.ext.uppercased() + " file")
        if p.hasPrefix("dcim/camera") { return o.isVideo ? "A video you filmed with the phone's camera." : "A photo you took with the phone's camera." }
        if p.hasPrefix("pictures/screenshots") || p.hasSuffix("screenshots") { return "A screenshot." }
        if p.contains("whatsapp") { return o.isVideo ? "A video from WhatsApp." : o.isImage ? "A picture from WhatsApp." : "A WhatsApp \(kind)." }
        if p.hasPrefix("download") { return "A \(kind) you downloaded." }
        if p.hasPrefix("recordings") { return "A recording you made." }
        if p.hasPrefix("movies") { return "A video in Movies." }
        if p.hasPrefix("music") { return "Music." }
        if p.hasPrefix("documents") { return "A document." }
        return "A \(kind)."
    }
}

// MARK: The window

@MainActor
final class PhoneCleaner: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private static var open: [UInt64: PhoneCleaner] = [:]
    static var snapshotDone: ((PhoneCleaner) -> Void)?

    static func show(_ info: MTPDeviceInfo, storage: MTPStorage) {
        if let w = open[info.id] { w.window?.makeKeyAndOrderFront(nil); return }
        guard let d = PhoneView.borrow(info.id) else { return }
        let w = PhoneCleaner(info, device: d, storage: storage)
        open[info.id] = w
        w.showWindow(nil)
        w.scan()
    }

    /// bucket: an app, or a part of one (name, bytes, files, share of the phone), to click into.
    private enum Row { case group(Int, Int64, Int), item(PhoneItem), bucket(String, Int64, Int, Double) }
    private enum Tab: Int { case apps, biggest, duplicates, leftovers, ticked }
    private var tab: Tab { Tab(rawValue: tabs.selectedSegment) ?? .apps }
    /// Where By App is: [] = every app, [app] = its parts, [app, part] = the files.
    private var drill: [String] = []
    private let crumb = NSButton()
    private let preview = PhoneMediaPreview()
    private var thumbs: [UInt32: NSImage] = [:]
    private var thumbWanted: Set<UInt32> = []
    private let info: MTPDeviceInfo
    private var device: MTPDevice?
    private let storage: MTPStorage
    private var result = PhoneScan.Result()
    private var job: PhoneScan?
    private var timer: Timer?
    private var rows: [Row] = []
    private var ticked: Set<UInt32> = []
    private var busy = false

    private let tabs = NSSegmentedControl(labels: ["By App", "Biggest Files", "Duplicates", "Leftovers", "Ticked"], trackingMode: .selectOne, target: nil, action: nil)
    private let table = NSTableView()
    private let status = NSTextField(labelWithString: "")
    private let summary = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let bar = NSProgressIndicator()
    private var buttons: [NSButton] = []
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)

    /// `--snapshot-phone-demo`: the window filled with made-up phone contents, no phone involved.
    static func demo(_ items: [PhoneItem]) -> PhoneCleaner {
        let w = PhoneCleaner(MTPDeviceInfo(id: 1, entry: 1, name: "Pixel 7", owner: nil), device: nil,
                             storage: MTPStorage(id: 1, name: "Internal shared storage", capacity: 128_000_000_000, free: 565_000_000))
        var r = PhoneScan.Result()
        r.all = items
        r.files = items.count
        r.bytes = items.reduce(0) { $0 + $1.size }
        r.biggest = Array(items.sorted { $0.size > $1.size }.prefix(400))
        w.showWindow(nil)
        w.scanned(r)
        return w
    }

    func drillInto(_ names: [String]) { drill = names; reloadRows() }

    private init(_ info: MTPDeviceInfo, device: MTPDevice?, storage: MTPStorage) {
        self.info = info
        self.device = device
        self.storage = storage
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 640), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Clean Up \(info.name)"
        window.minSize = NSSize(width: 720, height: 420)
        window.setFrameAutosaveName("PhoneCleaner")
        if window.frame.origin == .zero { window.center() }
        super.init(window: window)
        window.delegate = self
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        guard let content = window?.contentView else { return }
        tabs.target = self
        tabs.action = #selector(tabChanged)
        tabs.selectedSegment = 0
        func button(_ title: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.bezelStyle = .rounded
            buttons.append(b)
            return b
        }
        crumb.bezelStyle = .inline
        crumb.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")
        crumb.imagePosition = .imageLeading
        crumb.target = self
        crumb.action = #selector(drillUp)
        crumb.isHidden = true
        let top = NSStackView(views: [tabs, crumb, NSView(), button("Tick All", #selector(tickAll)), button("Untick All", #selector(untickAll)),
                                      button("Tick Extra Copies", #selector(tickExtraCopies))])
        top.spacing = 8
        top.setHuggingPriority(.required, for: .vertical)

        for (id, title, width) in [("tick", "", 26.0), ("name", "Name", 300.0), ("size", "Size", 90.0), ("date", "Date", 150.0), ("why", "What it is", 380.0)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = width
            if id == "tick" { c.minWidth = 26; c.maxWidth = 26 }
            table.addTableColumn(c)
        }
        table.rowHeight = 34
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.style = .fullWidth
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        bar.style = .bar
        bar.isHidden = true
        bar.widthAnchor.constraint(equalToConstant: 160).isActive = true
        stopButton.target = self
        stopButton.action = #selector(stopScan)
        stopButton.bezelStyle = .rounded
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingMiddle
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        summary.font = .systemFont(ofSize: 12, weight: .medium)
        let move = button("Move Ticked to Mac…", #selector(moveTicked))
        let delete = button("Delete Ticked…", #selector(deleteTicked))
        delete.hasDestructiveAction = true
        let bottom = NSStackView(views: [spinner, status, NSView(), bar, stopButton, summary, move, delete])
        bottom.spacing = 8

        for v in [top, scroll, bottom, preview] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: preview.leadingAnchor),
            preview.topAnchor.constraint(equalTo: scroll.topAnchor), preview.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            preview.trailingAnchor.constraint(equalTo: content.trailingAnchor), preview.widthAnchor.constraint(equalToConstant: 300),
            bottom.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 10),
            bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
    }

    // MARK: Scanning

    private func scan() {
        guard let d = device else { return }
        let job = PhoneScan()
        self.job = job
        busy = true
        spinner.startAnimation(nil)
        stopButton.isHidden = false
        updateButtons()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, let job = self.job { self.status.stringValue = job.progress } }
        }
        let storage = self.storage
        d.queue.async {
            let r = job.run(d, storage: storage)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.scanned(r) } }
        }
    }

    @objc private func stopScan() { job?.stop(); device?.cancel(); status.stringValue = "Stopping…" }

    private func scanned(_ r: PhoneScan.Result) {
        timer?.invalidate()
        job = nil
        busy = false
        spinner.stopAnimation(nil)
        stopButton.isHidden = true
        result = r
        ticked = Set(r.junk.filter(\.safe).map(\.object.handle))
        let wasted = r.duplicates.reduce(Int64(0)) { $0 + $1[0].size * Int64($1.count - 1) }
        status.stringValue = (r.stopped ? "Stopped early. " : "") + "\(r.files) files, \(Format.size(r.bytes)) on \(storage.name) · \(Format.size(Int64(storage.free))) free"
            + (wasted > 0 ? " · duplicates waste \(Format.size(wasted))" : "")
        updateTabLabels()
        reloadRows()
        Self.snapshotDone?(self)
    }

    // MARK: Lists

    private var allItems: [PhoneItem] {
        var seen = Set<UInt32>()
        return (result.all + result.junk).filter { seen.insert($0.object.handle).inserted }
    }

    private func updateTabLabels() {
        tabs.setLabel("By App", forSegment: Tab.apps.rawValue)
        tabs.setLabel("Biggest Files (\(result.biggest.count))", forSegment: Tab.biggest.rawValue)
        tabs.setLabel("Duplicates (\(result.duplicates.count))", forSegment: Tab.duplicates.rawValue)
        tabs.setLabel("Leftovers (\(result.junk.count))", forSegment: Tab.leftovers.rawValue)
        tabs.setLabel("Ticked (\(ticked.count))", forSegment: Tab.ticked.rawValue)
    }

    @objc private func tabChanged() { reloadRows() }

    // MARK: By App

    /// Files grouped by what `drill` points at: apps, then an app's parts.
    private func buckets() -> [Row] {
        let total = max(Double(result.all.reduce(Int64(0)) { $0 + $1.size }), 1)
        let level = drill.count
        var groups: [String: (Int64, Int)] = [:]
        for it in result.all {
            let (app, part) = PhoneScan.owner(it)
            if level == 1, app != drill[0] { continue }
            let key = level == 0 ? app : part
            groups[key, default: (0, 0)].0 += it.size
            groups[key, default: (0, 0)].1 += 1
        }
        return groups.sorted { $0.value.0 > $1.value.0 }.map { .bucket($0.key, $0.value.0, $0.value.1, Double($0.value.0) / total) }
    }

    private func filesInDrill() -> [PhoneItem] {
        result.all.filter { let o = PhoneScan.owner($0); return o.app == drill[0] && o.part == drill[1] }.sorted { $0.size > $1.size }
    }

    /// The files under a bucket row (for its tick box).
    private func files(under name: String) -> [PhoneItem] {
        result.all.filter { let o = PhoneScan.owner($0); return drill.isEmpty ? o.app == name : (o.app == drill[0] && o.part == name) }
    }

    @objc private func rowClicked() {
        let row = table.clickedRow
        guard row >= 0, row < rows.count, table.clickedColumn != 0 else { return updatePreview() }
        if case .bucket(let name, _, _, _) = rows[row] {
            drill.append(name)
            reloadRows()
            table.scrollRowToVisible(0)
        } else {
            updatePreview()
        }
    }

    @objc private func drillUp() {
        guard !drill.isEmpty else { return }
        drill.removeLast()
        reloadRows()
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updatePreview() }

    private func updatePreview() {
        let sel = table.selectedRowIndexes
        guard sel.count == 1, let i = sel.first, i < rows.count, case .item(let it) = rows[i], let d = device else {
            if case .apps = tab, drill.count < 2 { preview.clear("Click an app to see what it keeps on the phone.") }
            else { preview.clear(sel.count > 1 ? "\(sel.count) selected" : "Select a photo or video to see it here.") }
            return
        }
        preview.show(it.object, on: d)
    }

    private func thumbnail(for o: MTPObject, row: Int) -> NSImage? {
        if let t = thumbs[o.handle] { return t }
        guard o.isImage || o.isVideo, !busy, let d = device, thumbWanted.insert(o.handle).inserted else { return nil }
        d.queue.async {
            let image = (try? d.thumbnail(o.handle)).flatMap { NSImage(data: $0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let image else { return }
                    self.thumbs[o.handle] = image
                    if let r = self.rows.firstIndex(where: { if case .item(let it) = $0 { return it.object.handle == o.handle }; return false }) {
                        self.table.reloadData(forRowIndexes: [r], columnIndexes: [1])
                    }
                }
            }
        }
        return nil
    }
    func showTab(_ i: Int) { tabs.selectedSegment = i; reloadRows(); table.displayIfNeeded() }

    private func reloadRows() {
        crumb.isHidden = tab != .apps || drill.isEmpty
        crumb.title = drill.count == 1 ? "All apps" : drill.first ?? ""
        switch tab {
        case .apps: rows = drill.count < 2 ? buckets() : filesInDrill().map(Row.item)
        case .biggest: rows = result.biggest.map(Row.item)
        case .duplicates:
            rows = []
            for (i, g) in result.duplicates.enumerated() {
                rows.append(.group(g.count, g[0].size * Int64(g.count - 1), i))
                rows += g.map(Row.item)
            }
        case .leftovers: rows = result.junk.map(Row.item)
        case .ticked: rows = allItems.filter { ticked.contains($0.object.handle) }.map(Row.item)
        }
        updateTabLabels()
        if let w = window { w.title = "Clean Up \(info.name)" + (tab == .apps && !drill.isEmpty ? " › " + drill.joined(separator: " › ") : "") }
        updatePreview()
        table.reloadData()
        updateButtons()
    }

    private func updateButtons() {
        let chosen = allItems.filter { ticked.contains($0.object.handle) }
        let bytes = chosen.reduce(Int64(0)) { $0 + $1.size }
        summary.stringValue = chosen.isEmpty ? "" : "\(chosen.count) ticked · \(Format.size(bytes))"
        for b in buttons {
            switch b.action {
            case #selector(moveTicked), #selector(deleteTicked): b.isEnabled = !busy && !chosen.isEmpty
            case #selector(tickExtraCopies): b.isHidden = tab != .duplicates; b.isEnabled = !busy
            default: b.isEnabled = !busy
            }
        }
    }

    private var shownItems: [PhoneItem] {
        rows.flatMap { row -> [PhoneItem] in
            switch row {
            case .item(let it): return [it]
            case .bucket(let name, _, _, _): return files(under: name)
            case .group: return []
            }
        }
    }
    @objc private func tickAll() { shownItems.forEach { ticked.insert($0.object.handle) }; reloadRows() }
    @objc private func untickAll() { shownItems.forEach { ticked.remove($0.object.handle) }; reloadRows() }
    /// Every copy but the oldest of each duplicate set.
    @objc private func tickExtraCopies() { result.duplicates.forEach { $0.dropFirst().forEach { ticked.insert($0.object.handle) } }; reloadRows() }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .bucket = rows[row] { return 44 }
        return 34
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { if case .group = rows[row] { return true }; return false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if case .group(let count, let wasted, _) = rows[row] {
            let l = NSTextField(labelWithString: "\(count) identical copies · \(Format.size(wasted)) wasted")
            l.font = .boldSystemFont(ofSize: 12)
            return l
        }
        if case .bucket(let name, let bytes, let count, let share) = rows[row], let id = tableColumn?.identifier.rawValue {
            return bucketCell(id, name, bytes, count, share)
        }
        guard case .item(let it) = rows[row], let id = tableColumn?.identifier.rawValue else { return nil }
        switch id {
        case "tick":
            let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(tickClicked(_:)))
            box.state = ticked.contains(it.object.handle) ? .on : .off
            box.tag = Int(it.object.handle)
            return box
        case "name":
            let cell = NSTableCellView()
            let icon = NSImageView(image: thumbnail(for: it.object, row: row)
                ?? (it.object.isFolder ? NSWorkspace.shared.icon(for: .folder) : NSWorkspace.shared.icon(for: UTType(filenameExtension: it.object.ext) ?? .data)))
            icon.imageScaling = .scaleProportionallyUpOrDown
            let name = NSTextField(labelWithString: it.object.name)
            name.lineBreakMode = .byTruncatingMiddle
            let path = NSTextField(labelWithString: it.path.isEmpty ? storage.name : it.path)
            path.font = .systemFont(ofSize: 10.5)
            path.textColor = .secondaryLabelColor
            path.lineBreakMode = .byTruncatingHead
            let texts = NSStackView(views: [name, path])
            texts.orientation = .vertical
            texts.alignment = .leading
            texts.spacing = 0
            for v in [icon, texts] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(v) }
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 22), icon.heightAnchor.constraint(equalToConstant: 22),
                texts.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6), texts.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                texts.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            cell.toolTip = it.path + "/" + it.object.name
            return cell
        default:
            let text: String
            switch id {
            case "size": text = Format.size(it.size)
            case "date": text = it.object.modified.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? ""
            default: text = it.why
            }
            let l = NSTextField(labelWithString: text)
            l.textColor = id == "why" ? .labelColor : .secondaryLabelColor
            l.lineBreakMode = .byTruncatingTail
            l.alignment = id == "size" ? .right : .left
            l.toolTip = id == "why" ? text : nil
            let cell = NSTableCellView()
            l.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(l)
            NSLayoutConstraint.activate([l.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                                         l.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                                         l.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }
    }

    /// An app (or part of one): tick box for all its files, name and file count, size, and its share as a bar.
    private func bucketCell(_ id: String, _ name: String, _ bytes: Int64, _ count: Int, _ share: Double) -> NSView? {
        let cell = NSTableCellView()
        let view: NSView
        switch id {
        case "tick":
            let inside = files(under: name).map(\.object.handle)
            let on = inside.filter(ticked.contains).count
            let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(bucketTicked(_:)))
            box.allowsMixedState = true
            box.state = on == 0 ? .off : on == inside.count ? .on : .mixed
            box.identifier = .init(name)
            return box
        case "name":
            let icon = NSImageView(image: NSImage(systemSymbolName: drill.isEmpty ? Self.symbol(for: name) : "folder", accessibilityDescription: nil)!)
            icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
            icon.contentTintColor = .controlAccentColor
            let title = NSTextField(labelWithString: name)
            title.font = .systemFont(ofSize: 13, weight: .semibold)
            title.lineBreakMode = .byTruncatingTail
            let sub = NSTextField(labelWithString: "\(count) file\(count == 1 ? "" : "s")")
            sub.font = .systemFont(ofSize: 10.5)
            sub.textColor = .secondaryLabelColor
            let chevron = NSImageView(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Open")!)
            chevron.contentTintColor = .tertiaryLabelColor
            let texts = NSStackView(views: [title, sub])
            texts.orientation = .vertical
            texts.alignment = .leading
            texts.spacing = 0
            let row = NSStackView(views: [icon, texts, NSView(), chevron])
            row.spacing = 8
            icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
            view = row
        case "size":
            let l = NSTextField(labelWithString: Format.size(bytes))
            l.alignment = .right
            l.font = .systemFont(ofSize: 12, weight: .medium)
            view = l
        case "why":
            let level = NSLevelIndicator()
            level.levelIndicatorStyle = .continuousCapacity
            level.minValue = 0
            level.maxValue = 100
            level.doubleValue = max(share * 100, 0.5)
            level.fillColor = .controlAccentColor
            let pct = NSTextField(labelWithString: share >= 0.001 ? String(format: "%.1f%% of what's on the phone", share * 100) : "under 0.1%")
            pct.font = .systemFont(ofSize: 11)
            pct.textColor = .secondaryLabelColor
            let row = NSStackView(views: [level, pct])
            row.spacing = 8
            level.widthAnchor.constraint(equalToConstant: 120).isActive = true
            view = row
        default:
            return nil
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                                     view.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                                     view.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }

    private static func symbol(for app: String) -> String {
        let a = app.lowercased()
        if a.hasPrefix("whatsapp") { return "bubble.left.and.bubble.right" }
        switch a {
        case "telegram", "telegram x", "signal", "messenger", "viber", "messages": return "bubble.left.and.bubble.right"
        case "camera", "pixel camera": return "camera"
        case "screenshots": return "camera.viewfinder"
        case "downloads": return "arrow.down.circle"
        case "recordings", "recorder": return "waveform"
        case "music", "spotify": return "music.note"
        case "movies", "youtube", "netflix", "tiktok": return "film"
        case "documents": return "doc.text"
        default: return "app"
        }
    }

    @objc private func bucketTicked(_ box: NSButton) {
        guard let name = box.identifier?.rawValue else { return }
        let inside = files(under: name).map(\.object.handle)
        if box.state == .off { inside.forEach { ticked.remove($0) } } else { box.state = .on; inside.forEach { ticked.insert($0) } }
        updateTabLabels()
        updateButtons()
    }

    @objc private func tickClicked(_ box: NSButton) {
        let handle = UInt32(box.tag)
        if box.state == .on { ticked.insert(handle) } else { ticked.remove(handle) }
        updateTabLabels()
        updateButtons()
    }

    override func keyDown(with event: NSEvent) {
        // Space ticks or unticks the selected rows.
        guard event.charactersIgnoringModifiers == " " else { return super.keyDown(with: event) }
        let chosen = table.selectedRowIndexes.compactMap { i -> UInt32? in if case .item(let it) = rows[i] { return it.object.handle }; return nil }
        let on = !chosen.allSatisfy(ticked.contains)
        chosen.forEach { if on { ticked.insert($0) } else { ticked.remove($0) } }
        reloadRows()
    }

    // MARK: Acting

    @objc private func deleteTicked() {
        let chosen = allItems.filter { ticked.contains($0.object.handle) }
        guard !chosen.isEmpty, let window else { return }
        let bytes = chosen.reduce(Int64(0)) { $0 + $1.size }
        let alert = NSAlert()
        alert.messageText = "Delete \(chosen.count) item\(chosen.count == 1 ? "" : "s") (\(Format.size(bytes))) from \(info.name)?"
        var text = "A phone has no Trash: these can't be brought back. To keep them, use Move Ticked to Mac instead."
        let allCopies = result.duplicates.filter { g in g.allSatisfy { ticked.contains($0.object.handle) } }
        if !allCopies.isEmpty { text += "\n\nCareful: for \(allCopies.count) duplicate set\(allCopies.count == 1 ? "" : "s"), every copy is ticked, so none would be left." }
        alert.informativeText = text
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { if response == .alertFirstButtonReturn { self.remove(chosen, copyingTo: nil) } }
        }
    }

    @objc private func moveTicked() {
        let chosen = allItems.filter { ticked.contains($0.object.handle) }
        guard !chosen.isEmpty, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Move Here"
        panel.message = "Each item is copied here, checked, and only then deleted from \(info.name)."
        panel.directoryURL = Settings.shared.phoneDestination ?? Home.url.appendingPathComponent("Downloads")
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let folder = panel.url else { return }
                Settings.shared.phoneDestination = folder
                self.remove(chosen, copyingTo: folder)
            }
        }
    }

    /// Deletes the items from the phone; with a folder, copies each one there first and deletes only once it arrived whole.
    private func remove(_ chosen: [PhoneItem], copyingTo folder: URL?) {
        guard let d = device else { return }
        busy = true
        updateButtons()
        bar.isHidden = false
        bar.isIndeterminate = false
        bar.doubleValue = 0
        let total = Double(max(chosen.reduce(Int64(0)) { $0 + $1.size }, 1))
        bar.maxValue = total
        var lastShown = Date.distantPast
        d.queue.async {
            var gone: Set<UInt32> = [], failures: [String] = []
            var done: Int64 = 0
            for it in chosen {
                if d.isCancelledNow { break }
                do {
                    if let folder {
                        let base = done
                        if it.object.isFolder {
                            try Self.copyFolder(it.object, d, into: folder)
                        } else {
                            let target = FileOps.freeName(for: it.object.name, in: folder, copySuffix: false)
                            try d.download(it.object, to: target) { n in
                                guard Date().timeIntervalSince(lastShown) > 0.1 else { return }
                                lastShown = Date()
                                DispatchQueue.main.async { MainActor.assumeIsolated { self.bar.doubleValue = Double(base + Int64(n)); self.status.stringValue = "Moving \(it.object.name)…" } }
                            }
                            let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
                            guard size == it.size else { throw MTPError(message: "\(it.object.name) arrived incomplete, so it stays on the phone.") }
                            if let m = it.object.modified { try? FileManager.default.setAttributes([.modificationDate: m], ofItemAtPath: target.path) }
                        }
                    }
                    try d.delete(it.object.handle)
                    gone.insert(it.object.handle)
                } catch {
                    failures.append("\(it.object.name): \(error.localizedDescription)")
                }
                done += it.size
                DispatchQueue.main.async { MainActor.assumeIsolated { self.bar.doubleValue = Double(done) } }
            }
            d.resetCancel()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.removed(gone, failures: failures, movedTo: folder) }
            }
        }
    }

    private nonisolated static func copyFolder(_ o: MTPObject, _ d: MTPDevice, into folder: URL) throws {
        let dir = FileOps.freeName(for: o.name, in: folder, copySuffix: false)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for child in try d.list(storage: o.storage, parent: o.handle) {
            if child.isFolder { try copyFolder(child, d, into: dir); continue }
            let target = dir.appendingPathComponent(child.name)
            try d.download(child, to: target) { _ in }
            let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init) ?? 0
            guard size == child.size else { throw MTPError(message: "\(child.name) arrived incomplete, so the folder stays on the phone.") }
        }
    }

    private func removed(_ gone: Set<UInt32>, failures: [String], movedTo folder: URL?) {
        busy = false
        bar.isHidden = true
        let freed = allItems.filter { gone.contains($0.object.handle) }.reduce(Int64(0)) { $0 + $1.size }
        result.biggest.removeAll { gone.contains($0.object.handle) }
        result.all.removeAll { gone.contains($0.object.handle) }
        result.junk.removeAll { gone.contains($0.object.handle) }
        result.duplicates = result.duplicates.map { $0.filter { !gone.contains($0.object.handle) } }.filter { $0.count > 1 }
        ticked.subtract(gone)
        updateTabLabels()
        reloadRows()
        status.stringValue = "\(folder == nil ? "Deleted" : "Moved") \(gone.count) item\(gone.count == 1 ? "" : "s") · \(Format.size(freed)) freed on \(info.name)"
            + (folder.map { " · now in \($0.lastPathComponent)" } ?? "")
        if !failures.isEmpty, let window {
            let alert = NSAlert()
            alert.messageText = "\(failures.count) item\(failures.count == 1 ? "" : "s") stayed on the phone"
            alert.informativeText = failures.prefix(8).joined(separator: "\n")
            alert.beginSheetModal(for: window)
        }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        job?.stop()
        if let d = device { if busy { d.cancel() }; PhoneView.giveBack(info.id, d) }
        device = nil
        Self.open[info.id] = nil
    }
}
