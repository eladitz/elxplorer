// Sort a folder one file at a time, like a dating app: swipe right (or →) to keep a file,
// left (or ←) to send it to the Trash. Pictures, video, PDFs and documents are shown;
// everything else gets a plain explanation of what the file is for, so you can decide.

import AppKit
import AVKit
import PDFKit
import Quartz
import SceneKit
import UniformTypeIdentifiers

// MARK: - What a file is for

struct Insight {
    enum Tone { case bin, keep, careful }
    var what: String
    var hint: (text: String, tone: Tone)?
    var facts: [String]
}

enum FileInsight {
    /// Plain-language descriptions by file extension.
    private static let table: [String: String] = {
        var t: [String: String] = [:]
        func add(_ exts: String, _ text: String) { for e in exts.split(separator: " ") { t[String(e)] = text } }
        add("dmg", "A disk image: the way most Mac apps are downloaded. Once the app is copied to Applications, this is only the installer.")
        add("pkg mpkg", "An installer package. Once the software is installed, the package isn't needed any more.")
        add("iso img toast", "A disk image: a copy of a whole disc or drive (often an operating system or game installer).")
        add("app", "An application.")
        add("exe msi bat com", "A Windows program. It can't run on a Mac.")
        add("apk xapk", "An Android app installer. It can't run on a Mac.")
        add("ipa", "An iPhone or iPad app file.")
        add("torrent", "A BitTorrent file: a tiny pointer used to start a download. Once the download is done it's no longer needed.")
        add("crdownload part partial download opdownload", "An unfinished download. The browser never completed it, so it can't be opened.")
        add("tmp temp", "A temporary file an app made while working. Usually left behind by accident.")
        add("bak old orig", "A backup copy an app or person made before changing the original.")
        add("log", "A log: notes an app writes about what it did, used for troubleshooting.")
        add("ics", "A calendar invitation or event. Opening it adds the event to Calendar.")
        add("vcf", "A contact card. Opening it adds the person to Contacts.")
        add("eml msg emlx", "A saved email message.")
        add("json", "Structured data (JSON): settings or data exported from an app or website.")
        add("xml", "Structured data (XML), usually used by an app for settings or exchange.")
        add("yaml yml toml ini cfg conf", "A settings file for a program or tool.")
        add("plist", "A macOS settings file (property list) belonging to an app.")
        add("env", "A settings file for a program that often holds passwords or API keys.")
        add("csv tsv", "A table of data as plain text, often exported from a spreadsheet, bank or website.")
        add("xls xlsx numbers ods", "A spreadsheet.")
        add("doc docx pages odt rtf", "A text document.")
        add("ppt pptx key odp", "A presentation (slides).")
        add("txt", "A plain text note.")
        add("md markdown", "A Markdown text document (notes or documentation).")
        add("pdf", "A PDF document.")
        add("epub mobi azw azw3", "An e-book.")
        add("srt vtt ass sub", "Subtitles for a video.")
        add("py", "Code: a Python program.")
        add("js mjs cjs ts tsx jsx", "Code: a JavaScript/TypeScript file.")
        add("swift", "Code: a Swift source file.")
        add("c h cpp hpp cc m mm", "Code: a C/C++/Objective-C source file.")
        add("java kt", "Code: a Java/Kotlin source file.")
        add("rb php go rs lua pl r", "Code: a program's source file.")
        add("sh zsh bash command", "A shell script: a list of Terminal commands that runs when opened.")
        add("html htm", "A web page saved to disk.")
        add("css scss", "Styling for a web page.")
        add("ipynb", "A Jupyter notebook: code and results, used for data analysis.")
        add("sql", "Database commands or a database export.")
        add("sqlite sqlite3 db", "A database file belonging to an app.")
        add("psd", "A Photoshop document with layers.")
        add("ai eps", "An Illustrator / vector drawing.")
        add("sketch fig xd afdesign afphoto", "A design file for a design app.")
        add("blend", "A Blender 3D scene.")
        add("stl 3mf obj step stp fbx usdz", "A 3D model (for 3D printing, CAD or 3D apps).")
        add("gcode bgcode", "3D printer instructions, sliced for one specific printer. It can be made again from the 3D model.")
        add("ttf otf woff woff2", "A font. Double-clicking it installs it.")
        add("key pem p12 pfx cer crt der gpg asc ppk", "A security key or certificate. It may be what lets you log in or sign things.")
        add("ovpn mobileconfig", "A VPN or device configuration profile.")
        add("lnk", "A Windows shortcut. It does nothing on a Mac.")
        add("webloc url", "A saved web link.")
        add("dylib so a framework", "A code library used by a program.")
        add("kml kmz gpx", "Map data: places or a recorded route.")
        add("license", "Licence text that came with software.")
        return t
    }()

