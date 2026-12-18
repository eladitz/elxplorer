// The app: menus and shortcuts, windows and tabs, session restore, and becoming the default folder viewer.

import AppKit
import SceneKit

/// Built for the Mac App Store (`./build.sh appstore`): sandboxed, and the Store does the updating.
enum Distribution {
    #if APPSTORE
    static let appStore = true
    #else
    static let appStore = false
    #endif
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let bundleID = "com.itzkin.elxplorer"
    private var launchedWithFiles = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = true
        buildMenus()
        if let i = CommandLine.arguments.firstIndex(of: "--tour"), i + 1 < CommandLine.arguments.count {
            Tour.run(URL(fileURLWithPath: CommandLine.arguments[i + 1]))
            return
        }
        // Development aid: `--snapshot out.png [folder] [search text]` draws one window to an image and quits;
        // `--snapshot-drive out.png /Volumes/X` does the same for a drive's More Info window.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot-drive"), i + 2 < args.count {
            DriveWindow.show(URL(fileURLWithPath: args[i + 2]))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if let frame = NSApp.windows.first(where: { $0.isVisible })?.contentView?.superview,
                   let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                    frame.cacheDisplay(in: frame.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                }
                exit(0)
            }
            return
        }
        // `--snapshot-mail out.png mailbox [row]`: opens the mailbox, selects that row (newest first) and draws the window,
        // plus the message itself as out.png.message.png (a window snapshot can't capture it).
        if let i = args.firstIndex(of: "--snapshot-mail"), i + 2 < args.count {
            let row = i + 3 < args.count ? Int(args[i + 3]) ?? 0 : 0
            MailReader.snapshotDone = { reader in
                reader.select(row: row)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    if let frame = reader.window?.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                        frame.cacheDisplay(in: frame.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                    }
                    reader.snapshotMessage { image in
                        if let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1] + ".message.png"))
                        }
                        exit(0)
                    }
                }
            }
            MailReader.show(URL(fileURLWithPath: args[i + 2]))
            return
        }
        // `--snapshot-phone-clean out.png`: Clean Up for the first phone, after the scan, one picture per tab
        // (out.png-0.png …). Only looks: nothing on the phone is changed.
        if let i = args.firstIndex(of: "--snapshot-phone-clean"), i + 1 < args.count {
            func draw(_ window: NSWindow?, _ path: String) {
                guard let frame = window?.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
                frame.cacheDisplay(in: frame.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            PhoneCleaner.snapshotDone = { c in
                for tab in 0..<5 { c.showTab(tab); draw(c.window, args[i + 1] + "-\(tab).png") }
                exit(0)
            }
            let browser = newWindow(Home.url)
            browser.cleanUpPhone(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 600) {
                draw(NSApp.windows.first { $0.title.hasPrefix("Clean Up") } ?? browser.window, args[i + 1] + "-timeout.png")
                exit(0)
            }
            return
        }
        // `--snapshot-phone-demo out.png`: Clean Up with made-up phone contents: By App, WhatsApp, WhatsApp Video.
        if let i = args.firstIndex(of: "--snapshot-phone-demo"), i + 1 < args.count {
            var items: [PhoneItem] = []
            var h: UInt32 = 1
            func add(_ path: String, _ name: String, _ size: Int64, _ n: Int) {
                for k in 0..<n {
                    let o = MTPObject(handle: h, storage: 1, parent: 0, name: n == 1 ? name : name.replacingOccurrences(of: ".", with: "-\(k).", options: .backwards),
                                      size: UInt64(size), format: 0, modified: Date(timeIntervalSince1970: 1_760_000_000 + Double(k) * 86_400))
                    items.append(PhoneItem(object: o, path: path, why: PhoneScan.describe(o, path: path)))
                    h += 1
                }
            }
            add("Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Video", "VID-20261101-WA.mp4", 48_000_000, 220)
            add("Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Images", "IMG-20261101-WA.jpg", 260_000, 3100)
            add("Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Video/Sent", "VID-20261101-WA.mp4", 30_000_000, 60)
            add("Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Voice Notes/202644", "PTT-20261101-WA.opus", 90_000, 900)
            add("Android/media/com.whatsapp/WhatsApp/Media/.Statuses", "status.mp4", 9_000_000, 40)
            add("Android/media/com.whatsapp/WhatsApp/Databases", "msgstore.db.crypt14", 900_000_000, 1)
            add("DCIM/Camera", "PXL_20261101.mp4", 350_000_000, 70)
            add("DCIM/Camera", "PXL_20261101.jpg", 3_500_000, 2400)
            add("Pictures/Screenshots", "Screenshot_20261101.png", 900_000, 800)
            add("Android/media/org.telegram.messenger/Telegram/Telegram Video", "video.mp4", 25_000_000, 80)
            add("Download", "file.pdf", 2_000_000, 150)
            let c = PhoneCleaner.demo(items)
            func draw(_ path: String) {
                guard let frame = c.window?.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
                frame.cacheDisplay(in: frame.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if ProcessInfo.processInfo.environment["ELX_LAYOUT"] != nil, let content = c.window?.contentView {
                    print("content", content.frame, "window", c.window!.frame)
                    for v in content.subviews { print(type(of: v), v.frame, "ambiguous:", v.hasAmbiguousLayout)
                        for c in v.constraintsAffectingLayout(for: .vertical) { print("   ", c) } }
                }
                draw(args[i + 1] + "-apps.png")
                c.drillInto(["WhatsApp"]); c.window?.displayIfNeeded()
                draw(args[i + 1] + "-whatsapp.png")
                c.drillInto(["WhatsApp", "WhatsApp Video"]); c.window?.displayIfNeeded()
                draw(args[i + 1] + "-files.png")
                exit(0)
            }
            return
        }
        // `--test-phone-owner`: prints how Clean Up groups typical phone paths by app (no phone needed).
        if args.contains("--test-phone-owner") {
            for (path, name) in [("Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Video", "VID-1.mp4"),
                                 ("Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Images/Sent", "IMG-1.jpg"),
                                 ("Android/media/com.whatsapp/WhatsApp/Media/.Statuses", "a.jpg"),
                                 ("Android/media/com.whatsapp/WhatsApp/Databases", "msgstore.db.crypt14"),
                                 ("Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Voice Notes/202449", "PTT-1.opus"),
                                 ("WhatsApp/Media/WhatsApp Documents", "x.pdf"),
                                 ("Android/media/org.telegram.messenger/Telegram/Telegram Video", "v.mp4"),
                                 ("DCIM/Camera", "PXL_1.jpg"), ("DCIM/Camera", "PXL_2.mp4"), ("Pictures/Screenshots", "s.png"),
                                 ("Download", "a.pdf"), ("Pictures/Instagram", "i.jpg"), ("Movies", "m.mp4"), ("", "loose.txt"),
                                 ("Android/obb/com.game.big", "main.obb"), ("Recordings", "r.m4a")] {
                let o = MTPObject(handle: 1, storage: 1, parent: 0, name: name, size: 1, format: 0, modified: nil)
                let r = PhoneScan.owner(PhoneItem(object: o, path: path, why: ""))
                print("\(path.isEmpty ? "(top)" : path)/\(name)  →  \(r.app) › \(r.part)")
            }
            exit(0)
        }
        // `--snapshot-copy out.png`: a window whose folder a (made-up) phone copy is going into, for the bottom bar.
        if let i = args.firstIndex(of: "--snapshot-copy"), i + 1 < args.count {
            let browser = newWindow(Home.url)
            browser.window?.setContentSize(NSSize(width: 1100, height: 500))
            let job = CopyJob(source: "Pixel 7", destination: Home.url, verb: "Copying", cancel: {})
            job.add(files: 340, bytes: 8_400_000_000)
            for _ in 0..<12 { job.fileDone() }
            job.skipped(900_000_000)
            job.progress(300_000_000)
            job.starting("PXL_20261204_181203.mp4")
            CopyJobs.begin(job)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if let frame = browser.window?.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                    frame.cacheDisplay(in: frame.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                }
                exit(0)
            }
            return
        }
        // `--snapshot-tools out.png`: a window with the Tools drawer open.
        if let i = args.firstIndex(of: "--snapshot-tools"), i + 1 < args.count {
            let browser = newWindow(Home.url)
            browser.window?.setContentSize(NSSize(width: 1100, height: 760))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if let frame = browser.window?.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                    frame.cacheDisplay(in: frame.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                }
                exit(0)
            }
            return
        }
        // `--snapshot-phone out.png [Folder/Sub]`: a window showing the first plugged-in phone, opened at that folder.
        if let i = args.firstIndex(of: "--snapshot-phone"), i + 1 < args.count {
            PhoneView.snapshotWalk = i + 2 < args.count ? args[i + 2].split(separator: "/").map(String.init) : []
            PhoneView.snapshotDone = { w in
                if let frame = w.window?.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                    frame.cacheDisplay(in: frame.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                }
                exit(0)
            }
            guard let phone = PhoneWatcher.shared.devices.first else { print("no phone"); exit(1) }
            let browser = newWindow(Home.url)
            browser.showPhone(phone.id)
            browser.window?.makeKeyAndOrderFront(nil)
            // If the phone never answers (another app holds it), draw what's showing anyway.
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
                if let frame = browser.window?.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                    frame.cacheDisplay(in: frame.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                }
                exit(0)
            }
            return
        }
        // `--snapshot-uninstall out.png [App name]`: the Uninstall Apps window, and that app's review sheet
        // (out.png.review.png). Nothing is quit or moved.
        if let i = args.firstIndex(of: "--snapshot-uninstall"), i + 1 < args.count {
            Uninstaller.snapshotting = true
            let name = i + 2 < args.count ? args[i + 2] : nil
            Uninstaller.show(uninstalling: name.flatMap { n in Uninstall.scan().first { $0.name == n }?.url })
            func draw(_ window: NSWindow?, _ path: String) {
                guard let frame = window?.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
                frame.cacheDisplay(in: frame.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                let main = Uninstaller.shared?.window
                draw(main, args[i + 1])
                if let sheet = main?.attachedSheet { draw(sheet, args[i + 1] + ".review.png") }
                exit(0)
            }
            return
        }
        // `--snapshot-cleanup out.png folder [0|1|2]`: scans the folder, shows that list (biggest, duplicates, junk),
        // selects the first file and draws the window. Nothing is moved.
        if let i = args.firstIndex(of: "--snapshot-cleanup"), i + 2 < args.count {
            let tab = i + 3 < args.count ? Int(args[i + 3]) ?? 0 : 0
            Cleaner.snapshotDone = {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    guard let w = Cleaner.shared?.window else { exit(1) }
                    if let tabs = w.contentView?.subviews.compactMap({ $0 as? NSSegmentedControl }).first {
                        tabs.selectedSegment = tab
                        _ = tabs.sendAction(tabs.action, to: tabs.target)
                    }
                    if let o = w.contentView?.subviews.compactMap({ ($0 as? NSScrollView)?.documentView as? NSOutlineView }).first {
                        o.selectRowIndexes([tab == 1 ? 1 : 0], byExtendingSelection: false)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        if let frame = w.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                            frame.cacheDisplay(in: frame.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                        }
                        exit(0)
                    }
                }
            }
            Cleaner.show(URL(fileURLWithPath: args[i + 2]))
            return
        }
        if args.contains("--test-click-rename") { ClickRenameTest.run(newWindow); return }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let folder = i + 2 < args.count ? URL(fileURLWithPath: args[i + 2]) : Home.url
            let browser = newWindow(folder)
            if i + 3 < args.count { browser.searchField.stringValue = args[i + 3]; browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.searchField)) }
            // ELX_SELECT="a.jpg,b.jpg": select these (in this order) before drawing.
            if let names = ProcessInfo.processInfo.environment["ELX_SELECT"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    for name in names.split(separator: ",") {
                        browser.list.select(Set(browser.list.selectedItems.map(\.url) + [folder.appendingPathComponent(String(name))]))
                        browser.selectionChanged()
                    }
                }
            }
            // ELX_RIGHT=folder: side by side with that folder; ELX_COMPARE=1: compare the two; ELX_DETAILS=1: its details window too.
            if let right = ProcessInfo.processInfo.environment["ELX_RIGHT"] {
                browser.showBeside(URL(fileURLWithPath: right))
                if ProcessInfo.processInfo.environment["ELX_COMPARE"] != nil { browser.compareFolders(nil) }
            }
            // ELX_SORT=n: open Sort Files, keep the first n cards, and draw it to out.png.sort.png.
            if let n = ProcessInfo.processInfo.environment["ELX_SORT"].flatMap(Int.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { browser.swipeSort(nil); SwipeSorter.debugKeep(n); if ProcessInfo.processInfo.environment["ELX_SORT_TRASH"] != nil { SwipeSorter.debugTrashAndUndo() }; if let to = ProcessInfo.processInfo.environment["ELX_SORT_MOVE"] { SwipeSorter.debugMoveAndUndo(URL(fileURLWithPath: to)) }; if ProcessInfo.processInfo.environment["ELX_SORT_SCROLL"] != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { SwipeSorter.debugScroll() } } }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                    if let w = NSApp.windows.first(where: { $0.title.hasPrefix("Sort") }), let frame = w.contentView?.superview,
                       let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                        frame.cacheDisplay(in: frame.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1] + ".sort.png"))
                    }
                    // SceneKit draws with Metal, which the capture above misses: grab any 3D view on its own.
                    func scn(_ v: NSView) -> SCNView? { (v as? SCNView) ?? v.subviews.lazy.compactMap(scn).first }
                    if let w = NSApp.windows.first(where: { $0.title.hasPrefix("Sort") }), let root = w.contentView, let view = scn(root),
                       let tiff = view.snapshot().tiffRepresentation {
                        try? NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1] + ".3d.png"))
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if ProcessInfo.processInfo.environment["ELX_DETAILS"] != nil {
                    browser.compareDetails()
                    if let w = NSApp.windows.first(where: { $0.title.hasPrefix("Compare:") }), let frame = w.contentView?.superview,
                       let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                        frame.cacheDisplay(in: frame.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1] + ".details.png"))
                    }
                }
                if ProcessInfo.processInfo.environment["ELX_DEBUG"] != nil, let split = browser.window?.contentView?.subviews.compactMap({ $0 as? NSSplitView }).first {
                    print("split", split.bounds.width, split.subviews.map { "\($0.isHidden ? "hidden " : "")\(Int($0.frame.minX))+\(Int($0.frame.width))" })
                }
                if let frame = browser.window?.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                    frame.cacheDisplay(in: frame.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                }
                exit(0)
            }
            return
        }
        Donation.usageLine = { "You've used it on \($0) different days so far." }
        Donation.start()
        QuickShare.shared.start()   // Android phones can send here by Quick Share while Elxplorer runs
        _ = PhoneWatcher.shared
        #if APPSTORE
        DiskAccess.restore()
        if DiskAccess.needed { DiskAccess.ask(first: true) }
        #else
        Updater.start()   // the App Store does the updating there
        #endif
        guard !launchedWithFiles else { return }
        // Bring back the tabs from last time; otherwise start at home.
        let session = Settings.shared.lastSession.filter { FileManager.default.fileExists(atPath: $0.path) }
        let first = newWindow(session.first ?? Home.url)
        for url in session.dropFirst() { openTab(url, beside: first, focus: false) }
        first.window?.makeKeyAndOrderFront(nil)
        if !Distribution.appStore { FullDiskAccess.offerIfNeeded() }
    }

    // A "use" is a day Elxplorer was in front.
    func applicationDidBecomeActive(_ notification: Notification) { Donation.recordDay() }

    func applicationWillTerminate(_ notification: Notification) {
        guard !Tour.active else { return }   // a tour leaves your saved tabs alone
        // Tabs in on-screen order, so they come back the same way.
        let windows = NSApp.orderedWindows.compactMap { $0.windowController as? Browser }
        var seen = Set<ObjectIdentifier>()
        var ordered: [URL] = []
        for browser in windows {
            for tab in browser.window?.tabbedWindows ?? [browser.window].compactMap({ $0 }) {
                guard let b = tab.windowController as? Browser, seen.insert(ObjectIdentifier(b)).inserted, let url = b.folder else { continue }
                ordered.append(url)
                if let side = b.peer?.folder { ordered.append(side) }   // the right side comes back as the next tab
            }
        }
        Settings.shared.lastSession = ordered
    }

    /// Quitting mid-copy would leave half a folder behind, so it asks, and cleans up if you go ahead.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Transfers.isBusy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Files are still being copied"
        alert.informativeText = "If you quit now, the copy stops and the item in progress is removed from the destination. Everything already finished stays."
        alert.addButton(withTitle: "Keep Copying")
        alert.addButton(withTitle: "Stop and Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        Transfers.stopAllAndWait()
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { newWindow(Home.url).window?.makeKeyAndOrderFront(nil) }
        return true
    }

    /// Folders opened from the Dock, other apps or "Show in Finder" (when Elxplorer is the default viewer).
    /// A file means "show me this file": its folder opens with it selected.
    func application(_ application: NSApplication, open urls: [URL]) {
        launchedWithFiles = true
        if NSApp.windows.isEmpty { buildMenus() }
        for url in urls { reveal(url) }
    }

    /// Reuses a tab already showing that folder instead of piling up new ones.
    func reveal(_ url: URL) {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        let folder = isDir.boolValue ? url : url.deletingLastPathComponent()
        if let existing = Browser.all.first(where: { $0.folder?.canonicalPath == folder.canonicalPath }) {
            existing.window?.makeKeyAndOrderFront(nil)
            if !isDir.boolValue { existing.navigate(to: url, record: false) }
        } else if let current = activeBrowser {
            openTab(url, beside: current)
        } else {
            newWindow(url).window?.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    var activeBrowser: Browser? {
        ((NSApp.keyWindow?.windowController as? Browser) ?? (NSApp.mainWindow?.windowController as? Browser) ?? Browser.all.last)?.focused
    }

    @discardableResult
    func newWindow(_ url: URL) -> Browser {
        let browser = Browser(url: url)
        browser.window?.tabbingMode = .disallowed   // a real new window, not a tab of the frontmost one
        browser.placeOnPointerScreen()
        browser.window?.makeKeyAndOrderFront(nil)
        browser.window?.tabbingMode = .preferred
        return browser
    }

    func openTab(_ url: URL, beside: Browser, focus: Bool = true) {
        let browser = Browser(url: url)
        guard let window = browser.window, let host = beside.window else { return }
        host.addTabbedWindow(window, ordered: .above)
        if focus { window.makeKeyAndOrderFront(nil) }
    }

    // MARK: Menu actions handled at app level

    @objc func newWindowAction(_ sender: Any?) {
        newWindow(activeBrowser?.folder ?? Home.url)
    }

    @objc func newTabAction(_ sender: Any?) {
        let url = activeBrowser?.folder ?? Home.url
        if let current = activeBrowser { openTab(url, beside: current) } else { newWindow(url) }
    }

    @objc func goToFolder(_ sender: Any?) {
        if let b = activeBrowser { b.window?.makeKeyAndOrderFront(nil); b.editAddress(nil) }
    }

    /// Other apps' "Show in Finder" comes here. macOS keeps plain "open this folder" with Finder: it refuses
    /// (paramErr) to change the handler for public.folder, so there's no point asking for it.
    @objc func makeDefault(_ sender: Any?) {
        runDefaults(["write", "-g", "NSFileViewer", "-string", Self.bundleID])
        let alert = NSAlert()
        alert.messageText = "Elxplorer is now your default file browser"
        alert.informativeText = "“Show in Finder” in other apps (like Chrome's “Show in Finder” for a download) now opens Elxplorer. Apps that are already running pick this up after they restart. macOS doesn't let any app replace Finder for plainly opening a folder, so those, the desktop and the Trash stay with Finder. Undo it any time from the Elxplorer menu."
        alert.runModal()
    }

    /// A menu entry that isn't there in this build (nil already means a separator in `menu`).
    static let leftOut = -99
    static var omitted: NSMenuItem { let i = NSMenuItem(); i.tag = leftOut; return i }

    @objc func website(_ sender: Any?) { NSWorkspace.shared.open(URL(string: "https://ai.itzkin.com/elxplorer")!) }
    @objc func grantAccess(_ sender: Any?) {
        if Distribution.appStore { DiskAccess.ask(URL(fileURLWithPath: "/Volumes")) } else { FullDiskAccess.ask(fromMenu: true) }
    }
    @objc func donate(_ sender: Any?) { NSWorkspace.shared.open(Donation.page) }
    @objc func uninstallApps(_ sender: Any?) { Uninstaller.show() }
    @objc func cleanUp(_ sender: Any?) { Cleaner.show() }
    @objc func openMailbox(_ sender: Any?) { MailReader.choose() }
    @objc func toggleQuickShare(_ sender: Any?) {
        QuickShare.shared.enabled.toggle()
        let on = QuickShare.shared.enabled
        for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] {
            for item in menu.items where item.action == #selector(toggleQuickShare(_:)) { item.state = on ? .on : .off }
        }
        NotificationCenter.default.post(name: Tools.changed, object: nil)
    }
    @objc func checkForUpdates(_ sender: Any?) { Task { await Updater.check(manual: true) } }

    @objc func restoreFinder(_ sender: Any?) {
        runDefaults(["delete", "-g", "NSFileViewer"])
        let alert = NSAlert()
        alert.messageText = "Finder is the default again"
        alert.runModal()
    }

    private func runDefaults(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }

    // MARK: Menus (every shortcut can be changed in System Settings ▸ Keyboard ▸ Keyboard Shortcuts ▸ App Shortcuts)

    private func buildMenus() {
        let main = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem?]) -> NSMenu {
            let m = NSMenu(title: title)
            for item in items where item?.tag != Self.leftOut { m.addItem(item ?? .separator()) }
            let holder = NSMenuItem()
            holder.submenu = m
            main.addItem(holder)
            return m
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil, tag: Any? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            i.representedObject = tag
            return i
        }
        let f2 = String(UnicodeScalar(NSF2FunctionKey)!)
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let backspace = "\u{8}"

        _ = menu("Elxplorer", [
            item("About Elxplorer", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            nil,
            // Sandboxed apps can't change which app reveals files, nor check GitHub for updates.
            Distribution.appStore ? Self.omitted : item("Make Elxplorer the Default File Browser", #selector(makeDefault(_:)), target: self),
            Distribution.appStore ? Self.omitted : item("Restore Finder as Default", #selector(restoreFinder(_:)), target: self),
            Distribution.appStore ? Self.omitted : NSMenuItem.separator(),
            item("Elxplorer Website", #selector(website(_:)), target: self),
            Distribution.appStore ? Self.omitted : item("Check for Updates…", #selector(checkForUpdates(_:)), target: self),
            Donation.enabled ? item("Support Elxplorer on Ko-fi…", #selector(donate(_:)), target: self) : Self.omitted,
            item(Distribution.appStore ? "Allow Access to Another Drive…" : "Grant Full Disk Access…", #selector(grantAccess(_:)), target: self),
            nil,
            item("Hide Elxplorer", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            nil,
            item("Quit Elxplorer", #selector(NSApplication.terminate(_:)), "q"),
        ])
        _ = menu("File", [
            item("New Window", #selector(newWindowAction(_:)), "n", target: self),
            item("New Tab", #selector(newTabAction(_:)), "t", target: self),
            item("New Folder", #selector(Browser.newFolder(_:)), "n", [.command, .shift]),
            item("New Text Document", #selector(Browser.newTextDocument(_:)), "n", [.command, .option]),
            nil,
            item("Open", #selector(Browser.openSelection(_:)), down),
            item("Open in New Tab", #selector(Browser.openInNewTab(_:)), ""),
            item("Open Mailbox…", #selector(openMailbox(_:)), "m", [.command, .shift], target: self),
            { let i = item("Receive from Phones (Quick Share)", #selector(toggleQuickShare(_:)), "", target: self)
              i.state = QuickShare.shared.enabled ? .on : .off
              return i }(),
            item("Close Tab", #selector(Browser.performClose(_:)), "w"),
            nil,
            item("Rename", #selector(Browser.renameSelection(_:)), f2, []),
            item("Move to Trash", #selector(Browser.moveToTrash(_:)), backspace),
            item("Delete Permanently…", #selector(Browser.deletePermanently(_:)), backspace, [.command, .option]),
            nil,
            item("Compress to ZIP", #selector(Browser.compress(_:)), ""),
            item("Eject", #selector(Browser.ejectDrive(_:)), "e"),
            item("Open in Terminal", #selector(Browser.openTerminal(_:)), "t", [.command, .option]),
            item("Pin to Quick access", #selector(Browser.pinFolder(_:)), "p", [.command, .control]),
            item("Show in Finder", #selector(Browser.showInFinder(_:)), "r", [.command, .option]),
            nil,
            // Sandboxed, it can't touch other apps' files.
            Distribution.appStore ? Self.omitted : item("Uninstall Apps…", #selector(uninstallApps(_:)), "u", [.command, .shift], target: self),
            Distribution.appStore ? Self.omitted : item("Clean Up Drive…", #selector(cleanUp(_:)), "j", [.command, .shift], target: self),
            Distribution.appStore ? Self.omitted : NSMenuItem.separator(),
            item("Properties", #selector(Browser.showProperties(_:)), "i"),
        ])
        _ = menu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            nil,
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Copy as Path", #selector(Browser.copyPath(_:)), "c", [.command, .option]),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            nil,
            item("Search", #selector(Browser.find(_:)), "f"),
        ])
        let groupMenu = NSMenu(title: "Group by")
        groupMenu.addItem(item("None", #selector(Browser.groupNone(_:))))
        groupMenu.addItem(item("Type", #selector(Browser.groupByType(_:))))
        groupMenu.addItem(item("Date modified", #selector(Browser.groupByDate(_:))))
        let group = item("Group by", nil)
        group.submenu = groupMenu
        let sortMenu = NSMenu(title: "Sort by")
        for c in FileList.columns where c.id != "tags" && c.id != "compare" { sortMenu.addItem(item(c.title, #selector(Browser.sortBy(_:)), tag: c.id)) }
        let sort = item("Sort by", nil)
        sort.submenu = sortMenu
        _ = menu("View", [
            item("Details", #selector(Browser.showDetails(_:)), "1"),
            item("Large Icons", #selector(Browser.showIcons(_:)), "2"),
            nil,
            sort, group,
            item("Folders First", #selector(Browser.toggleFoldersFirst(_:))),
            item("Folder Sizes", #selector(Browser.toggleFolderSizes(_:))),
            item("Show ~ and .. Folders", #selector(Browser.toggleParentRows(_:))),
            nil,
            item("Side by Side", #selector(Browser.toggleSideBySide(_:)), "\\"),
            item("Compare Folders", #selector(Browser.compareFolders(_:)), "c", [.command, .shift]),
            item("Sort Files by Swiping…", #selector(Browser.swipeSort(_:)), "k", [.command, .shift]),
            nil,
            item("Preview Pane", #selector(Browser.togglePreviewPane(_:)), "p", [.command, .option]),
            item("Auto Preview (pictures, video, PDF, text, 3D)", #selector(Browser.toggleAutoPreview(_:))),
            item("Menu Bar in Window", #selector(Browser.toggleMenuBar(_:))),
            item("Hidden Files", #selector(Browser.toggleHidden(_:)), ".", [.command, .shift]),
            item("File Name Extensions", #selector(Browser.toggleExtensions(_:))),
            nil,
            item("Refresh", #selector(Browser.refresh(_:)), "r"),
            nil,
            item("Customize Toolbar…", #selector(NSWindow.runToolbarCustomizationPalette(_:))),
        ])
        _ = menu("Go", [
            item("Back", #selector(Browser.goBack(_:)), "["),
            item("Forward", #selector(Browser.goForward(_:)), "]"),
            item("Up", #selector(Browser.goUp(_:)), up),
            nil,
            item("Go to Folder…", #selector(goToFolder(_:)), "l", target: self),
            item("Go to Folder…", #selector(goToFolder(_:)), "g", [.command, .shift], target: self),
            nil,
            item("Home", #selector(Browser.goHome(_:)), "h", [.command, .shift]),
            item("Desktop", #selector(Browser.goDesktop(_:)), "d", [.command, .shift]),
            item("Documents", #selector(Browser.goDocuments(_:)), "o", [.command, .shift]),
            item("Downloads", #selector(Browser.goDownloads(_:)), "l", [.command, .option]),
            item("Applications", #selector(Browser.goApplications(_:)), "a", [.command, .shift]),
        ]).items.filter { $0.keyEquivalent == "g" }.forEach { $0.isAlternate = false; $0.isHidden = true }
        let toolsHolder = NSMenuItem()
        toolsHolder.submenu = Tools.menu()
        main.addItem(toolsHolder)
        let windowMenu = menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            nil,
            item("Show Previous Tab", #selector(NSWindow.selectPreviousTab(_:)), "\t", [.control, .shift]),
            item("Show Next Tab", #selector(NSWindow.selectNextTab(_:)), "\t", [.control]),
        ])
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = main
    }
}

@main
enum Entry {
    static func main() {
        let app = NSApplication.shared
        let delegate = MainActor.assumeIsolated { AppDelegate() }
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
