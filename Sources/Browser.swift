// One Explorer window (or tab): toolbar with address bar and search, the sidebar, the file list,
// the preview pane and the status bar, plus every file action.

import AppKit
import Quartz

@MainActor
final class Browser: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSSearchFieldDelegate,
                     NSMenuItemValidation, FileListHost, SidebarHost, QLPreviewPanelDataSource, QLPreviewPanelDelegate,
                     NSSplitViewDelegate {
    static private(set) var all: [Browser] = []

    // Side by side: the right pane is a Browser of its own (its own list, history, search and actions), living
    // inside this window instead of having one. In the responder chain it comes before the window, so the menus
    // and toolbar act on whichever pane you're in.
    private(set) weak var host: Browser?       // set on a right pane: the window's main Browser
    private(set) var peer: Browser?            // set on a main Browser: its right pane
    private var peerFromTab = false
    private var peerHasFocus = false
    private var responderWatch: NSKeyValueObservation?
    private let duo = NSSplitView()
    private let duoLayout = DuoLayout()
    private let pane = NSView()                // search bar, panes and status bar of this Browser
    private let root = NSView()
    private let focusLine = NSView()
    private let paneHeader = NSStackView()
    private var paneHeaderHeight: NSLayoutConstraint!
    private let paneAddress = AddressBar()     // the left side's, while side by side (the right side uses `address`)
    private let paneSearch = NSSearchField()
    private let compareBar = CompareBar()
    private var compareBarHeight: NSLayoutConstraint!
    private var compareSession: CompareSession?

    private(set) var folder: URL?
    /// A phone shown in this tab instead of a folder (elxphone://<registry id>).
    private var phoneView: PhoneView?
    private let toolsBar = ToolsBar()
    // The bottom bar while something is being copied into the folder shown: bar, what and how far, Stop.
    private let copyStrip = NSStackView()
    private let copyBar = NSProgressIndicator()
    private let copyText = NSTextField(labelWithString: "")
    private weak var shownJob: CopyJob?
    private let toolsToggle = NSButton()
    private var toolsOpen: Bool { UserDefaults.standard.object(forKey: "showToolsBar") as? Bool ?? true }
    private var phoneURL: URL?
    /// Where this tab is: the phone, or the folder.
    private var location: URL? { phoneURL ?? folder }
    private var history: [URL] = []
    private var future: [URL] = []
    private var items: [FileItem] = []
    private var watcher: FolderWatcher?
    private var loadToken = 0
    private var shownHidden = Settings.shared.showHidden
    private var pendingSelection: Set<URL> = []
    private var pendingRename: URL?
    private var selectionOrder: [URL] = []    // oldest → newest selection

    private var query = SearchQuery()
    private var searchRun: SearchRun?
    private var results: [FileItem] = []
    private var searchTimer: Timer?
    private var searchNote = ""
    private var searching: Bool { query.isActive }

    let list = FileList()
    let sidebar = Sidebar()
    let address = AddressBar()
    let searchField = NSSearchField()
    let preview = PreviewPane()
    private let previewOpener = PreviewOpener()
    private let status = NSTextField(labelWithString: "")
    private let searchBar = NSStackView()
    private let scopeLabel = NSTextField(labelWithString: "")
    private let split = NSSplitView()
    private let menuBar = WindowMenuBar()
    private var menuBarHeight: NSLayoutConstraint!
    private var searchBarHeight: NSLayoutConstraint!

    // MARK: Window

    /// The size you last gave a window, trimmed to the screen so a bad value can't shrink or stretch it.
    static var savedSize: NSSize {
        let d = UserDefaults.standard
        if let size = ProcessInfo.processInfo.environment["ELX_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
            return NSSize(width: size[0], height: size[1])   // screenshots
        }
        let fallback = NSSize(width: 1100, height: 680)
        let w = d.double(forKey: "windowWidth"), h = d.double(forKey: "windowHeight")
        guard w > 560, h > 360 else { return fallback }
        let screen = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame.size ?? fallback
        guard w <= screen.width, h <= screen.height else { return fallback }
        return NSSize(width: w, height: h)
    }

    /// A right pane uses its host's window: sheets, focus and the rest all happen there.
    override var window: NSWindow? {
        get { host?.window ?? super.window }
        set { super.window = newValue }
    }

    /// `beside`: this is the right pane of that Browser's window, not a window of its own.
    init(url: URL, beside: Browser? = nil) {
        host = beside
        var own: NSWindow?
        if beside == nil {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.savedSize),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.tabbingMode = .preferred
            window.tabbingIdentifier = "Elxplorer"
            window.toolbarStyle = .unified
            window.titleVisibility = .hidden   // the address bar says where you are; tabs still show the folder name
            window.minSize = NSSize(width: 560, height: 320)
            window.isReleasedWhenClosed = false
            own = window
        }
        super.init(window: own)
        own?.delegate = self
        if beside == nil { buildToolbar() }
        buildContent()
        Self.all.append(self)
        NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        }
        // Sorted by size: put folders in their place once all their sizes are in (not row by row, which jumps).
        NotificationCenter.default.addObserver(forName: FolderSizes.idle, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if Settings.shared.sortKey == "size" { self?.rebuild() } }
        }
        navigate(to: url, record: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// New windows open centred on the screen you're working on, at the size you last used.
    func placeOnPointerScreen() {
        guard let window else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2))
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let window, let screen = window.screen?.visibleFrame.size else { return }
        let size = window.frame.size
        guard size.width <= screen.width, size.height <= screen.height else { return }
        UserDefaults.standard.set(size.width, forKey: "windowWidth")
        UserDefaults.standard.set(size.height, forKey: "windowHeight")
    }

    func windowWillClose(_ notification: Notification) {
        closeCompare()
        peer?.retire()
        retire()
    }

    private func retire() {
        phoneView?.close()
        searchRun?.cancel()
        watcher = nil
        FolderSizes.shared.release(list)
        Self.all.removeAll { $0 === self }
    }

    // The "+" in the tab bar.
    @objc override func newWindowForTab(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.openTab(Home.url, beside: self)
    }

    private func buildContent() {
        list.host = self
        sidebar.host = self
        address.onNavigate = { [weak self] text in self?.go(toTyped: text) }

        searchBar.orientation = .horizontal
        searchBar.spacing = 8
        searchBar.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        scopeLabel.textColor = .secondaryLabelColor
        scopeLabel.lineBreakMode = .byTruncatingMiddle
        scopeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchBar.addArrangedSubview(scopeLabel)
        searchBar.addArrangedSubview(popup([("names", "Names"), ("contents", "Names & contents")], tag: 0))
        searchBar.addArrangedSubview(popup(SearchQuery.kinds, tag: 1))
        searchBar.addArrangedSubview(popup(SearchQuery.dates, tag: 2))
        searchBar.addArrangedSubview(popup(SearchQuery.sizes, tag: 3))
        let save = NSButton(title: "Save Search", target: self, action: #selector(saveSearch))
        save.bezelStyle = .rounded
        searchBar.addArrangedSubview(save)
        let close = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close search")!, target: self, action: #selector(closeSearch))
        close.isBordered = false
        searchBar.addArrangedSubview(close)
        searchBar.isHidden = true

        split.isVertical = true
        split.dividerStyle = .thin
        // Frame-based panes: Elxplorer works out the widths itself (see "Pane sizes"), so they're predictable
        // and nothing inside them can ever resize the window.
        for pane in [sidebar.scroll, list.scroll, preview] as [NSView] {
            pane.translatesAutoresizingMaskIntoConstraints = true
            split.addSubview(pane)
        }
        split.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(applyToolsBar), name: Self.toolsBarToggled, object: nil)
        preview.isHidden = true   // shown by updatePreview() when wanted
        preview.onClose = { [weak self] in self?.closePreview() }
        previewOpener.onOpen = { [weak self] in self?.openPreview() }

        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail

        buildPaneHeader()
        if host == nil {
            // The tools row and its show/hide button: frame-based like the panes, placed by layoutPanes().
            toolsBar.translatesAutoresizingMaskIntoConstraints = true
            toolsToggle.translatesAutoresizingMaskIntoConstraints = true
            toolsToggle.isBordered = false
            toolsToggle.imagePosition = .imageOnly
            toolsToggle.imageScaling = .scaleNone
            toolsToggle.wantsLayer = true
            toolsToggle.layer?.cornerRadius = 12
            toolsToggle.layer?.borderWidth = 1
            toolsToggle.target = self
            toolsToggle.action = #selector(toggleTools(_:))
            updateToolsToggle()
        }
        copyBar.style = .bar
        copyBar.controlSize = .small
        copyBar.isIndeterminate = false
        copyBar.minValue = 0
        copyBar.maxValue = 1
        copyBar.widthAnchor.constraint(equalToConstant: 150).isActive = true
        copyText.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        copyText.lineBreakMode = .byTruncatingTail
        copyText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stop = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Stop copying")!,
                            target: self, action: #selector(stopCopy))
        stop.isBordered = false
        stop.contentTintColor = .secondaryLabelColor
        stop.toolTip = "Stop (what arrived whole stays; copy again later to carry on)"
        copyStrip.setViews([copyBar, copyText, stop], in: .leading)
        copyStrip.spacing = 8
        copyStrip.isHidden = true
        for v in [paneHeader, searchBar, split, status, focusLine, previewOpener, copyStrip] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            pane.addSubview(v)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(updateCopyStrip), name: CopyJobs.changed, object: nil)
        if host == nil { pane.addSubview(toolsBar); pane.addSubview(toolsToggle) }
        focusLine.wantsLayer = true
        focusLine.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        focusLine.isHidden = true
        searchBarHeight = searchBar.heightAnchor.constraint(equalToConstant: 0)
        paneHeaderHeight = paneHeader.heightAnchor.constraint(equalToConstant: host != nil ? 34 : 0)
        NSLayoutConstraint.activate([
            paneHeader.topAnchor.constraint(equalTo: pane.topAnchor),
            paneHeader.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            paneHeader.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            paneHeaderHeight,
            focusLine.topAnchor.constraint(equalTo: pane.topAnchor),
            focusLine.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            focusLine.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            focusLine.heightAnchor.constraint(equalToConstant: 2),
            searchBar.topAnchor.constraint(equalTo: paneHeader.bottomAnchor),
            searchBar.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            searchBar.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            searchBarHeight,
            split.topAnchor.constraint(equalTo: searchBar.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            previewOpener.trailingAnchor.constraint(equalTo: split.trailingAnchor),
            previewOpener.centerYAnchor.constraint(equalTo: split.centerYAnchor),
            status.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 3),
            status.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 10),
            status.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -10),
            status.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -4),
            copyStrip.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 10),
            copyStrip.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -8),
            copyStrip.centerYAnchor.constraint(equalTo: status.centerYAnchor),
        ])
        if host != nil {
            sidebar.scroll.isHidden = true
            pane.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(pane)
            NSLayoutConstraint.activate([
                pane.topAnchor.constraint(equalTo: root.topAnchor), pane.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                pane.leadingAnchor.constraint(equalTo: root.leadingAnchor), pane.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
        } else {
            buildMainPane()
        }
    }

    private func buildMainPane() {
        duo.isVertical = true
        duo.dividerStyle = .thin
        duoLayout.sidebarWidth = { [weak self] in self?.sidebar.scroll.frame.width ?? 0 }
        duo.delegate = duoLayout
        pane.translatesAutoresizingMaskIntoConstraints = true
        duo.addSubview(pane)
        compareBar.isHidden = true
        for v in [menuBar, compareBar, duo] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        menuBarHeight = menuBar.heightAnchor.constraint(equalToConstant: Settings.shared.showMenuBar ? 26 : 0)
        menuBar.isHidden = !Settings.shared.showMenuBar
        compareBarHeight = compareBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            menuBar.topAnchor.constraint(equalTo: root.topAnchor),
            menuBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            menuBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            menuBarHeight,
            compareBar.topAnchor.constraint(equalTo: menuBar.bottomAnchor),
            compareBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            compareBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            compareBarHeight,
            duo.topAnchor.constraint(equalTo: compareBar.bottomAnchor),
            duo.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            duo.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            duo.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        window?.contentView = root
    }

    /// Side by side, each side has its own row above its list: back, forward, up, the folders and search.
    private func buildPaneHeader() {
        func button(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: self, action: action)
            b.isBordered = false
            b.toolTip = label
            b.widthAnchor.constraint(equalToConstant: 24).isActive = true
            return b
        }
        let right = host != nil
        let path = right ? address : paneAddress
        let search = right ? searchField : paneSearch
        search.delegate = self
        search.sendsSearchStringImmediately = false
        search.controlSize = .small
        search.widthAnchor.constraint(equalToConstant: 150).isActive = true
        path.onNavigate = { [weak self] text in self?.go(toTyped: text) }
        path.setContentHuggingPriority(.init(1), for: .horizontal)
        path.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        var views: [NSView] = [button("chevron.left", "Back", #selector(goBack(_:))), button("chevron.right", "Forward", #selector(goForward(_:))),
                               button("arrow.up", "Up", #selector(goUp(_:))), path, search]
        if right { views.append(button("xmark", "Close this side", #selector(closeSide(_:)))) }
        paneHeader.setViews(views, in: .leading)
        paneHeader.orientation = .horizontal
        paneHeader.spacing = 4
        paneHeader.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        paneHeader.isHidden = !right
    }

    /// The left side's row replaces the toolbar's address and search, which would only repeat them.
    private func setLeftHeader(shown: Bool) {
        paneHeader.isHidden = !shown
        paneHeaderHeight.constant = shown ? 34 : 0
        if shown { paneSearch.stringValue = searchField.stringValue }
        for item in window?.toolbar?.items ?? [] where item.itemIdentifier == Item.address || item.itemIdentifier == Item.search {
            if #available(macOS 15, *) { item.isHidden = shown } else { item.view?.isHidden = shown }
        }
    }

    // MARK: Side by side

    /// The Browser you're working in: this one, or the side of its window that has the focus.
    var focused: Browser {
        if let host { return host.focused }
        return peerHasFocus ? peer ?? self : self
    }

    @objc func toggleSideBySide(_ sender: Any?) {
        if phoneTakes(#selector(toggleSideBySide(_:))) { return }
        let main = host ?? self
        if main.peer != nil { main.closeSide(fromMenu: true) } else { main.openSide() }
    }

    /// Two tabs side by side: the next tab moves in beside this one. With no other tab, this folder opens again.
    private func openSide() {
        let tabs = window?.tabbedWindows ?? []
        let here = tabs.firstIndex { $0 === window } ?? 0
        let next = tabs.isEmpty ? nil : tabs[(here + 1) % tabs.count]
        if let next, next !== window, let other = next.windowController as? Browser, let url = other.folder {
            next.close()
            peerFromTab = true
            _ = showBeside(url)
        } else if let folder {
            _ = showBeside(folder)
        }
    }

    /// Opens a folder in the right pane, making room for it if it isn't open yet.
    @discardableResult
    func showBeside(_ url: URL) -> Browser? {
        guard host == nil else { return host?.showBeside(url) }
        if let peer {
            peer.navigate(to: url)
            return peer
        }
        guard let window else { return nil }
        // Two lists need more room than one, if the screen has it.
        if let visible = window.screen?.visibleFrame, window.frame.width < 1500 {
            var frame = window.frame
            frame.size.width = min(1500, visible.width)
            frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
            window.setFrame(frame, display: true)
        }
        let side = Browser(url: url, beside: self)
        peer = side
        side.root.translatesAutoresizingMaskIntoConstraints = true
        duo.addSubview(side.root)
        side.root.nextResponder = side
        side.nextResponder = duo
        setLeftHeader(shown: true)
        focusLine.isHidden = true
        duoLayout.ratio = 0.5
        duoLayout.layout(duo)
        responderWatch = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.responderChanged() }
        }
        window.makeFirstResponder(side.list.focusView)
        responderChanged()
        updateTitle()
        return side
    }

    @objc func closeSide(_ sender: Any?) { (host ?? self).closeSide(fromMenu: false) }

    /// ⌘W on the right side closes that side, not the whole window.
    @objc func performClose(_ sender: Any?) {
        if host != nil { closeSide(sender) } else { window?.performClose(sender) }
    }

    private func closeSide(fromMenu: Bool) {
        guard let side = peer else { return }
        closeCompare()
        responderWatch = nil
        let url = side.folder
        side.retire()
        side.root.removeFromSuperview()
        peer = nil
        peerHasFocus = false
        focusLine.isHidden = true
        setLeftHeader(shown: false)
        duoLayout.layout(duo)
        layoutPanes()
        window?.makeFirstResponder(list.focusView)
        sidebar.highlight(folder)
        updateTitle()
        // It was a tab before it moved in, so it goes back to being one.
        if fromMenu, peerFromTab, let url { (NSApp.delegate as? AppDelegate)?.openTab(url, beside: self, focus: false) }
        peerFromTab = false
    }

    private func responderChanged() {
        guard let peer, let view = window?.firstResponder as? NSView else { return }
        if view.isDescendant(of: peer.root) { peerHasFocus = true }
        else if view.isDescendant(of: pane), !view.isDescendant(of: sidebar.scroll) { peerHasFocus = false }
        else { return }   // the sidebar and toolbar work for whichever side you were on
        focusLine.isHidden = peerHasFocus
        peer.focusLine.isHidden = !peerHasFocus
        sidebar.highlight(focused.folder)
    }

    fileprivate func updateTitle() {
        if let phone = phoneView, host == nil { window?.title = phone.name; return }
        guard host == nil, let window, let folder else { return }
        let name = FileManager.default.displayName(atPath: folder.path)
        window.title = peer?.folder.map { "\(name) | \(FileManager.default.displayName(atPath: $0.path))" } ?? name
    }

    /// The drive this is about to eject: anything showing it goes home first, so nothing here holds it open.
    func leave(_ drive: URL) {
        guard let folder, folder.path == drive.path || folder.path.hasPrefix(drive.path + "/") else {
            if let session = compareSession, [session.left, session.right].contains(where: { $0.path.hasPrefix(drive.path + "/") }) { closeCompare() }
            return
        }
        (host ?? self).closeCompare()
        navigate(to: Home.url)
    }

    /// File ▸ Eject (⌘E): the selected drive, or the one you're looking at.
    private var driveToEject: URL? {
        if let chosen = list.selectedItems.first, list.selectedItems.count == 1, chosen.isFolder, let drive = Eject.drive(for: chosen.url), drive.path == chosen.url.path { return drive }
        return folder.flatMap(Eject.drive(for:))
    }

    @objc func ejectDrive(_ sender: Any?) {
        if let drive = driveToEject { Eject.run(drive) }
    }

    @objc func openBeside(_ sender: Any?) {
        if phoneTakes(#selector(openBeside(_:))) { return }
        guard let url = list.selectedItems.first(where: \.isFolder)?.url else { return }
        if let host {
            host.navigate(to: url)
        } else {
            showBeside(url)
        }
    }

    // MARK: Compare

    @objc func compareFolders(_ sender: Any?) {
        if phoneTakes(#selector(compareFolders(_:))) { return }
        let main = host ?? self
        // Two folders picked in a list: those two.
        let chosen = list.selectedItems
        if chosen.count == 2, chosen.allSatisfy(\.isFolder) {
            main.compare(chosen[0].url, chosen[1].url)
            return
        }
        if main.peer == nil { main.openSide() }
        guard let left = main.folder, let right = main.peer?.folder else { return }
        main.compare(left, right)
    }

    private func compare(_ left: URL, _ right: URL) {
        let a = left.canonicalPath, b = right.canonicalPath
        if a == b {
            showError("Both sides show the same folder. Open the other folder on the right, then choose Compare again.")
            return
        }
        if a.hasPrefix(b + "/") || b.hasPrefix(a + "/") {
            showError("One of these folders is inside the other, so they can't be compared. Pick two separate folders.")
            return
        }
        closeCompare()
        if folder?.canonicalPath != a { navigate(to: left) }
        if peer == nil { showBeside(right) } else if peer?.folder?.canonicalPath != b { peer?.navigate(to: right) }
        compareBar.isHidden = false
        compareBarHeight.constant = CompareBar.height
        let session = CompareSession(owner: self, left: left, right: right, bar: compareBar)
        compareSession = session
        session.start()
    }

    func closeCompare() {
        guard host == nil, let session = compareSession else { return }
        session.close()
        compareSession = nil
        compareBar.isHidden = true
        compareBarHeight.constant = 0
        compareChanged()
    }

    /// New answers: both lists show them, in their Compare column.
    func compareChanged() {
        for browser in [self, peer].compactMap({ $0 }) {
            browser.list.compareMark = compareSession.map { session in { [weak session] in session?.mark($0) } }
            browser.list.redrawVisible()
        }
    }

    func compareDetails() { compareSession?.showDetails() }

    func compareCopied() {
        reload()
        peer?.reload()
    }

    /// From the Details window: show an item in both lists, where it exists.
    func compareReveal(left: URL?, right: URL?) {
        if let left { navigate(to: left.deletingLastPathComponent(), select: [left]) }
        if let right { peer?.navigate(to: right.deletingLastPathComponent(), select: [right]) }
        window?.makeKeyAndOrderFront(nil)
    }

    private func popup(_ options: [(String, String)], tag: Int) -> NSPopUpButton {
        let p = NSPopUpButton()
        p.controlSize = .small
        p.font = .systemFont(ofSize: 11)
        for (id, title) in options {
            p.addItem(withTitle: title)
            p.lastItem?.representedObject = id
        }
        p.tag = tag
        p.target = self
        p.action = #selector(filterChanged(_:))
        return p
    }

    // MARK: Pane sizes (sidebar | list | preview)

    static let sidebarMin: CGFloat = 150, sidebarMax: CGFloat = 420
    static let previewMin: CGFloat = 160, previewMaxShare: CGFloat = 0.6
    static let listMin: CGFloat = 260

    /// Lays the three panes out: the sidebar and preview keep their widths, the list gets the rest.
    /// When space runs short, the preview gives way first, then the sidebar, down to their minimums.
    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        layoutPanes()
    }

    private func layoutPanes() {
        let total = split.bounds.width, height = split.bounds.height, gap = split.dividerThickness
        let s = Settings.shared
        let demo = ProcessInfo.processInfo.environment["ELX_DEMO"] != nil   // website screenshots: default widths
        var side = host != nil ? 0 : demo ? 220 : min(max(s.sidebarWidth, Self.sidebarMin), Self.sidebarMax)
        var pane: CGFloat = 0
        if !preview.isHidden {
            pane = s.previewWidth > 0 && !demo ? s.previewWidth : total * 0.3
            pane = min(max(pane, Self.previewMin), max(Self.previewMin, total * Self.previewMaxShare))
        }
        let sideGap = host == nil ? gap : 0
        let gaps = sideGap + (preview.isHidden ? 0 : gap)
        var listWidth = total - side - pane - gaps
        if listWidth < Self.listMin, !preview.isHidden {
            let give = min(Self.listMin - listWidth, pane - Self.previewMin)
            pane -= give; listWidth += give
        }
        if listWidth < Self.listMin, host == nil {
            let give = min(Self.listMin - listWidth, side - Self.sidebarMin)
            side -= give; listWidth += give
        }
        listWidth = max(0, listWidth)
        // The tools row sits over the list and preview, beside the sidebar; they start below it.
        let bar: CGFloat = host == nil && toolsOpen ? min(ToolsBar.height, height) : 0
        sidebar.scroll.frame = NSRect(x: 0, y: 0, width: side, height: height)
        list.scroll.frame = NSRect(x: side + sideGap, y: bar, width: listWidth, height: height - bar)
        preview.frame = NSRect(x: side + sideGap + listWidth + gap, y: bar, width: pane, height: height - bar)
        if host == nil {
            let left = side + sideGap
            toolsBar.frame = self.pane.convert(NSRect(x: left, y: 0, width: total - left, height: max(bar, 1)), from: split)
            toolsBar.isHidden = bar == 0
            // Floating at the top-right corner of the files: inside the row when it's open, over the list's corner when not.
            let size: CGFloat = 24
            let right = bar > 0 ? total - 10 : left + listWidth - 6
            let top = bar > 0 ? (bar - size) / 2 : 2
            toolsToggle.frame = self.pane.convert(NSRect(x: right - size, y: top, width: size, height: size), from: split)
        }
        duoLayout.layout(duo)   // the sidebar counts towards the left side
        list.fitColumns()
        split.needsDisplay = true   // repaint the dividers where they now are (none left behind)
    }

    /// No divider line beside the list while the preview is closed.
    func splitView(_ splitView: NSSplitView, shouldHideDividerAt index: Int) -> Bool { index == 1 ? preview.isHidden : host != nil }

    /// Divider drag limits: sidebar 150–420, list at least 260, preview from 160 up to 60% of the window.
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        index == 0 ? Self.sidebarMin
            : max(split.subviews[0].frame.maxX + split.dividerThickness + Self.listMin, split.bounds.width * (1 - Self.previewMaxShare))
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        let total = split.bounds.width
        return index == 0 ? min(Self.sidebarMax, total - Self.listMin - (preview.isHidden ? 0 : Self.previewMin))
            : total - Self.previewMin
    }

    /// A thin divider is easy to miss; give it a few more points to grab.
    func splitView(_ splitView: NSSplitView, effectiveRect proposed: NSRect, forDrawnRect drawn: NSRect, ofDividerAt index: Int) -> NSRect {
        proposed.insetBy(dx: -4, dy: 0)
    }

    /// Remember the widths you drag the dividers to.
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard NSApp.currentEvent?.type == .leftMouseDragged, let index = notification.userInfo?["NSSplitViewDividerIndex"] as? Int else { return }
        if index == 0 { Settings.shared.sidebarWidth = sidebar.scroll.frame.width }
        if index == 1, !preview.isHidden { Settings.shared.previewWidth = preview.frame.width }
    }

    // MARK: Toolbar

    private enum Item {
        static let back = NSToolbarItem.Identifier("back"), forward = NSToolbarItem.Identifier("forward")
        static let up = NSToolbarItem.Identifier("up"), refresh = NSToolbarItem.Identifier("refresh")
        static let address = NSToolbarItem.Identifier("address"), search = NSToolbarItem.Identifier("search")
        static let newFolder = NSToolbarItem.Identifier("newFolder"), cut = NSToolbarItem.Identifier("cut")
        static let copy = NSToolbarItem.Identifier("copy"), paste = NSToolbarItem.Identifier("paste")
        static let delete = NSToolbarItem.Identifier("delete"), view = NSToolbarItem.Identifier("view")
        static let preview = NSToolbarItem.Identifier("preview"), hidden = NSToolbarItem.Identifier("hidden")
        static let terminal = NSToolbarItem.Identifier("terminal")
        static let sideBySide = NSToolbarItem.Identifier("sideBySide"), compare = NSToolbarItem.Identifier("compare")
        static let swipe = NSToolbarItem.Identifier("swipeSort")
        static let tools = NSToolbarItem.Identifier("tools")
    }

    private func buildToolbar() {
        let toolbar = NSToolbar(identifier: "ElxplorerToolbar2")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = true   // right-click the toolbar to add or remove buttons
        toolbar.autosavesConfiguration = true
        toolbar.displayMode = .iconOnly
        window?.toolbar = toolbar
        // Toolbars saved before Sort Files existed get the button once; after that, it's yours to remove.
        if !UserDefaults.standard.bool(forKey: "toolbarAddedSwipe") {
            UserDefaults.standard.set(true, forKey: "toolbarAddedSwipe")
            if !toolbar.items.contains(where: { $0.itemIdentifier == Item.swipe }) {
                let after = toolbar.items.firstIndex { $0.itemIdentifier == Item.compare } ?? toolbar.items.firstIndex { $0.itemIdentifier == Item.preview }
                toolbar.insertItem(withItemIdentifier: Item.swipe, at: after.map { $0 + 1 } ?? toolbar.items.count)
            }
        }
        // The same for the Tools button, first in the row.
        if !UserDefaults.standard.bool(forKey: "toolbarAddedTools") {
            UserDefaults.standard.set(true, forKey: "toolbarAddedTools")
            if !toolbar.items.contains(where: { $0.itemIdentifier == Item.tools }) { toolbar.insertItem(withItemIdentifier: Item.tools, at: 0) }
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.tools, Item.back, Item.forward, Item.up, Item.refresh, Item.address, Item.sideBySide, Item.compare, Item.swipe, Item.preview, Item.search]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.tools, Item.back, Item.forward, Item.up, Item.refresh, Item.address, Item.search, Item.newFolder, Item.cut, Item.copy,
         Item.paste, Item.delete, Item.view, Item.preview, Item.hidden, Item.terminal, Item.sideBySide, Item.compare, Item.swipe, .space, .flexibleSpace]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        func button(_ label: String, _ symbol: String, _ action: Selector) -> NSToolbarItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = label
            item.paletteLabel = label
            item.toolTip = label
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.action = action
            item.isBordered = true
            item.visibilityPriority = .high   // navigation buttons never go to the overflow menu
            return item
        }
        switch id {
        case Item.back: return button("Back", "chevron.left", #selector(goBack(_:)))
        case Item.forward: return button("Forward", "chevron.right", #selector(goForward(_:)))
        case Item.up: return button("Up", "arrow.up", #selector(goUp(_:)))
        case Item.refresh: return button("Refresh", "arrow.clockwise", #selector(refresh(_:)))
        case Item.newFolder: return button("New Folder", "folder.badge.plus", #selector(newFolder(_:)))
        case Item.cut: return button("Cut", "scissors", #selector(cut(_:)))
        case Item.copy: return button("Copy", "doc.on.doc", #selector(copy(_:)))
        case Item.paste: return button("Paste", "doc.on.clipboard", #selector(paste(_:)))
        case Item.delete: return button("Delete", "trash", #selector(moveToTrash(_:)))
        case Item.view: return button("Change View", "square.grid.2x2", #selector(toggleView(_:)))
        case Item.preview: return button("Preview Pane", "sidebar.right", #selector(togglePreviewPane(_:)))
        case Item.hidden: return button("Hidden Files", "eye", #selector(toggleHidden(_:)))
        case Item.terminal: return button("Open in Terminal", "terminal", #selector(openTerminal(_:)))
        case Item.sideBySide: return button("Side by Side", "rectangle.split.2x1", #selector(toggleSideBySide(_:)))
        case Item.compare: return button("Compare Folders", "arrow.left.arrow.right", #selector(compareFolders(_:)))
        case Item.swipe: return button("Sort Files (swipe to keep or trash)", "rectangle.stack", #selector(swipeSort(_:)))
        case Item.tools:
            let item = button("Tools", "square.grid.2x2.fill", #selector(toggleTools(_:)))
            item.toolTip = "Show or hide the row of tools (⌃⌘T)"
            return item
        case Item.address:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Address"
            item.paletteLabel = "Address"
            item.view = address
            item.visibilityPriority = .standard
            // Wide, but never so wide that Back/Forward/Up get pushed into the overflow menu.
            address.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
            address.widthAnchor.constraint(lessThanOrEqualToConstant: 900).isActive = true
            let preferred = address.widthAnchor.constraint(equalToConstant: 480)
            preferred.priority = .defaultLow
            preferred.isActive = true
            return item
        case Item.search:
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.searchField = searchField
            item.preferredWidthForSearchField = 200
            searchField.delegate = self
            searchField.sendsSearchStringImmediately = false
            return item
        default: return nil
        }
    }

    // MARK: Navigation

    func navigate(to target: URL, record: Bool = true, select: Set<URL> = []) {
        if target.scheme == Self.phoneScheme, let id = target.host.flatMap(UInt64.init) { return showPhone(id, record: record) }
        let url = target.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            showError("“\(Home.abbreviate(target.path))” doesn't exist.")
            return
        }
        // A file: show it in its folder, selected (what "reveal" means everywhere else).
        let isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
        if !isDir.boolValue || isPackage {
            navigate(to: url.deletingLastPathComponent(), record: record, select: [url])
            return
        }
        if record, let location, location != url {
            history.append(location)
            future.removeAll()
        }
        hidePhone()
        endSearch()
        folder = url
        let name = FileManager.default.displayName(atPath: url.path)
        if let host {
            host.updateTitle()
            host.sidebar.highlight(url)
        } else {
            window?.representedURL = url
            updateTitle()
            sidebar.highlight(url)
        }
        address.show(url)
        paneAddress.show(url)
        paneSearch.placeholderString = "Search \(name)"
        searchField.placeholderString = "Search \(name)"
        watcher = FolderWatcher(url) { [weak self] in self?.reload() }
        pendingSelection = select
        reload()
        window?.makeFirstResponder(list.focusView)
    }

    func go(toTyped text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let path = Home.expand(trimmed)
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : (folder ?? Home.url).appendingPathComponent(path)
        navigate(to: url)
    }

    private func reload() {
        guard let folder else { return }
        loadToken += 1
        let token = loadToken
        let hidden = Settings.shared.showHidden
        shownHidden = hidden
        let started = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            if self?.loadToken == token, self?.items.isEmpty == true { self?.status.stringValue = "Loading…" }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Loader.load(folder, showHidden: hidden) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, token == self.loadToken else { return }
                    switch result {
                    case .success(let loaded):
                        self.items = loaded
                        self.rebuild()
                        _ = started
                    case .failure(let error):
                        self.items = []
                        self.rebuild()
                        self.status.stringValue = "Can't open this folder: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func rebuild() {
        let s = Settings.shared
        let source = searching ? results : items
        let sizes = FolderSizes.shared
        let sorted = Sorter.sort(source, key: s.sortKey, ascending: s.ascending, foldersFirst: s.foldersFirst) {
            $0.isFolder && s.folderSizes ? sizes.cached($0.url) : $0.size
        }
        var rows: [Row] = []
        switch s.groupBy {
        case "type":
            let groups = Dictionary(grouping: sorted) { $0.isFolder ? "Folder" : $0.kind }
            for key in groups.keys.sorted(by: { $0 == "Folder" ? true : $1 == "Folder" ? false : $0.localizedStandardCompare($1) == .orderedAscending }) {
                rows.append(.header(key, groups[key]!.count))
                rows += groups[key]!.map(Row.item)
            }
        case "date":
            let groups = Dictionary(grouping: sorted) { Sorter.dateGroup($0.modified) }
            for key in Sorter.dateGroupOrder where groups[key] != nil {
                rows.append(.header(key, groups[key]!.count))
                rows += groups[key]!.map(Row.item)
            }
        default:
            rows = sorted.map(Row.item)
        }
        list.setRows(shortcutRows() + rows, searching: searching)
        if !pendingSelection.isEmpty {
            list.select(pendingSelection)
            pendingSelection = []
        }
        if let rename = pendingRename, let item = list.items.first(where: { $0.url == rename }) {
            pendingRename = nil
            list.beginRename(item)
        }
        updateStatus()
        updatePreview()
    }

    /// "~" goes to your home folder and ".." up one folder, at the top of every listing.
    private func shortcutRows() -> [Row] {
        guard Settings.shared.showParentRows, !searching, let folder else { return [] }
        var rows: [Row] = []
        if folder.canonicalPath != Home.url.canonicalPath { rows.append(.item(FileItem(shortcut: "~", to: Home.url))) }
        let parent = folder.deletingLastPathComponent()
        if folder.path != "/", DiskAccess.covers(parent) { rows.append(.item(FileItem(shortcut: "..", to: parent))) }
        return rows
    }

    /// The selection in the order it was made, so the newest goes on top of the pile.
    private var chosenItems: [FileItem] {
        let byURL = Dictionary(list.selectedItems.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
        return selectionOrder.compactMap { byURL[$0] }
    }

    private func opensByItself(for chosen: [FileItem]) -> Bool {
        Settings.shared.autoPreviewMedia && chosen.contains(where: \.isPreviewable)
    }

    /// The pane shows when asked for (View ▸ Preview Pane), or by itself while a picture/video is selected,
    /// unless you closed it. While it's away, the tab on the right edge brings it back.
    private func updatePreview() {
        let s = Settings.shared
        let chosen = chosenItems
        let wanted = !s.previewClosed && (s.showPreview || opensByItself(for: chosen))
        previewOpener.isHidden = wanted
        if wanted && preview.isHidden {
            preview.isHidden = false
            layoutPanes()
        } else if !wanted && !preview.isHidden {
            preview.isHidden = true
            layoutPanes()
        }
        if wanted { preview.show(chosen) }
    }

    private func settingsChanged() {
        if host == nil {
            menuBar.isHidden = !Settings.shared.showMenuBar
            menuBarHeight.constant = Settings.shared.showMenuBar ? 26 : 0
        }
        if shownHidden != Settings.shared.showHidden { reload() }
        if list.scroll.documentView !== list.focusView { list.applyViewMode() }
        list.applySort()
        rebuild()
    }

    @objc func goBack(_ sender: Any?) {
        if let phone = phoneView, phone.canGoBack { return phone.goBack() }
        guard let previous = history.popLast() else { return }
        if let location { future.append(location) }
        navigate(to: previous, record: false, select: phoneURL == nil ? folder.map { [$0] } ?? [] : [])
    }

    @objc func goForward(_ sender: Any?) {
        guard let next = future.popLast() else { return }
        if let location { history.append(location) }
        navigate(to: next, record: false)
    }

    @objc func goUp(_ sender: Any?) {
        if let phone = phoneView { return phone.goUp() }
        guard let folder, folder.path != "/" else { return }
        navigate(to: folder.deletingLastPathComponent(), select: [folder])   // land on the folder we came from
    }

    @objc func refresh(_ sender: Any?) {
        if let phone = phoneView { return phone.refresh() }
        FolderSizes.shared.forget(items.filter(\.isFolder).map(\.url))
        reload()
    }
    @objc func editAddress(_ sender: Any?) { (host == nil && peer != nil ? paneAddress : address).edit() }
    @objc func goHome(_ sender: Any?) { navigate(to: Home.url) }
    @objc func goDesktop(_ sender: Any?) { navigate(to: Home.url.appendingPathComponent("Desktop")) }
    @objc func goDownloads(_ sender: Any?) { navigate(to: Home.url.appendingPathComponent("Downloads")) }
    @objc func goDocuments(_ sender: Any?) { navigate(to: Home.url.appendingPathComponent("Documents")) }
    @objc func goApplications(_ sender: Any?) { navigate(to: URL(fileURLWithPath: "/Applications")) }

    // MARK: FileListHost

    func open(_ chosen: [FileItem]) {
        if let shortcut = chosen.first(where: \.isShortcut) {
            if shortcut.name == ".." { goUp(nil) } else { navigate(to: shortcut.url) }
            return
        }
        // Mailboxes open in Elxplorer's own mail reader.
        let mail = Set(chosen.filter { MailReader.handles($0.url) }.map(\.url))
        for url in mail { MailReader.show(url) }
        let folders = chosen.filter { $0.isFolder && !mail.contains($0.url) }
        let files = chosen.filter { !$0.isFolder && !mail.contains($0.url) }
        for file in files { NSWorkspace.shared.open(file.url) }
        guard let first = folders.first else { return }
        navigate(to: first.url)
        for other in folders.dropFirst() { (NSApp.delegate as? AppDelegate)?.openTab(other.url, beside: self) }
    }

    func goBack() { goBack(nil) }

    func rename(_ item: FileItem, to name: String) {
        do {
            let renamed = try FileOps.rename(item.url, to: name)
            pendingSelection = [renamed]
            reload()
        } catch { showError(error.localizedDescription) }
    }

    func selectionChanged() {
        let current = list.selectedItems
        let selected = Set(current.map(\.url))
        selectionOrder.removeAll { !selected.contains($0) }
        var known = Set(selectionOrder)
        for item in current where !known.contains(item.url) {   // newly selected: on top
            selectionOrder.append(item.url)
            known.insert(item.url)
        }
        updateStatus()
        updatePreview()
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { QLPreviewPanel.shared().reloadData() }
    }

    func sortChanged() { rebuild() }

    func drop(_ urls: [URL], into target: URL?, copy: Bool) {
        guard let destination = target ?? folder else { return }
        // Dragged out and dropped back where they already are: nothing to do, and no stray duplicates.
        let urls = urls.filter { $0.deletingLastPathComponent().canonicalPath != destination.canonicalPath }
        if !urls.isEmpty { transfer(urls, into: destination, move: !copy) }
    }

    func trash(permanently: Bool) {
        let urls = list.selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        if permanently {
            let alert = NSAlert()
            alert.messageText = urls.count == 1 ? "Permanently delete “\(urls[0].lastPathComponent)”?" : "Permanently delete \(urls.count) items?"
            alert.informativeText = "This can't be undone; the items won't go to the Trash."
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            alert.buttons[0].hasDestructiveAction = true
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            perform("Deleting", urls.count) {
                for url in urls { try FileManager.default.removeItem(at: url) }
                return []
            }
        } else {
            NSWorkspace.shared.recycle(urls) { [weak self] _, error in
                MainActor.assumeIsolated {
                    if let error { self?.showError(error.localizedDescription) }
                    self?.reload()
                }
            }
        }
    }

    // MARK: Menu actions (also reached from the menu bar through the responder chain)

    private var selection: [URL] { list.selectedItems.map(\.url) }
    /// The folder an action applies to: a selected folder, or the one being shown.
    private var targetFolder: URL? {
        if let only = list.selectedItems.first, list.selectedItems.count == 1, only.isFolder { return only.url }
        return folder
    }

    @objc func openSelection(_ sender: Any?) { if phoneTakes(#selector(openSelection(_:))) { return }; open(list.selectedItems) }
    @objc func cut(_ sender: Any?) { if phoneTakes(#selector(cut(_:))) { return }; if !selection.isEmpty { Clipboard.copy(selection, cut: true) } }
    @objc func copy(_ sender: Any?) { if phoneTakes(#selector(copy(_:))) { return }; if !selection.isEmpty { Clipboard.copy(selection, cut: false) } }

    @objc func paste(_ sender: Any?) { if phoneTakes(#selector(paste(_:))) { return }; pasteInto(folder) }
    @objc func pasteIntoSelection(_ sender: Any?) { if phoneTakes(#selector(pasteIntoSelection(_:))) { return }; pasteInto(targetFolder) }

    private func pasteInto(_ destination: URL?) {
        guard let destination else { return }
        let (urls, cut) = Clipboard.contents
        guard !urls.isEmpty else { return }
        transfer(urls, into: destination, move: cut)
        if cut { Clipboard.pasted() }
    }

    @objc func copyPath(_ sender: Any?) {
        if phoneTakes(#selector(copyPath(_:))) { return }
        let paths = selection.isEmpty ? [folder].compactMap { $0 } : selection
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.map(\.path).joined(separator: "\n"), forType: .string)
    }

    @objc func renameSelection(_ sender: Any?) { if phoneTakes(#selector(renameSelection(_:))) { return }; list.beginRename() }
    @objc func moveToTrash(_ sender: Any?) { if phoneTakes(#selector(moveToTrash(_:))) { return }; trash(permanently: false) }
    @objc func deletePermanently(_ sender: Any?) { if phoneTakes(#selector(deletePermanently(_:))) { return }; trash(permanently: true) }

    @objc func newFolder(_ sender: Any?) {
        if phoneTakes(#selector(newFolder(_:))) { return }
        guard let folder else { return }
        do {
            let url = try FileOps.newFolder(in: folder)
            pendingSelection = [url]
            pendingRename = url   // start typing its name straight away, as in Explorer
            reload()
        } catch { showError(error.localizedDescription) }
    }

    @objc func newTextDocument(_ sender: Any?) { if phoneTakes(#selector(newTextDocument(_:))) { return }; newFile("New Text Document.txt", "") }
    @objc func newMarkdown(_ sender: Any?) { if phoneTakes(#selector(newMarkdown(_:))) { return }; newFile("New Document.md", "") }
    @objc func newRichText(_ sender: Any?) { if phoneTakes(#selector(newRichText(_:))) { return }; newFile("New Rich Text Document.rtf", "{\\rtf1\\ansi\\deff0 }") }
    @objc func newHTML(_ sender: Any?) { if phoneTakes(#selector(newHTML(_:))) { return }; newFile("New Page.html", "<!doctype html>\n<html>\n<head><meta charset=\"utf-8\"><title></title></head>\n<body>\n\n</body>\n</html>\n") }

    private func newFile(_ name: String, _ contents: String) {
        guard let folder else { return }
        do {
            let url = try FileOps.newFile(name, in: folder)
            try contents.write(to: url, atomically: true, encoding: .utf8)
            pendingSelection = [url]
            pendingRename = url
            reload()
        } catch { showError(error.localizedDescription) }
    }

    @objc func compress(_ sender: Any?) {
        if phoneTakes(#selector(compress(_:))) { return }
        let urls = selection
        guard !urls.isEmpty else { return showError("Select the files and folders to put in the ZIP first.") }
        do {
            Transfers.start(try Transfer.zipping(urls)) { [weak self] result in
                if !result.errors.isEmpty { self?.showError(result.errors.joined(separator: "\n")) }
                self?.pendingSelection = Set(result.made)
                self?.reload()
            }
        } catch { showError(error.localizedDescription) }
    }

    // MARK: Copy progress in the bottom bar

    @objc private func updateCopyStrip() {
        let job = phoneURL == nil ? folder.flatMap { CopyJobs.into($0) } : nil
        shownJob = job
        copyStrip.isHidden = job == nil
        status.isHidden = job != nil || phoneURL != nil
        guard let job else { return }
        copyBar.doubleValue = job.fraction
        copyText.stringValue = job.line
        copyText.toolTip = job.line
    }

    @objc private func stopCopy() { shownJob?.cancel() }

    // MARK: Tools drawer

    /// Shows or hides the row of tools in every window; remembered.
    @objc func toggleTools(_ sender: Any?) {
        UserDefaults.standard.set(!toolsOpen, forKey: "showToolsBar")
        NotificationCenter.default.post(name: Self.toolsBarToggled, object: nil)
    }
    static let toolsBarToggled = Notification.Name("ElxplorerToolsBarToggled")

    @objc private func applyToolsBar() {
        guard host == nil else { return }
        updateToolsToggle()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.2
            c.allowsImplicitAnimation = true
            layoutPanes()
        }
    }

    private func updateToolsToggle() {
        let open = toolsOpen
        toolsToggle.image = NSImage(systemSymbolName: open ? "chevron.up" : "wrench.and.screwdriver",
                                    accessibilityDescription: open ? "Hide tools" : "Show tools")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        toolsToggle.toolTip = (open ? "Hide" : "Show") + " the tools (⌃⌘T)"
        toolsToggle.contentTintColor = .labelColor
        toolsToggle.effectiveAppearance.performAsCurrentDrawingAppearance {
            // Solid, so it reads as a button and nothing underneath shows through.
            toolsToggle.layer?.backgroundColor = NSColor.controlColor.blended(withFraction: 0.15, of: .white)?.cgColor
            toolsToggle.layer?.borderColor = NSColor.separatorColor.cgColor
        }
        list.reservedRight = open ? 0 : 34   // keep the column headers clear of it
    }

    private var firstPhone: UInt64? {
        guard let id = PhoneWatcher.shared.devices.first?.id else {
            showError("No Android phone is plugged in. Connect it with a USB cable, unlock it, and on the phone tap the USB notice and choose File transfer.")
            return nil
        }
        return id
    }

    @objc func browsePhone(_ sender: Any?) {
        if let id = firstPhone { showPhone(id) }
    }

    @objc func cleanUpPhone(_ sender: Any?) {
        guard let id = firstPhone else { return }
        if phoneURL != Self.phoneURL(id) { showPhone(id) }
        phoneView?.cleanWhenReady()
    }

    @objc func elconvoFromTools(_ sender: Any?) {
        if !elconvoWheel() { showError("Select the files to convert first.") }
    }

    /// Go through this folder's files one card at a time: keep or send to the Trash.
    @objc func swipeSort(_ sender: Any?) {
        if phoneTakes(#selector(swipeSort(_:))) { return }
        guard let folder else { return }
        let files = list.items.filter { !$0.isFolder }
        guard !files.isEmpty else { return showError("There are no files in this folder to sort (folders are skipped).") }
        SwipeSorter.start(folder: folder, files: files) { [weak self] in self?.reload() }
    }

    @objc func openTerminal(_ sender: Any?) {
        if phoneTakes(#selector(openTerminal(_:))) { return }
        guard let dir = targetFolder else { return }
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([dir], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func pinFolder(_ sender: Any?) {
        if phoneTakes(#selector(pinFolder(_:))) { return }
        guard let dir = targetFolder, !Settings.shared.pinned.contains(dir) else { return }
        Settings.shared.pinned.append(dir)
    }

    @objc func showProperties(_ sender: Any?) {
        if phoneTakes(#selector(showProperties(_:))) { return }
        if let item = list.selectedItems.first { Properties.show(item) }
        else if let folder { Properties.show(FileItem(url: folder)) }
    }

    /// Like Explorer's: the folder each chosen item is in, in a new window, with the items selected. Most useful
    /// in search results, which mix many folders. One window per folder, at most five.
    @objc func openFileLocation(_ sender: Any?) {
        if phoneTakes(#selector(openFileLocation(_:))) { return }
        let folders = Dictionary(grouping: selection, by: { $0.deletingLastPathComponent().standardizedFileURL })
        for (folder, items) in folders.prefix(5) {
            guard let browser = (NSApp.delegate as? AppDelegate)?.newWindow(folder) else { continue }
            browser.navigate(to: folder, record: false, select: Set(items))
        }
    }

    /// The escape hatch: the same files in Finder (asked for by name, so it works even when Elxplorer is the default).
    /// Clean Up on the selected folder, or on this one.
    @objc func cleanUpHere(_ sender: Any?) {
        if phoneTakes(#selector(cleanUpHere(_:))) { return }
        let target = selection.count == 1 && list.selectedItems.first?.isFolder == true ? selection[0] : folder
        Cleaner.show(target ?? Home.url)
    }

    @objc func uninstallApp(_ sender: Any?) {
        if phoneTakes(#selector(uninstallApp(_:))) { return }
        guard let app = selection.first(where: { $0.pathExtension.lowercased() == "app" }) else { return }
        Uninstaller.show(uninstalling: app)
    }

    @objc func showInFinder(_ sender: Any?) {
        if phoneTakes(#selector(showInFinder(_:))) { return }
        let targets = selection.isEmpty ? [folder].compactMap { $0 } : selection
        let list = targets.map { "POSIX file \"\($0.path.replacingOccurrences(of: "\"", with: "\\\""))\"" }.joined(separator: ", ")
        // Sandboxed, Elxplorer can't script Finder; it can't be the default browser there either, so asking
        // macOS to reveal the files lands in Finder anyway.
        if Distribution.appStore { return NSWorkspace.shared.activateFileViewerSelecting(targets) }
        NSAppleScript(source: "tell application \"Finder\"\nreveal {\(list)}\nactivate\nend tell")?.executeAndReturnError(nil)
    }

    @objc func elconvoConvert(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { Elconvo.convert(selection, to: id) }
    }

    /// Elingo: fill in and sign PDFs beside a live translation. All the chosen PDFs go over in one go.
    static var elingo: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.itzkin.elingo") }

    @objc func translateWithElingo(_ sender: Any?) {
        if phoneTakes(#selector(translateWithElingo(_:))) { return }
        guard let app = Self.elingo else { return }
        NSWorkspace.shared.open(selection, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func elconvoTool(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { Elconvo.tool(selection, id) }
    }

    /// ⌥-right-click: Elconvo's wheel at the pointer instead of the menu (hold ⌥ again to open it on tools).
    func elconvoWheel() -> Bool {
        let urls = list.selectedItems.map(\.url)
        guard Elconvo.isInstalled, !urls.isEmpty else { return false }
        Elconvo.wheel(urls, at: NSEvent.mouseLocation, tools: NSEvent.modifierFlags.contains(.shift))
        return true
    }

    @objc func openWithApp(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(selection, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func openWithOther(_ sender: Any?) {
        if phoneTakes(#selector(openWithOther(_:))) { return }
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Open With"
        guard panel.runModal() == .OK, let app = panel.url else { return }
        NSWorkspace.shared.open(selection, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func openInNewTab(_ sender: Any?) {
        if phoneTakes(#selector(openInNewTab(_:))) { return }
        for item in list.selectedItems where item.isFolder { (NSApp.delegate as? AppDelegate)?.openTab(item.url, beside: self) }
    }

    @objc override func selectAll(_ sender: Any?) {
        if phoneTakes(#selector(selectAll(_:))) { return }
        if list.isGrid { list.grid.selectAll(sender) } else { list.table.selectAll(sender) }
    }

    @objc func find(_ sender: Any?) { window?.makeFirstResponder(host == nil && peer != nil ? paneSearch : searchField) }

    // View options
    @objc func showDetails(_ sender: Any?) { if phoneTakes(#selector(showDetails(_:))) { return }; Settings.shared.viewMode = "details" }
    @objc func showIcons(_ sender: Any?) { if phoneTakes(#selector(showIcons(_:))) { return }; Settings.shared.viewMode = "icons" }
    @objc func toggleView(_ sender: Any?) { if phoneTakes(#selector(toggleView(_:))) { return }; Settings.shared.viewMode = list.isGrid ? "details" : "icons" }
    @objc func togglePreviewPane(_ sender: Any?) { preview.isHidden ? openPreview() : closePreview() }

    private func openPreview() {
        let s = Settings.shared
        // Opened by hand with nothing it would open for by itself: it has to stay open to mean anything.
        if !opensByItself(for: chosenItems) { s.showPreview = true }
        s.previewClosed = false
    }

    private func closePreview() {
        let s = Settings.shared
        s.showPreview = false
        s.previewClosed = true
    }

    @objc func toggleAutoPreview(_ sender: Any?) {
        let s = Settings.shared
        s.autoPreviewMedia.toggle()
        if s.autoPreviewMedia { s.previewClosed = false }   // turning it on is asking for the pane
    }
    @objc func toggleMenuBar(_ sender: Any?) { Settings.shared.showMenuBar.toggle() }
    @objc func toggleHidden(_ sender: Any?) { Settings.shared.showHidden.toggle() }
    @objc func toggleExtensions(_ sender: Any?) { Settings.shared.showExtensions.toggle() }
    @objc func toggleFoldersFirst(_ sender: Any?) { Settings.shared.foldersFirst.toggle() }
    @objc func toggleFolderSizes(_ sender: Any?) { Settings.shared.folderSizes.toggle() }
    @objc func toggleParentRows(_ sender: Any?) { Settings.shared.showParentRows.toggle() }
    @objc func groupNone(_ sender: Any?) { Settings.shared.groupBy = "none" }
    @objc func groupByType(_ sender: Any?) { Settings.shared.groupBy = "type" }
    @objc func groupByDate(_ sender: Any?) { Settings.shared.groupBy = "date" }
    @objc func sortBy(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        let s = Settings.shared
        if s.sortKey == key { s.ascending.toggle() } else { s.sortKey = key; s.ascending = key == "name" || key == "kind" }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if let phone = phoneView, let action = menuItem.action {
            switch action {
            case #selector(goBack(_:)): return phone.canGoBack || !history.isEmpty
            case #selector(goForward(_:)): return !future.isEmpty
            case #selector(goUp(_:)): return phone.canGoUp
            case #selector(refresh(_:)), #selector(newFolder(_:)), #selector(selectAll(_:)): return true
            case #selector(moveToTrash(_:)), #selector(deletePermanently(_:)), #selector(openSelection(_:)),
                 #selector(renameSelection(_:)), #selector(copy(_:)): return true
            default: if Self.fileActions.contains(action) { return false }
            }
        }
        let s = Settings.shared
        switch menuItem.action {
        case #selector(ejectDrive(_:)):
            guard let drive = driveToEject else { menuItem.title = "Eject"; return false }
            menuItem.title = "Eject “\(FileManager.default.displayName(atPath: drive.path))”"
        case #selector(toggleParentRows(_:)): menuItem.state = s.showParentRows ? .on : .off
        case #selector(toggleSideBySide(_:)): menuItem.state = (host ?? self).peer != nil ? .on : .off
        case #selector(goBack(_:)): return !history.isEmpty
        case #selector(goForward(_:)): return !future.isEmpty
        case #selector(goUp(_:)): return folder.map { $0.path != "/" } ?? false
        case #selector(cut(_:)), #selector(copy(_:)), #selector(moveToTrash(_:)), #selector(deletePermanently(_:)),
             #selector(compress(_:)), #selector(openSelection(_:)):
            return !selection.isEmpty
        case #selector(renameSelection(_:)): return list.selectedItems.count == 1
        case #selector(paste(_:)), #selector(pasteIntoSelection(_:)): return Clipboard.canPaste && !searching
        case #selector(newFolder(_:)), #selector(newTextDocument(_:)), #selector(newMarkdown(_:)), #selector(newRichText(_:)), #selector(newHTML(_:)):
            return !searching
        case #selector(showDetails(_:)): menuItem.state = list.isGrid ? .off : .on
        case #selector(showIcons(_:)): menuItem.state = list.isGrid ? .on : .off
        case #selector(togglePreviewPane(_:)): menuItem.state = preview.isHidden ? .off : .on
        case #selector(toggleAutoPreview(_:)): menuItem.state = s.autoPreviewMedia ? .on : .off
        case #selector(toggleMenuBar(_:)): menuItem.state = s.showMenuBar ? .on : .off
        case #selector(toggleHidden(_:)): menuItem.state = s.showHidden ? .on : .off
        case #selector(toggleExtensions(_:)): menuItem.state = s.showExtensions ? .on : .off
        case #selector(toggleFoldersFirst(_:)): menuItem.state = s.foldersFirst ? .on : .off
        case #selector(toggleFolderSizes(_:)): menuItem.state = s.folderSizes ? .on : .off
        case #selector(groupNone(_:)): menuItem.state = s.groupBy == "none" ? .on : .off
        case #selector(groupByType(_:)): menuItem.state = s.groupBy == "type" ? .on : .off
        case #selector(groupByDate(_:)): menuItem.state = s.groupBy == "date" ? .on : .off
        case #selector(sortBy(_:)): menuItem.state = (menuItem.representedObject as? String) == s.sortKey ? .on : .off
        default: break
        }
        return true
    }

    // MARK: Context menu

    func contextMenu(for chosen: [FileItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = true
        func add(_ title: String, _ action: Selector, key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = self
            return item
        }
        func submenu(_ title: String, _ entries: [(String, Selector, Any?)]) {
            let parent = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for (t, a, obj) in entries {
                let i = sub.addItem(withTitle: t, action: a, keyEquivalent: "")
                i.target = self
                i.representedObject = obj
            }
            parent.submenu = sub
        }

        if chosen.isEmpty {
            submenu("View", [("Details", #selector(showDetails(_:)), nil), ("Large icons", #selector(showIcons(_:)), nil)])
            submenu("Sort by", FileList.columns.filter { $0.id != "tags" && $0.id != "compare" && ($0.id != "folder" || searching) }.map { ($0.title, #selector(sortBy(_:)), $0.id) })
            submenu("Group by", [("None", #selector(groupNone(_:)), nil), ("Type", #selector(groupByType(_:)), nil), ("Date modified", #selector(groupByDate(_:)), nil)])
            _ = add("Refresh", #selector(refresh(_:)), key: "r")
            if (host ?? self).peer != nil { _ = add("Compare with the Other Side", #selector(compareFolders(_:))) }
            if let drive = driveToEject { _ = add("Eject “\(FileManager.default.displayName(atPath: drive.path))”", #selector(ejectDrive(_:))) }
            menu.addItem(.separator())
            _ = add("Paste", #selector(paste(_:)), key: "v")
            menu.addItem(.separator())
            submenu("New", [("Folder", #selector(newFolder(_:)), nil), ("Text Document", #selector(newTextDocument(_:)), nil),
                            ("Markdown Document", #selector(newMarkdown(_:)), nil), ("Rich Text Document", #selector(newRichText(_:)), nil),
                            ("Web Page", #selector(newHTML(_:)), nil)])
            menu.addItem(.separator())
            _ = add("Sort Files by Swiping…", #selector(swipeSort(_:)))
            if !Distribution.appStore { _ = add("Clean Up This Folder…", #selector(cleanUpHere(_:))) }
            _ = add("Open in Terminal", #selector(openTerminal(_:)))
            _ = add("Copy Path", #selector(copyPath(_:)))
            _ = add("Pin to Quick access", #selector(pinFolder(_:)))
            menu.addItem(.separator())
            _ = add("Properties", #selector(showProperties(_:)), key: "i")
            return menu
        }

        let open = add("Open", #selector(openSelection(_:)))
        open.attributedTitle = NSAttributedString(string: "Open", attributes: [.font: NSFont.boldSystemFont(ofSize: 13)])
        if chosen.contains(where: \.isFolder) {
            _ = add("Open in New Tab", #selector(openInNewTab(_:)))
            _ = add(host != nil ? "Open on the Left" : peer != nil ? "Open on the Right" : "Open Side by Side", #selector(openBeside(_:)))
        }
        if chosen.count == 2, chosen.allSatisfy(\.isFolder) { _ = add("Compare These Folders", #selector(compareFolders(_:))) }
        if chosen.count == 1, let file = chosen.first, !file.isFolder {
            let apps = NSWorkspace.shared.urlsForApplications(toOpen: file.url).prefix(12)
            let parent = menu.addItem(withTitle: "Open With", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for app in apps {
                let i = sub.addItem(withTitle: FileManager.default.displayName(atPath: app.path), action: #selector(openWithApp(_:)), keyEquivalent: "")
                i.target = self
                i.representedObject = app
                let icon = NSWorkspace.shared.icon(forFile: app.path)
                icon.size = NSSize(width: 16, height: 16)
                i.image = icon
            }
            sub.addItem(.separator())
            let other = sub.addItem(withTitle: "Other…", action: #selector(openWithOther(_:)), keyEquivalent: "")
            other.target = self
            parent.submenu = sub
        }
        menu.addItem(.separator())
        _ = add("Cut", #selector(cut(_:)), key: "x")
        _ = add("Copy", #selector(copy(_:)), key: "c")
        if chosen.count == 1, chosen[0].isFolder { _ = add("Paste into Folder", #selector(pasteIntoSelection(_:))) }
        _ = add("Copy as Path", #selector(copyPath(_:)), key: "c", [.command, .option])
        menu.addItem(.separator())
        if chosen.count == 1 { _ = add("Rename", #selector(renameSelection(_:))) }
        _ = add("Delete", #selector(moveToTrash(_:)), key: "\u{8}")
        menu.addItem(.separator())
        _ = add("Compress to ZIP", #selector(compress(_:)))
        if Elconvo.isInstalled {
            let (formats, tools) = Elconvo.actions(for: chosen.map(\.url))
            func elconvoMenu(_ title: String, _ actions: [ElconvoAction], _ selector: Selector) {
                guard !actions.isEmpty else { return }
                let parent = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
                let sub = NSMenu()
                for a in actions {
                    let i = sub.addItem(withTitle: a.title, action: selector, keyEquivalent: "")
                    i.target = self
                    i.representedObject = a.id
                }
                parent.submenu = sub
            }
            elconvoMenu("Convert with Elconvo", formats, #selector(elconvoConvert(_:)))
            elconvoMenu("Elconvo Tools", tools, #selector(elconvoTool(_:)))
        }
        if Self.elingo != nil, !chosen.isEmpty, chosen.allSatisfy({ $0.url.pathExtension.lowercased() == "pdf" }) {
            _ = add("Translate with Elingo", #selector(translateWithElingo(_:)))
        }
        if chosen.count == 1, chosen[0].isFolder, !Distribution.appStore {
            _ = add("Clean Up “\(chosen[0].name)”…", #selector(cleanUpHere(_:)))
        }
        if chosen.count == 1, chosen[0].isFolder {
            _ = add("Pin to Quick access", #selector(pinFolder(_:)))
            _ = add("Open in Terminal", #selector(openTerminal(_:)))
        }
        if let drive = driveToEject, chosen.count == 1, chosen[0].url.path == drive.path { _ = add("Eject", #selector(ejectDrive(_:))) }
        if !Distribution.appStore, chosen.count == 1, chosen[0].url.pathExtension.lowercased() == "app" {
            _ = add("Uninstall “\(chosen[0].url.deletingPathExtension().lastPathComponent)”…", #selector(uninstallApp(_:)))
        }
        _ = add("Open File Location", #selector(openFileLocation(_:)))
        _ = add("Show in Finder", #selector(showInFinder(_:)))
        menu.addItem(.separator())
        _ = add("Properties", #selector(showProperties(_:)), key: "i")
        return menu
    }

    // MARK: Search

    func controlTextDidChange(_ obj: Notification) {
        if obj.object as? NSSearchField === paneSearch { searchField.stringValue = paneSearch.stringValue }
        else if obj.object as? NSSearchField !== searchField { return }
        searchTimer?.invalidate()
        searchTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.startSearch() }
        }
    }

    func searchFieldDidEndSearching(_ sender: NSSearchField) { if sender.stringValue.isEmpty { closeSearch() } }

    @objc private func filterChanged(_ sender: NSPopUpButton) {
        let value = sender.selectedItem?.representedObject as? String ?? "any"
        switch sender.tag {
        case 0: query.contents = value == "contents"
        case 1: query.kind = value
        case 2: query.date = value
        default: query.size = value
        }
        startSearch()
    }

    private func startSearch() {
        query.text = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        searchRun?.cancel()
        searchRun = nil
        results = []
        guard let folder, query.isActive else {
            if !query.isActive { endSearch(keepBar: !searchBar.isHidden) }
            return
        }
        showSearchBar(true)
        let name = FileManager.default.displayName(atPath: folder.path)
        scopeLabel.stringValue = "Searching “\(name)” and everything inside it…"
        searchNote = ""
        let started = Date()
        searchRun = SearchRun(root: folder, query: query, showHidden: Settings.shared.showHidden, batch: { [weak self] found in
            self?.results += found
            self?.rebuild()
        }, done: { [weak self] limited in
            guard let self else { return }
            let time = String(format: "%.1f", Date().timeIntervalSince(started))
            self.scopeLabel.stringValue = "In “\(name)” and everything inside it · \(self.results.count) found in \(time)s"
            self.searchNote = limited ? " (first \(SearchRun.limit) shown)" : ""
            self.rebuild()
        })
        rebuild()
    }

    private func showSearchBar(_ show: Bool) {
        searchBar.isHidden = !show
        searchBarHeight.constant = show ? 32 : 0
    }

    @objc private func closeSearch() {
        searchField.stringValue = ""
        paneSearch.stringValue = ""
        endSearch()
        rebuild()
        window?.makeFirstResponder(list.focusView)
    }

    private func endSearch(keepBar: Bool = false) {
        searchRun?.cancel()
        searchRun = nil
        results = []
        if !keepBar {
            query = SearchQuery()
            searchField.stringValue = ""
            paneSearch.stringValue = ""
            for case let p as NSPopUpButton in searchBar.arrangedSubviews { p.selectItem(at: 0) }
            showSearchBar(false)
        }
    }

    @objc private func saveSearch() {
        guard let folder, query.isActive else { return }
        let alert = NSAlert()
        alert.messageText = "Save this search"
        alert.informativeText = "It appears under Saved searches in the sidebar and re-runs whenever you open it."
        let field = NSTextField(string: query.text.isEmpty ? "My search" : query.text)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var saved = Settings.shared.savedSearches.filter { $0.name != field.stringValue }
        saved.append(SavedSearch(name: field.stringValue, root: folder.path, query: query.text, contents: query.contents,
                                 kind: query.kind, date: query.date, size: query.size))
        Settings.shared.savedSearches = saved
    }

    func run(_ saved: SavedSearch) {
        navigate(to: URL(fileURLWithPath: saved.root))
        searchField.stringValue = saved.query
        paneSearch.stringValue = saved.query
        query = SearchQuery(text: saved.query, contents: saved.contents, kind: saved.kind, date: saved.date, size: saved.size)
        let values = [saved.contents ? "contents" : "names", saved.kind, saved.date, saved.size]
        for case let p as NSPopUpButton in searchBar.arrangedSubviews {
            if let i = p.itemArray.firstIndex(where: { $0.representedObject as? String == values[p.tag] }) { p.selectItem(at: i) }
        }
        startSearch()
    }

    // MARK: SidebarHost

    func sidebarOpen(_ entry: SidebarEntry, newTab: Bool) {
        if host == nil, peerHasFocus, !newTab, let peer { return peer.sidebarOpen(entry, newTab: false) }   // for the side you're on
        if case .search(let saved) = entry.kind {
            run(saved)
            return
        }
        if case .phone(let id) = entry.kind {
            let url = Self.phoneURL(id)
            if newTab { (NSApp.delegate as? AppDelegate)?.openTab(url, beside: self) } else { navigate(to: url) }
            return
        }
        guard let url = entry.url else { return }
        if newTab { (NSApp.delegate as? AppDelegate)?.openTab(url, beside: self) } else { navigate(to: url) }
    }

    // MARK: A phone in this tab

    static let phoneScheme = "elxphone"
    static func phoneURL(_ id: UInt64) -> URL { URL(string: "\(phoneScheme)://\(id)")! }

    /// Commands that act on files in the folder list, which is hidden while a phone shows.
    private static let fileActions: Set<Selector> = [
        #selector(openSelection(_:)), #selector(cut(_:)), #selector(copy(_:)), #selector(paste(_:)), #selector(pasteIntoSelection(_:)),
        #selector(copyPath(_:)), #selector(renameSelection(_:)), #selector(moveToTrash(_:)), #selector(deletePermanently(_:)),
        #selector(newFolder(_:)), #selector(newTextDocument(_:)), #selector(newMarkdown(_:)), #selector(newRichText(_:)), #selector(newHTML(_:)),
        #selector(compress(_:)), #selector(swipeSort(_:)), #selector(openTerminal(_:)), #selector(pinFolder(_:)), #selector(showProperties(_:)),
        #selector(openFileLocation(_:)), #selector(cleanUpHere(_:)), #selector(uninstallApp(_:)), #selector(showInFinder(_:)),
        #selector(translateWithElingo(_:)), #selector(openWithOther(_:)), #selector(openInNewTab(_:)), #selector(compareFolders(_:)),
        #selector(toggleSideBySide(_:)), #selector(openBeside(_:)), #selector(toggleView(_:)), #selector(showDetails(_:)), #selector(showIcons(_:)),
        #selector(elconvoConvert(_:)), #selector(elconvoTool(_:)), #selector(openWithApp(_:)), #selector(ejectDrive(_:)),
    ]

    /// While a phone shows, file commands go to it, or do nothing: they'd act on the hidden folder list.
    private func phoneTakes(_ action: Selector) -> Bool {
        guard let phone = phoneView else { return false }
        switch action {
        case #selector(moveToTrash(_:)), #selector(deletePermanently(_:)): phone.deleteSelection()
        case #selector(newFolder(_:)): phone.newFolder()
        case #selector(openSelection(_:)): phone.openSelected()
        case #selector(renameSelection(_:)): phone.renameSelected()
        case #selector(selectAll(_:)): phone.selectAll()
        case #selector(copy(_:)): phone.copyToMac()
        default: NSSound.beep()
        }
        return true
    }

    func showPhone(_ id: UInt64, record: Bool = true) {
        let url = Self.phoneURL(id)
        if phoneURL == url { return }
        guard let info = PhoneWatcher.shared.devices.first(where: { $0.id == id }) ?? MTPDeviceInfo.scan().first(where: { $0.id == id }) else {
            showError("That phone isn't plugged in any more.")
            return
        }
        if record, let location, location != url {
            history.append(location)
            future.removeAll()
        }
        hidePhone()
        endSearch()
        let phone = PhoneView(info)
        phoneView = phone
        phoneURL = url
        phone.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(phone)
        // In place of the file list and preview; the sidebar stays (it's frame-based, so follow its edge).
        let besideSidebar = host == nil && !sidebar.scroll.isHidden
        NSLayoutConstraint.activate([
            host == nil ? phone.topAnchor.constraint(equalTo: toolsBar.bottomAnchor) : phone.topAnchor.constraint(equalTo: split.topAnchor),
            besideSidebar ? phone.leadingAnchor.constraint(equalTo: sidebar.scroll.trailingAnchor, constant: 1)
                          : phone.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            phone.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            phone.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
        ])
        for v in [searchBar, list.scroll, preview, status, previewOpener] as [NSView] { v.isHidden = true }
        watcher = nil
        phone.onChange = { [weak self] path in
            guard let self else { return }
            self.address.show(nil, title: path)
            self.paneAddress.show(nil, title: path)
            (self.host ?? self).updateTitle()
        }
        address.show(nil, title: info.name)
        paneAddress.show(nil, title: info.name)
        (host ?? self).sidebar.highlight(nil)
        if host == nil { window?.representedURL = nil }
        updateTitle()
        phone.focus()
    }

    /// Back to the folder list.
    private func hidePhone() {
        guard let phone = phoneView else { return }
        phone.close()
        phone.removeFromSuperview()
        phoneView = nil
        phoneURL = nil
        for v in [list.scroll, status] as [NSView] { v.isHidden = false }
        searchBar.isHidden = !searching
        updatePreview()   // also decides whether the preview tab shows
    }

    // MARK: Status bar

    private func updateStatus() {
        let shown = list.items
        var parts: [String] = []
        parts.append(searching ? "\(shown.count) found\(searchNote)" : "\(shown.count) item\(shown.count == 1 ? "" : "s")")
        let chosen = list.selectedItems
        if !chosen.isEmpty {
            let bytes = chosen.compactMap { $0.isFolder ? FolderSizes.shared.cached($0.url) : $0.size }.reduce(0, +)
            parts.append("\(chosen.count) selected" + (bytes > 0 ? " (\(Format.size(bytes)))" : ""))
        }
        if let folder, let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
            parts.append("\(Format.size(free)) free")
        }
        status.stringValue = parts.joined(separator: "   ·   ")
    }

    // MARK: Work and errors

    /// Copies or moves with the progress window; the list refreshes and selects what arrived.
    private func transfer(_ urls: [URL], into destination: URL, move: Bool) {
        do {
            let plan = try FileOps.plan(urls, into: destination, move: move)
            guard !plan.isEmpty else { return }
            let what = plan.count == 1 ? "“\(plan[0].from.lastPathComponent)”" : "\(plan.count) items"
            let job = Transfer(title: "\(move ? "Moving" : "Copying") \(what) to “\(destination.lastPathComponent)”", plan: plan, move: move)
            Transfers.start(job) { [weak self] result in
                if !result.errors.isEmpty { self?.showError(result.errors.prefix(8).joined(separator: "\n")) }
                self?.pendingSelection = Set(result.made)
                self?.reload()
            }
        } catch { showError(error.localizedDescription) }
    }

    /// Runs a file operation off the main thread, then refreshes and selects what it produced.
    private func perform(_ verb: String, _ count: Int, _ work: @escaping () throws -> [URL]) {
        status.stringValue = "\(verb) \(count) item\(count == 1 ? "" : "s")…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try work() }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    switch result {
                    case .success(let made): self.pendingSelection = Set(made)
                    case .failure(let error): self.showError(error.localizedDescription)
                    }
                    self.reload()
                }
            }
        }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.alertStyle = .warning
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    // MARK: Quick Look (Space)

    func togglePreviewPanel() {
        let panel = QLPreviewPanel.shared()!
        if panel.isVisible { panel.orderOut(nil) } else { panel.makeKeyAndOrderFront(nil) }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { list.selectedItems.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        list.selectedItems[index].url as NSURL
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        // Arrow keys move through the list while the preview is open.
        if event.type == .keyDown { list.focusView.keyDown(with: event); return true }
        return false
    }
}

/// Explorer's classic in-window menu bar: File, Edit, View, Go, Window, opening the same menus as the
/// macOS menu bar (same items, same shortcuts, same enabled/disabled state).
@MainActor
final class WindowMenuBar: NSView {
    private let stack = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.topAnchor.constraint(equalTo: topAnchor),
                                     stack.bottomAnchor.constraint(equalTo: bottomAnchor)])
        // Every top-level menu except the app's own (About, Quit), which macOS keeps for itself.
        for item in (NSApp.mainMenu?.items ?? []).dropFirst() {
            guard let menu = item.submenu else { continue }
            let button = NSButton(title: menu.title, target: self, action: #selector(open(_:)))
            button.isBordered = false
            button.font = .systemFont(ofSize: 13)
            button.contentTintColor = .labelColor
            button.setButtonType(.momentaryChange)
            stack.addArrangedSubview(button)
            button.identifier = NSUserInterfaceItemIdentifier(menu.title)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    @objc private func open(_ sender: NSButton) {
        guard let title = sender.identifier?.rawValue,
              let menu = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == title })?.submenu else { return }
        let below = NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 4 : -4)
        menu.popUp(positioning: nil, at: below, in: sender)
    }
}