    static func describe(_ item: FileItem, others: [FileItem]) -> Insight {
        let url = item.url
        let ext = url.pathExtension.lowercased()
        let type = item.typeID.flatMap(UTType.init)
        var what = table[ext] ?? generic(item, type)
        var hint: (String, Insight.Tone)?
        var facts: [String] = []

        let md = MDItemCreateWithURL(nil, url as CFURL)
        func value(_ key: CFString) -> Any? { md.flatMap { MDItemCopyAttribute($0, key) } }

        // The strongest signals first: they decide the hint.
        if item.size == 0 { hint = ("Empty file (0 bytes). Nothing is lost by trashing it.", .bin) }
        if ["crdownload", "part", "partial", "download", "opdownload"].contains(ext) { hint = ("Unfinished download. It can't be opened.", .bin) }
        if ["exe", "msi", "bat", "lnk", "apk", "xapk"].contains(ext), hint == nil { hint = ("Won't run on a Mac.", .bin) }
        if ["key", "pem", "p12", "pfx", "gpg", "asc", "ppk", "env", "ovpn", "mobileconfig"].contains(ext) {
            hint = ("Careful: this may be a key or password. Keep it unless you're sure.", .careful)
        }
        if ["dmg", "pkg", "mpkg"].contains(ext), let app = installedApp(matching: item.name) {
            hint = ("“\(app)” is already in Applications, so this installer isn't needed.", .bin)
        }
        if Archive.extensions.contains(ext) || ext == "tgz" {
            let stem = url.deletingPathExtension().deletingPathExtension().lastPathComponent
            if let contents = try? Archive.list(url) {
                what = "A compressed archive holding \(contents.files) file\(contents.files == 1 ? "" : "s")" + (contents.folders > 0 ? " in \(contents.folders) folder\(contents.folders == 1 ? "" : "s")." : ".")
            }
            var isDir: ObjCBool = false
            let sibling = url.deletingLastPathComponent().appendingPathComponent(stem)
            if FileManager.default.fileExists(atPath: sibling.path, isDirectory: &isDir), isDir.boolValue {
                hint = ("Already unpacked into the folder “\(stem)” next to it.", .bin)
            }
        }
        if ext == "webloc" || ext == "url", let link = savedLink(url) { what = "A saved web link to \(link)" }
        if let dup = duplicate(of: item, among: others) { hint = dup }

        // Facts.
        facts.append(item.kind)
        if let size = item.size { facts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        let relative = RelativeDateTimeFormatter()
        relative.unitsStyle = .full
        if let added = value(kMDItemDateAdded) as? Date ?? item.created { facts.append("Added \(relative.localizedString(for: added, relativeTo: Date()))") }
        if let used = value(kMDItemLastUsedDate) as? Date {
            facts.append("Last opened \(relative.localizedString(for: used, relativeTo: Date()))")
        } else {
            facts.append("Never opened on this Mac")
        }
        if let from = (value(kMDItemWhereFroms) as? [String])?.compactMap({ URL(string: $0)?.host }).first(where: { !$0.isEmpty }) {
            facts.append("Downloaded from \(from)")
        }
        if let app = NSWorkspace.shared.urlForApplication(toOpen: url) {
            facts.append("Opens with \(FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: ""))")
        } else if !item.isFolder {
            facts.append("No app on this Mac opens it")
        }
        facts += Details.facts(url).filter { $0.0 != "Title" }.prefix(3).map { "\($0.0): \($0.1)" }
        if item.name.hasPrefix("Screenshot") || item.name.hasPrefix("Screen Shot") { what = "A screenshot." }
        if item.name.hasPrefix("Screen Recording") { what = "A screen recording." }
        return Insight(what: what, hint: hint, facts: facts)
    }

    private static func generic(_ item: FileItem, _ type: UTType?) -> String {
        guard let type else { return "\(item.kind)." }
        if type.conforms(to: .image) { return "A picture." }
        if type.conforms(to: .movie) { return "A video." }
        if type.conforms(to: .audio) { return "Audio (music, a recording or a sound)." }
        if type.conforms(to: .sourceCode) { return "Code: a program's source file." }
        if type.conforms(to: .text) { return "A text file." }
        if type.conforms(to: .archive) { return "A compressed archive." }
        if type.conforms(to: .executable) { return "A program that runs from Terminal." }
        return "A file of type “\(item.kind)”."
    }

    /// An app in /Applications whose name starts like the installer's ("Zoom.pkg", "Firefox 132.0.dmg").
    private static func installedApp(matching name: String) -> String? {
        let stem = name.lowercased().prefix { $0.isLetter }
        guard stem.count >= 3 else { return nil }
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? []
        return apps.first { $0.hasSuffix(".app") && $0.lowercased().replacingOccurrences(of: " ", with: "").hasPrefix(stem) }
            .map { String($0.dropLast(4)) }
    }

    private static func savedLink(_ url: URL) -> String? {
        if url.pathExtension.lowercased() == "webloc",
           let plist = NSDictionary(contentsOf: url), let link = plist["URL"] as? String { return link }
        if let text = try? String(contentsOf: url, encoding: .utf8),
           let line = text.split(separator: "\n").first(where: { $0.hasPrefix("URL=") }) { return String(line.dropFirst(4)) }
        return nil
    }

    /// "photo copy.jpg", "photo (1).jpg", "photo 2.jpg" next to an identical "photo.jpg"; or any other file with the same bytes.
    private static func duplicate(of item: FileItem, among others: [FileItem]) -> (String, Insight.Tone)? {
        guard let size = item.size, size > 0 else { return nil }
        let fm = FileManager.default
        let candidates = others.filter { $0.url != item.url && $0.size == size && fm.fileExists(atPath: $0.url.path) }
        guard !candidates.isEmpty else { return nil }
        let stem = item.url.deletingPathExtension().lastPathComponent
        let original = stem.replacingOccurrences(of: #"( copy( \d+)?| \(\d+\)| \d+)$"#, with: "", options: .regularExpression)
        func same(_ other: FileItem) -> Bool { size > 400_000_000 || fm.contentsEqual(atPath: item.url.path, andPath: other.url.path) }
        if original != stem, let match = candidates.first(where: { $0.url.deletingPathExtension().lastPathComponent == original }), same(match) {
            return ("Looks like a copy of “\(match.name)”, which is still here.", .bin)
        }
        if size >= 4096, let match = candidates.first(where: same) {
            return ("Identical to “\(match.name)” in this folder.", .bin)
        }
        return nil
    }
}

// MARK: - The window

@MainActor
final class SwipeSorter: NSWindowController, NSWindowDelegate {
    private static var windows: [SwipeSorter] = []

    static func start(folder: URL, files: [FileItem], changed: @escaping () -> Void) {
        if let existing = windows.first(where: { $0.folder == folder }) {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let sorter = SwipeSorter(folder: folder, files: files, changed: changed)
        windows.append(sorter)
        sorter.window?.center()
        sorter.showWindow(nil)
        sorter.show()
    }

    /// Development aid: scroll the current card, as a mouse wheel and as a trackpad would.
    static func debugScroll() {
        guard let s = windows.last, let card = s.card else { return }
        let centre = card.convert(NSPoint(x: card.bounds.midX, y: card.bounds.midY), to: nil)
        for phase in [CGScrollPhase(rawValue: 0), .began, .changed, .ended] {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -40, wheel2: 0, wheel3: 0) else { continue }
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
            cg.location = CGPoint(x: centre.x, y: centre.y)
            if let event = NSEvent(cgEvent: cg) { card.scrollWheel(with: event) }
        }
        print("scrolled without looping")
    }

    /// Development aid: keep the first n cards without animating.
    static func debugKeep(_ n: Int) {
        guard let s = windows.last else { return }
        for _ in 0..<min(n, s.files.count) { s.choices.append(.kept) }
        s.show()
    }

    /// Development aid: trash the current card, then undo it a second later.
    static func debugTrashAndUndo() {
        guard let s = windows.last else { return }
        s.decide(keep: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { MainActor.assumeIsolated { print("before undo:", s.counter.stringValue); s.undo(nil); print("after undo:", s.counter.stringValue) } }
    }

    /// Development aid: move the current card's file to `folder`, then undo it.
    static func debugMoveAndUndo(_ folder: URL) {
        guard let s = windows.last else { return }
        s.move(s.files[s.index], to: folder)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { MainActor.assumeIsolated { print("after move:", s.counter.stringValue); s.undo(nil); print("after undo:", s.counter.stringValue) } }
    }

    private enum Choice { case kept, binned(URL?), moved(URL?) }

    private let folder: URL
    private let files: [FileItem]
    private let changed: () -> Void
    private var choices: [Choice] = []
    private var index: Int { choices.count }
    private var binnedBytes: Int64 = 0

    private let deck = DeckView()
    private var card: SwipeCard?
    private var peek: NSView?
    private let heading = NSTextField(labelWithString: "")
    private let counter = NSTextField(labelWithString: "")
    private let binButton = SwipeSorter.round("xmark", .systemRed, "Send to Trash  (←)")
    private let undoButton = SwipeSorter.round("arrow.uturn.backward", .systemYellow, "Undo  (⌘Z)")
    private let keepButton = SwipeSorter.round("heart.fill", .systemGreen, "Keep  (→)")
    private let openButton = SwipeSorter.round("arrow.up.forward.app", .systemBlue, "Open  (Return)")
    private let moveButton = SwipeSorter.round("folder", .systemPurple, "Move to a folder…  (M)")
    private let finished = NSStackView()
    private var flying = false

    private init(folder: URL, files: [FileItem], changed: @escaping () -> Void) {
        self.folder = folder
        self.files = files
        self.changed = changed
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 820),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.title = "Sort “\(FileManager.default.displayName(atPath: folder.path))”"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(white: 0.08, alpha: 1)
        window.minSize = NSSize(width: 460, height: 560)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func round(_ symbol: String, _ color: NSColor, _ tip: String) -> NSButton {
        let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .bold)
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!.withSymbolConfiguration(config)!, target: nil, action: nil)
        b.isBordered = false
        b.contentTintColor = color
        b.toolTip = tip
        b.wantsLayer = true
        b.layer?.cornerRadius = 30
        b.layer?.backgroundColor = NSColor(white: 1, alpha: 0.08).cgColor
        b.layer?.borderColor = color.withAlphaComponent(0.5).cgColor
        b.layer?.borderWidth = 1.5
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 60).isActive = true
        b.heightAnchor.constraint(equalToConstant: 60).isActive = true
        return b
    }

    private func build() {
        guard let content = window?.contentView else { return }
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        heading.textColor = .white
        heading.lineBreakMode = .byTruncatingMiddle
        counter.font = .systemFont(ofSize: 12)
        counter.textColor = .secondaryLabelColor
        let top = NSStackView(views: [heading, counter])
        top.orientation = .vertical
        top.spacing = 2

        binButton.target = self; binButton.action = #selector(binTapped)
        undoButton.target = self; undoButton.action = #selector(undo(_:))
        keepButton.target = self; keepButton.action = #selector(keepTapped)
        openButton.target = self; openButton.action = #selector(openTapped)
        moveButton.target = self; moveButton.action = #selector(moveTapped)
        let buttons = NSStackView(views: [binButton, undoButton, moveButton, openButton, keepButton])
        buttons.spacing = 22

        let help = NSTextField(labelWithString: "Swipe the card · ← Trash · → Keep · ⌘Z Undo · M or drag the file chip to a folder to move it")
        help.font = .systemFont(ofSize: 11)
        help.textColor = .tertiaryLabelColor

        deck.onKey = { [weak self] in self?.key($0) ?? false }
        deck.onUndo = { [weak self] in self?.undo(nil) }
        deck.onLayout = { [weak self] in self?.place(animated: false) }

        finished.orientation = .vertical
        finished.spacing = 14
        finished.isHidden = true

        for v in [top, deck, buttons, help, finished] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 34),
            top.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            top.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -40),
            deck.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
            deck.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            deck.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            deck.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -14),
            buttons.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            buttons.bottomAnchor.constraint(equalTo: help.topAnchor, constant: -10),
            help.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            help.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            finished.centerXAnchor.constraint(equalTo: deck.centerXAnchor),
            finished.centerYAnchor.constraint(equalTo: deck.centerYAnchor),
            finished.widthAnchor.constraint(lessThanOrEqualTo: deck.widthAnchor, constant: -60),
        ])
    }

    // MARK: Showing cards

    private func show() {
        card?.removeFromSuperview()
        peek?.removeFromSuperview()
        card = nil
        peek = nil
        updateCounter()
        guard index < files.count else { return showFinished() }
        finished.isHidden = true
        setButtons(enabled: true)
        if index + 1 < files.count {
            let p = PeekCard(files[index + 1])
            deck.addSubview(p)
            peek = p
        }
        let item = files[index]
        let others = files
        let c = SwipeCard(item)
        c.onMove = { [weak self] dx, dy in self?.drag(dx, dy) }
        c.onRelease = { [weak self] dx in self?.release(dx) }
        c.onOpen = { [weak self] in self?.openTapped() }
        c.onDraggedOut = { [weak self] in self?.watchForMove(of: item) }
        deck.addSubview(c)
        card = c
        place(animated: false)
        c.appear()
        window?.makeFirstResponder(deck)
        DispatchQueue.global(qos: .userInitiated).async {
            let insight = FileInsight.describe(item, others: others)
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak c] in c?.show(insight) } }
        }
    }

    private var cardFrame: NSRect {
        let b = deck.bounds.insetBy(dx: 24, dy: 6)
        let width = min(b.width, 620)
        return NSRect(x: b.midX - width / 2, y: b.minY + 8, width: width, height: b.height - 8)
    }

    private func place(animated: Bool) {
        guard !flying else { return }
        let frame = cardFrame
        peek?.frame = frame.insetBy(dx: 14, dy: 0).offsetBy(dx: 0, dy: -8)
        guard let card else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                card.animator().frame = frame
                card.animator().frameCenterRotation = 0
            }
        } else {
            card.frame = frame
            card.frameCenterRotation = 0
        }
        card.stamp(0)
    }

    private func drag(_ dx: CGFloat, _ dy: CGFloat) {
        guard let card, !flying else { return }
        card.frameCenterRotation = 0
        card.frame = cardFrame.offsetBy(dx: dx, dy: dy * 0.35)
        card.frameCenterRotation = max(-14, min(14, -dx / 22))
        card.stamp(dx / 130)
    }

    private func release(_ dx: CGFloat) {
        if dx > 130 { decide(keep: true) } else if dx < -130 { decide(keep: false) } else { place(animated: true) }
    }

    private func updateCounter() {
        let kept = choices.filter { if case .kept = $0 { return true }; return false }.count
        let moved = choices.filter { if case .moved = $0 { return true }; return false }.count
        let binned = choices.count - kept - moved
        heading.stringValue = index < files.count ? files[index].name : "Done"
        var parts = ["\(min(index + 1, files.count)) of \(files.count)", "Kept \(kept)", "Trashed \(binned)"]
        if moved > 0 { parts.insert("Moved \(moved)", at: 2) }
        if binnedBytes > 0 { parts.append(ByteCountFormatter.string(fromByteCount: binnedBytes, countStyle: .file) + " freed") }
        counter.stringValue = parts.joined(separator: "  ·  ")
        undoButton.isEnabled = !choices.isEmpty
        undoButton.alphaValue = choices.isEmpty ? 0.35 : 1
    }

    private func setButtons(enabled: Bool) {
        for b in [binButton, keepButton, openButton, moveButton] { b.isEnabled = enabled; b.alphaValue = enabled ? 1 : 0.35 }
    }

    private func showFinished() {
        setButtons(enabled: false)
        finished.subviews.forEach { $0.removeFromSuperview() }
        let kept = choices.filter { if case .kept = $0 { return true }; return false }.count
        let moved = choices.filter { if case .moved = $0 { return true }; return false }.count
        let title = NSTextField(labelWithString: files.isEmpty ? "Nothing to sort" : "All sorted")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.textColor = .white
        var text = "Kept \(kept) · Moved \(moved) · Sent \(choices.count - kept - moved) to the Trash"
        if binnedBytes > 0 { text += " (\(ByteCountFormatter.string(fromByteCount: binnedBytes, countStyle: .file)))" }
        let detail = NSTextField(wrappingLabelWithString: text + ".\nNothing is gone for good until you empty the Trash. ⌘Z brings files back.")
        detail.alignment = .center
        detail.textColor = .secondaryLabelColor
        let close = NSButton(title: "Close", target: self, action: #selector(closeTapped))
        close.bezelStyle = .rounded
        close.keyEquivalent = "\r"
        for v in [title, detail, close] { finished.addArrangedSubview(v) }
        finished.isHidden = false
    }

    // MARK: Deciding

    @objc private func binTapped() { decide(keep: false) }
    @objc private func keepTapped() { decide(keep: true) }
    @objc private func closeTapped() { window?.performClose(nil) }

    /// Pick a folder and move the file there.
    @objc private func moveTapped() {
        guard index < files.count, !flying, let window else { return }
        let item = files[index]
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Move Here"
        panel.message = "Move “\(item.name)” to…"
        panel.directoryURL = Self.lastMoveFolder ?? folder.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let destination = panel.url else { return }
                Self.lastMoveFolder = destination
                self.move(item, to: destination)
            }
        }
    }

    private static var lastMoveFolder: URL?

    private func move(_ item: FileItem, to destination: URL) {
        guard destination.canonicalPath != folder.canonicalPath else { return }
        let target = Self.free(destination.appendingPathComponent(item.name))
        setButtons(enabled: false)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try FileManager.default.moveItem(at: item.url, to: target) }   // across disks this copies, so off the main thread
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.setButtons(enabled: true)
                    switch result {
                    case .success:
                        self.changed()
                        guard self.index < self.files.count, self.files[self.index].url == item.url else { return }
                        self.choices.append(.moved(target))
                        self.flyAway(up: true)
                    case .failure(let error):
                        let alert = NSAlert()
                        alert.messageText = "Couldn't move “\(item.name)”."
                        alert.informativeText = error.localizedDescription
                        if let w = self.window { alert.beginSheetModal(for: w) }
                    }
                }
            }
        }
    }

    /// The file was dragged out and dropped somewhere. If it's gone from here a moment later, it was moved
    /// (a copy leaves it in place, and the card stays).
    private func watchForMove(of item: FileItem) {
        var tries = 0
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                tries += 1
                guard let self, self.index < self.files.count, self.files[self.index].url == item.url, tries < 240 else { return timer.invalidate() }
                guard !FileManager.default.fileExists(atPath: item.url.path) else { return }
                timer.invalidate()
                self.changed()
                self.choices.append(.moved(nil))
                self.flyAway(up: true)
            }
        }
    }

    /// A free name like the one asked for: "a.jpg", else "a 2.jpg", "a 3.jpg"…
    private static func free(_ url: URL) -> URL {
        var target = url
        var n = 2
        let ext = url.pathExtension, stem = url.deletingPathExtension().lastPathComponent
        while FileManager.default.fileExists(atPath: target.path) {
            target = url.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            n += 1
        }
        return target
    }

    @objc private func openTapped() {
        guard index < files.count else { return }
        NSWorkspace.shared.open(files[index].url)
    }

    private func decide(keep: Bool) {
        guard index < files.count, let card, !flying else { return }
        let item = files[index]
        if keep {
            choices.append(.kept)
        } else {
            let slot = choices.count
            choices.append(.binned(nil))
            NSWorkspace.shared.recycle([item.url]) { [weak self] moved, error in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let error {
                        // Not trashed after all: count it as kept, and say why.
                        if slot < self.choices.count { self.choices[slot] = .kept }
                        self.updateCounter()
                        let alert = NSAlert()
                        alert.messageText = "Couldn't move “\(item.name)” to the Trash."
                        alert.informativeText = error.localizedDescription
                        if let w = self.window { alert.beginSheetModal(for: w) } else { alert.runModal() }
                        return
                    }
                    if slot < self.choices.count { self.choices[slot] = .binned(moved[item.url]) }
                    self.binnedBytes += item.size ?? 0
                    self.updateCounter()
                    self.changed()
                }
            }
        }
        flyAway(keep: keep)
    }

    /// The top card leaves: right for kept, left for trashed, up for moved to another folder.
    private func flyAway(keep: Bool = true, up: Bool = false) {
        guard let card else { return show() }
        card.stop()
        flying = true
        let out = up ? cardFrame.offsetBy(dx: 0, dy: deck.bounds.height + 200)
                     : cardFrame.offsetBy(dx: (keep ? 1 : -1) * (deck.bounds.width + 200), dy: -60)
        card.stamp(up ? 0 : keep ? 1 : -1)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            card.animator().frame = out
            card.animator().frameCenterRotation = up ? 0 : keep ? -18 : 18
            card.animator().alphaValue = 0.2
        }, completionHandler: {
            MainActor.assumeIsolated {
                self.flying = false
                self.show()
            }
        })
    }

    @objc func undo(_ sender: Any?) {
        guard let last = choices.last, !flying else { return }
        if case .moved(let moved) = last {
            let item = files[index - 1]
            guard let moved else {
                let alert = NSAlert()
                alert.messageText = "“\(item.name)” was dragged to another folder."
                alert.informativeText = "Sort Files doesn't know which folder it landed in, so bring it back from there."
                if let w = window { alert.beginSheetModal(for: w) }
                return
            }
            do { try FileManager.default.moveItem(at: moved, to: Self.free(item.url)) } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn't bring “\(item.name)” back."
                alert.informativeText = error.localizedDescription
                if let w = window { alert.beginSheetModal(for: w) }
                return
            }
            changed()
        }
        if case .binned(let trashed) = last {
            guard let trashed else { return NSSound.beep() }   // still on its way to the Trash
            let item = files[index - 1]
            var target = item.url
            var n = 2
            while FileManager.default.fileExists(atPath: target.path) {
                let ext = item.url.pathExtension
                let stem = item.url.deletingPathExtension().lastPathComponent
                target = item.url.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
                n += 1
            }
            do { try FileManager.default.moveItem(at: trashed, to: target) } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn't bring “\(item.name)” back from the Trash."
                alert.informativeText = error.localizedDescription
                if let w = window { alert.beginSheetModal(for: w) }
                return
            }
            binnedBytes -= item.size ?? 0
            changed()
        }
        choices.removeLast()
        show()
    }

    private func key(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 123: decide(keep: false)                  // ←
        case 124: decide(keep: true)                   // →
        case 51: undo(nil)                             // delete: undo, like going back
        case 49: card?.togglePlay()                    // space
        case 46: moveTapped()                          // M
        case 36, 76: index < files.count ? openTapped() : closeTapped()   // return
        case 53: closeTapped()                         // escape
        default: return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        card?.stop()
        Self.windows.removeAll { $0 === self }
    }
}

/// The area the cards sit in. It takes the keys (the cards themselves never take focus).
final class DeckView: NSView {
    var onKey: ((NSEvent) -> Bool)?
    var onUndo: (() -> Void)?
    var onLayout: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }
    override func keyDown(with event: NSEvent) { if onKey?(event) != true { super.keyDown(with: event) } }
    @objc func undo(_ sender: Any?) { onUndo?() }
    override func layout() {
        super.layout()
        onLayout?()
    }
}

/// The next file, peeking out under the top card.
final class PeekCard: NSView {
    init(_ item: FileItem) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.backgroundColor = NSColor(white: 0.15, alpha: 1).cgColor
        layer?.borderColor = NSColor(white: 1, alpha: 0.06).cgColor
        layer?.borderWidth = 1
        let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: item.url.path))
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.alphaValue = 0.25
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 96), icon.heightAnchor.constraint(equalToConstant: 96),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - A card

@MainActor
final class SwipeCard: NSView {
    var onMove: ((CGFloat, CGFloat) -> Void)?
    var onRelease: ((CGFloat) -> Void)?
    var onOpen: (() -> Void)?
    var onDraggedOut: (() -> Void)?

    private let item: FileItem
    private let chip = NSStackView()
    private let media = NSView()
    private let name = NSTextField(labelWithString: "")
    private let what = NSTextField(wrappingLabelWithString: "")
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let hintBox = NSView()
    private let facts = NSTextField(wrappingLabelWithString: "Looking…")
    private let keepStamp = SwipeCard.stamp("KEEP", .systemGreen, -14)
    private let binStamp = SwipeCard.stamp("TRASH", .systemRed, 14)
    private var player: AVPlayer?
    private var looper: Any?
    private var scrollTarget: NSView?    // vertical scrolling goes on to this (PDF, documents, text)
    private var isMediaCard = false

    private enum Kind { case image, video, audio, pdf, document, text, model, other }

    init(_ item: FileItem) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(white: 0.13, alpha: 1).cgColor
        layer?.borderColor = NSColor(white: 1, alpha: 0.1).cgColor
        layer?.borderWidth = 1
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func stamp(_ text: String, _ color: NSColor, _ angle: CGFloat) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 38, weight: .heavy)
        l.textColor = color
        l.wantsLayer = true
        l.layer?.borderColor = color.cgColor
        l.layer?.borderWidth = 4
        l.layer?.cornerRadius = 8
        l.alignment = .center
        l.alphaValue = 0
        l.frameCenterRotation = angle
        l.translatesAutoresizingMaskIntoConstraints = false
        l.widthAnchor.constraint(equalToConstant: text.count > 4 ? 170 : 130).isActive = true
        return l
    }

    private func kind() -> Kind {
        let ext = item.url.pathExtension.lowercased()
        if FileItem.modelExtensions.contains(ext) { return .model }
        guard let type = item.typeID.flatMap(UTType.init) ?? UTType(filenameExtension: ext) else { return .other }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .audiovisualContent) && !type.conforms(to: .audio) { return .video }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .pdf) { return .pdf }
        let documents = ["doc", "docx", "pages", "rtf", "rtfd", "odt", "xls", "xlsx", "numbers", "ppt", "pptx", "key", "html", "htm", "epub"]
        if documents.contains(ext) || type.conforms(to: .presentation) || type.conforms(to: .spreadsheet) { return .document }
        if type.conforms(to: .text) || type.conforms(to: .sourceCode) || ["json", "log", "md", "yml", "yaml", "csv", "srt", "plist", "env", "ini"].contains(ext) { return .text }
        return .other
    }

    private func build() {
        media.translatesAutoresizingMaskIntoConstraints = false
        addSubview(media)

        name.stringValue = item.name
        name.font = .systemFont(ofSize: 18, weight: .bold)
        name.textColor = .white
        name.lineBreakMode = .byTruncatingMiddle
        name.maximumNumberOfLines = 1
        what.font = .systemFont(ofSize: 13.5)
        what.textColor = NSColor(white: 0.85, alpha: 1)
        hint.font = .systemFont(ofSize: 12.5, weight: .semibold)
        hint.textColor = .white
        hintBox.wantsLayer = true
        hintBox.layer?.cornerRadius = 8
        hintBox.isHidden = true
        hint.translatesAutoresizingMaskIntoConstraints = false
        hintBox.addSubview(hint)
        NSLayoutConstraint.activate([
            hint.leadingAnchor.constraint(equalTo: hintBox.leadingAnchor, constant: 10),
            hint.trailingAnchor.constraint(equalTo: hintBox.trailingAnchor, constant: -10),
            hint.topAnchor.constraint(equalTo: hintBox.topAnchor, constant: 6),
            hint.bottomAnchor.constraint(equalTo: hintBox.bottomAnchor, constant: -6),
        ])
        facts.font = .systemFont(ofSize: 11.5)
        facts.textColor = .secondaryLabelColor

        // The file itself, small: drag it onto any folder (here, in Finder, on the desktop) to move it there.
        let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: item.url.path))
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 20).isActive = true
        let chipLabel = NSTextField(labelWithString: "Drag to a folder")
        chipLabel.font = .systemFont(ofSize: 11, weight: .medium)
        chipLabel.textColor = .white
        chip.setViews([icon, chipLabel], in: .leading)
        chip.spacing = 5
        chip.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 9)
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 7
        chip.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.3).cgColor
        chip.layer?.borderColor = NSColor.systemPurple.withAlphaComponent(0.7).cgColor
        chip.layer?.borderWidth = 1
        chip.toolTip = "Drag this onto a folder to move the file there (⌥-dragging the card works too)"
        chip.setContentHuggingPriority(.required, for: .horizontal)
        chip.setContentCompressionResistancePriority(.required, for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let title = NSStackView(views: [name, chip, NSView()])   // the empty view takes the spare width
        title.spacing = 10
        title.alignment = .centerY

        let info = NSStackView(views: [title, what, hintBox, facts])
        info.orientation = .vertical
        info.alignment = .leading
        info.spacing = 6
        info.translatesAutoresizingMaskIntoConstraints = false
        info.edgeInsets = NSEdgeInsets(top: 12, left: 18, bottom: 16, right: 18)
        info.wantsLayer = true
        info.layer?.backgroundColor = NSColor(white: 0.1, alpha: 1).cgColor
        for v in [name, what, hint, hintBox, facts, info] {
            v.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        for v in [title, what, hintBox, facts] {
            v.widthAnchor.constraint(equalTo: info.widthAnchor, constant: -36).isActive = true
        }
        addSubview(info)
        addSubview(keepStamp)
        addSubview(binStamp)

        NSLayoutConstraint.activate([
            media.topAnchor.constraint(equalTo: topAnchor),
            media.leadingAnchor.constraint(equalTo: leadingAnchor),
            media.trailingAnchor.constraint(equalTo: trailingAnchor),
            media.bottomAnchor.constraint(equalTo: info.topAnchor),
            info.leadingAnchor.constraint(equalTo: leadingAnchor),
            info.trailingAnchor.constraint(equalTo: trailingAnchor),
            info.bottomAnchor.constraint(equalTo: bottomAnchor),
            keepStamp.topAnchor.constraint(equalTo: topAnchor, constant: 34),
            keepStamp.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 26),
            binStamp.topAnchor.constraint(equalTo: topAnchor, constant: 34),
            binStamp.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -26),
        ])
        buildMedia()
    }

    private func fill(_ view: NSView, inset: CGFloat = 0) {
        view.translatesAutoresizingMaskIntoConstraints = false
        // A big picture must shrink to the space left, never squeeze the text below it.
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            view.setContentCompressionResistancePriority(.defaultLow - 1, for: axis)
            view.setContentHuggingPriority(.defaultLow - 1, for: axis)
        }
        media.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: media.topAnchor, constant: inset),
            view.leadingAnchor.constraint(equalTo: media.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: media.trailingAnchor, constant: -inset),
            view.bottomAnchor.constraint(equalTo: media.bottomAnchor, constant: -inset),
        ])
    }

    private func buildMedia() {
        let url = item.url
        isMediaCard = true
        switch kind() {
        case .image:
            let view = NSImageView()
            view.imageScaling = .scaleProportionallyUpOrDown
            view.image = NSWorkspace.shared.icon(forFile: url.path)
            fill(view)
            DispatchQueue.global(qos: .userInitiated).async {
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                kCGImageSourceThumbnailMaxPixelSize: 1800]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return }
                let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                DispatchQueue.main.async { view.image = image }
            }
        case .video:
            let view = AVPlayerView()
            view.controlsStyle = .floating
            view.videoGravity = .resizeAspect
            let queue = AVQueuePlayer()
            looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
            queue.isMuted = true
            view.player = queue
            player = queue
            fill(view)
            badge("Muted · click the card for sound · Space to pause")
        case .pdf:
            let view = PDFView()
            view.autoScales = true
            view.displayMode = .singlePageContinuous
            view.backgroundColor = NSColor(white: 0.13, alpha: 1)
            view.document = PDFDocument(url: url)
            fill(view)
            scrollTarget = view
        case .document:
            let view = QLPreviewView(frame: .zero, style: .normal)!
            view.previewItem = url as NSURL
            fill(view)
            scrollTarget = view
        case .text:
            let scroll = NSTextView.scrollableTextView()
            let text = scroll.documentView as! NSTextView
            text.isEditable = false
            text.drawsBackground = false
            text.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            text.textColor = NSColor(white: 0.85, alpha: 1)
            text.textContainerInset = NSSize(width: 16, height: 14)
            scroll.drawsBackground = true
            scroll.backgroundColor = NSColor(white: 0.07, alpha: 1)
            fill(scroll)
            scrollTarget = scroll
            DispatchQueue.global(qos: .userInitiated).async {
                let handle = try? FileHandle(forReadingFrom: url)
                let data = (try? handle?.read(upToCount: 24_000)) ?? Data()
                try? handle?.close()
                let string = String(decoding: data, as: UTF8.self)
                DispatchQueue.main.async { text.string = string.isEmpty ? "(empty)" : string }
            }
        case .model:
            // The card takes the drag for swiping, so the model turns by itself instead.
            let view = SCNView()
            view.autoenablesDefaultLighting = true
            view.backgroundColor = .clear
            view.antialiasingMode = .multisampling4X
            fill(view)
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.translatesAutoresizingMaskIntoConstraints = false
            media.addSubview(spinner)
            NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo: media.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: media.centerYAnchor)])
            spinner.startAnimation(nil)
            let label = badge("3D model · turning by itself")
            let thumbnail = NSImageView()
            thumbnail.imageScaling = .scaleProportionallyUpOrDown
            fill(thumbnail, inset: 20)
            DispatchQueue.global(qos: .userInitiated).async {
                // Slicers put a picture of the model inside the 3MF: show it at once, and on its own when the mesh is too big to turn here.
                let inside = url.pathExtension.lowercased() == "3mf" ? Self.threeMFInside(url) : (picture: nil, meshBytes: 0)
                if let picture = inside.picture { DispatchQueue.main.async { spinner.isHidden = true; thumbnail.image = picture } }
                guard inside.meshBytes < 60_000_000 else {
                    DispatchQueue.main.async { spinner.removeFromSuperview(); label.stringValue = "3D model · the slicer's picture (too detailed to turn here)" }
                    return
                }
                // Built here, off the main thread, and flushed: SceneKit deadlocks if a scene made on one thread is edited on another.
                var turntable: SCNNode?, camera: SCNNode?
                let scene = Model3D.scene(url)
                if let scene {
                    let node = SCNNode()
                    for child in scene.rootNode.childNodes where child.camera == nil && child.light == nil {
                        child.removeFromParentNode()
                        node.addChildNode(child)
                    }
                    let (lo, hi) = node.boundingBox   // spin around the model's own middle
                    let middle = SCNVector3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, (lo.z + hi.z) / 2)
                    node.pivot = SCNMatrix4MakeTranslation(middle.x, middle.y, middle.z)
                    node.position = middle
                    scene.rootNode.addChildNode(node)
                    node.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 14)))
                    turntable = node
                    // A camera far enough back that the whole model stays on the card as it turns, looking slightly down.
                    let (_, radius) = node.boundingSphere
                    let eye = SCNNode()
                    eye.camera = SCNCamera()
                    eye.camera?.fieldOfView = 40
                    eye.camera?.zNear = Double(radius) * 0.01
                    eye.camera?.zFar = Double(radius) * 20
                    let r = CGFloat(radius)
                    let above: CGFloat = middle.y + r * 0.9, back: CGFloat = middle.z + r * 2.7
                    eye.position = SCNVector3(middle.x, above, back)
                    eye.look(at: middle)
                    scene.rootNode.addChildNode(eye)
                    camera = eye
                }
                SCNTransaction.flush()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        spinner.removeFromSuperview()
                        guard let scene, turntable != nil else { return }
                        thumbnail.removeFromSuperview()
                        view.scene = scene
                        view.pointOfView = camera
                    }
                }
            }
        case .audio:
            hero()
            let queue = AVQueuePlayer()
            looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
            player = queue
            badge("Space or click to play")
            isMediaCard = false
        case .other:
            hero()
            isMediaCard = false
        }
    }

    /// The picture a slicer saved inside a 3MF (Bambu, Orca, Prusa, Cura), and how big its meshes are.
    nonisolated static func threeMFInside(_ url: URL) -> (picture: NSImage?, meshBytes: Int64) {
        guard let contents = try? Archive.list(url) else { return (nil, 0) }
        var files: [ArchiveNode] = []
        func walk(_ nodes: [ArchiveNode]) { for n in nodes { if n.isFolder { walk(n.children) } else { files.append(n) } } }
        walk(contents.top)
        let meshBytes = files.filter { $0.name.lowercased().hasSuffix(".model") }.reduce(0) { $0 + $1.size }
        let pngs = files.filter { $0.name.lowercased().hasSuffix(".png") }
        let preferred = ["plate_1.png", "thumbnail_middle.png", "thumbnail.png", "thumbnail_3mf.png"]
        guard let pick = preferred.lazy.compactMap({ name in pngs.first { $0.name.lowercased() == name } }).first
                ?? pngs.filter({ $0.path.lowercased().contains("thumbnail") }).max(by: { $0.size < $1.size }) else { return (nil, meshBytes) }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-x", "-O", "-f", url.path, "--", Archive.pattern(pick.path)]
        let out = Pipe()
        tar.standardOutput = out
        tar.standardError = FileHandle.nullDevice
        tar.standardInput = FileHandle.nullDevice
        guard (try? tar.run()) != nil else { return (nil, meshBytes) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        tar.waitUntilExit()
        return (NSImage(data: data), meshBytes)
    }

    /// No picture to show: the file's icon, big, and the explanation moves up into the space.
    private func hero() {
        let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: item.url.path))
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        media.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: media.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: media.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 180),
            icon.heightAnchor.constraint(equalToConstant: 180),
        ])
        what.font = .systemFont(ofSize: 16)
    }

    @discardableResult
    private func badge(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 11, weight: .medium)
        l.textColor = .white
        l.wantsLayer = true
        l.layer?.backgroundColor = NSColor(white: 0, alpha: 0.55).cgColor
        l.layer?.cornerRadius = 6
        l.translatesAutoresizingMaskIntoConstraints = false
        media.addSubview(l)
        NSLayoutConstraint.activate([
            l.topAnchor.constraint(equalTo: media.topAnchor, constant: 12),
            l.centerXAnchor.constraint(equalTo: media.centerXAnchor),
        ])
        return l
    }

    func appear() { if isMediaCard { player?.play() } }

    func show(_ insight: Insight) {
        what.stringValue = insight.what
        facts.stringValue = insight.facts.joined(separator: "  ·  ")
        if let h = insight.hint {
            hint.stringValue = h.text
            let color: NSColor = h.tone == .bin ? .systemRed : h.tone == .keep ? .systemGreen : .systemOrange
            hintBox.layer?.backgroundColor = color.withAlphaComponent(0.28).cgColor
            hintBox.layer?.borderColor = color.withAlphaComponent(0.7).cgColor
            hintBox.layer?.borderWidth = 1
            hintBox.isHidden = false
        }
    }

    /// -1…1: how sure the drag is so far (left = Trash, right = Keep).
    func stamp(_ amount: CGFloat) {
        keepStamp.alphaValue = max(0, min(1, amount))
        binStamp.alphaValue = max(0, min(1, -amount))
    }

    func togglePlay() {
        guard let player else { return }
        if player.rate == 0 { player.play() } else { player.pause() }
    }

    func stop() {
        player?.pause()
        player = nil
        looper = nil
        media.subviews.compactMap { $0 as? AVPlayerView }.forEach { $0.player = nil }
    }

    // MARK: Dragging and swiping

    // Mouse events all come to the card (the viewers inside would otherwise eat the drag).
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    private var start: NSPoint?
    private var moved = false
    private var swipeX: CGFloat = 0, swipeY: CGFloat = 0
    private enum ScrollMode { case none, swipe, scroll }
    private var scrollMode = ScrollMode.none

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if chip.convert(chip.bounds, to: self).contains(point) || event.modifierFlags.contains(.option) {
            start = nil
            return dragFile(event)
        }
        start = event.locationInWindow
        moved = false
        if event.clickCount == 2 { onOpen?() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let dx = event.locationInWindow.x - start.x, dy = event.locationInWindow.y - start.y
        if abs(dx) + abs(dy) > 4 { moved = true }
        if moved { onMove?(dx, dy) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let start else { return }
        self.start = nil
        if moved {
            onRelease?(event.locationInWindow.x - start.x)
        } else if event.clickCount == 1, let player {
            if player.isMuted || player.rate == 0 { player.isMuted = false; player.play() } else { player.pause() }
        }
    }

    private func dragFile(_ event: NSEvent) {
        let drag = NSDraggingItem(pasteboardWriter: item.url as NSURL)
        let image = NSWorkspace.shared.icon(forFile: item.url.path)
        let at = convert(event.locationInWindow, from: nil)
        drag.setDraggingFrame(NSRect(x: at.x - 32, y: at.y - 32, width: 64, height: 64), contents: image)
        DropIntent.alwaysMove = true
        beginDraggingSession(with: [drag], event: event, source: self)
    }

    override func scrollWheel(with event: NSEvent) {
        guard !forwarding else { return }   // our own forwarded scroll, bounced back up by a viewer that doesn't scroll
        if event.phase == .began || (event.phase == [] && event.momentumPhase == []) {
            if event.phase == .began { swipeX = 0; swipeY = 0; scrollMode = .none }
        }
        guard event.momentumPhase == [] else { if scrollMode != .swipe { forward(event) }; return }
        if event.phase == [] { forward(event); return }   // a mouse wheel just scrolls
        if scrollMode == .none {
            swipeX += event.scrollingDeltaX
            swipeY += event.scrollingDeltaY
            if abs(swipeX) + abs(swipeY) > 3 { scrollMode = abs(swipeX) > abs(swipeY) ? .swipe : .scroll }
            if scrollMode != .swipe { return }
            swipeX = 0
        }
        switch scrollMode {
        case .swipe:
            // Follow the fingers whichever way "natural scrolling" is set.
            swipeX += event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
            if event.phase == .ended || event.phase == .cancelled { onRelease?(swipeX * 1.6); scrollMode = .none }
            else { onMove?(swipeX * 1.6, 0) }
        case .scroll: forward(event)
        case .none: break
        }
    }

    private var forwarding = false

    /// Vertical scrolling goes to whatever viewer is under the pointer (PDF pages, a document, text).
    /// Never back to the card: a viewer that doesn't scroll passes the event up to its superview, which ends here again.
    private func forward(_ event: NSEvent) {
        guard !forwarding, scrollTarget != nil else { return }
        guard let target = media.hitTest(convert(event.locationInWindow, from: nil)), target !== media, target !== self else { return }
        forwarding = true
        defer { forwarding = false }
        target.scrollWheel(with: event)
    }
}

extension SwipeCard: NSDraggingSource {
    // Finder moves within a disk and copies to another one (and ⌥ copies); Elxplorer's own windows move.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.move, .copy, .generic]
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        DropIntent.alwaysMove = false
        if !operation.isEmpty { onDraggedOut?() }
    }
}
