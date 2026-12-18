// Development aid: `--test-click-rename out.txt` presses real clicks on files in a throwaway folder and checks that a
// second click renames, and that a double-click, a first click or a modified click doesn't. `-viewMode icons` tests the icons.

import AppKit

@MainActor
enum ClickRenameTest {
    private static var lines: [String] = []
    private static var hit = ""

    static func run(_ open: (URL) -> Browser) {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("elx-rename-\(UUID().uuidString)")
        try? fm.createDirectory(at: folder.appendingPathComponent("Alpha"), withIntermediateDirectories: true)
        for name in ["beta.txt", "gamma.txt"] { try? Data("x".utf8).write(to: folder.appendingPathComponent(name)) }
        let browser = open(folder)
        NSApp.activate(ignoringOtherApps: true)
        browser.window?.makeKeyAndOrderFront(nil)
        Task {
            let list = browser.list, gap = NSEvent.doubleClickInterval + 0.3
            func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
            @MainActor func check(_ what: String, _ ok: Bool) { 
                lines.append((ok ? "ok    " : "FAIL  ") + what)
                if !ok { lines.append("      key \(browser.window?.isKeyWindow == true), focus \(browser.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none"), selected \(list.selectedItems.map(\.name)), last hit \(hit)") }
            }
            func exists(_ name: String) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(name).path) }
            @MainActor func finish(_ name: String) async {
                (list.focusView.window?.firstResponder as? NSTextView)?.string = name
                (list.focusView.window?.firstResponder as? NSTextView)?.insertNewline(nil)
                await wait(0.8)
            }
            @MainActor func click(_ name: String, count: Int = 1, flags: NSEvent.ModifierFlags = []) {
                guard let window = browser.window, let row = list.rows.firstIndex(where: { $0.item?.name == name && $0.item?.isShortcut == false }) else { return check("find \(name)", false) }
                let view: NSView? = list.isGrid ? list.grid.item(at: IndexPath(item: row, section: 0))?.textField
                    : (list.table.view(atColumn: list.table.column(withIdentifier: .init("name")), row: row, makeIfNecessary: true) as? NSTableCellView)?.textField
                guard let view else { return check("view of \(name)", false) }
                let at = view.convert(NSPoint(x: list.isGrid ? view.bounds.midX : 8, y: view.bounds.midY), to: nil)
                @MainActor func event(_ type: NSEvent.EventType) -> NSEvent {
                    NSEvent.mouseEvent(with: type, location: at, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
                }
                let root = window.contentView?.superview
                hit = "\(root?.hitTest(root!.convert(at, from: nil)).map { String(describing: type(of: $0)) } ?? "none") at \(at)"
                NSApp.postEvent(event(.leftMouseUp), atStart: true)
                window.sendEvent(event(.leftMouseDown))
            }
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: browser.window, queue: .main) { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    lines.append("      lost focus: app active \(NSApp.isActive), front \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"), key window \(NSApp.keyWindow.map { "\(type(of: $0)) \($0.title)" } ?? "none"), last input \(Int(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)))s ago (click), \(Int(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)))s (key)")
                } }
            }
            await wait(1)
            for _ in 0..<40 where browser.window?.isKeyWindow != true {
                NSApp.activate(ignoringOtherApps: true)
                browser.window?.makeKeyAndOrderFront(nil)
                await wait(0.25)
            }
            lines.append("active \(NSApp.isActive), key \(NSApp.keyWindow?.title ?? "none"), modal \(NSApp.modalWindow?.title ?? "none")")
            list.focusView.window?.makeFirstResponder(list.focusView)
            check("window is key", browser.window?.isKeyWindow == true)
            check(list.isGrid ? "icon view" : "list view", true)

            click("beta.txt"); await wait(gap)
            check("first click only selects", list.renaming == nil && list.selectedItems.map(\.name) == ["beta.txt"])
            click("beta.txt", flags: .command); await wait(gap)
            check("⌘-click doesn't rename", list.renaming == nil)
            list.select([folder.appendingPathComponent("gamma.txt")])
            click("beta.txt"); await wait(gap)
            check("clicking another file only selects it", list.renaming == nil)
            click("beta.txt")
            check("waits for a possible double-click", list.renaming == nil)
            await wait(gap)
            check("second click on a file renames", list.renaming?.name == "beta.txt")
            let editor = list.focusView.window?.firstResponder as? NSTextView
            check("name selected without its extension", editor?.selectedRange() == NSRange(location: 0, length: 4))
            if let i = CommandLine.arguments.firstIndex(of: "--test-click-rename"), i + 1 < CommandLine.arguments.count,
               let frame = browser.window?.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                frame.cacheDisplay(in: frame.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1] + ".png"))
            }
            editor?.string = "half-typed"
            try? Data().write(to: folder.appendingPathComponent("new.txt")); await wait(1.5)
            check("a change in the folder doesn't interrupt typing", list.renaming != nil && exists("beta.txt") && !exists("half-typed"))
            await finish("delta.txt")
            check("Return saves the name", exists("delta.txt") && !exists("beta.txt"))
            check("the new name is listed, with the file added meanwhile", Set(list.items.map(\.name)) == ["Alpha", "delta.txt", "gamma.txt", "new.txt"])

            click("gamma.txt"); await wait(gap); click("gamma.txt"); await wait(gap)
            (list.focusView.window?.firstResponder as? NSTextView)?.string = "nope.txt"
            (list.focusView.window?.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:))); await wait(0.5)
            check("Esc keeps the old name", exists("gamma.txt") && !exists("nope.txt") && list.renaming == nil)

            click("Alpha"); await wait(gap); click("Alpha"); await wait(gap)
            check("second click on a folder renames", list.renaming?.name == "Alpha")
            await finish("Omega")
            check("folder renamed", exists("Omega") && !exists("Alpha"))
            click("Omega"); click("Omega", count: 2); await wait(gap + 0.5)
            check("double-click on a selected folder opens it", list.renaming == nil && browser.folder?.lastPathComponent == "Omega")

            let args = CommandLine.arguments
            if let i = args.firstIndex(of: "--test-click-rename"), i + 1 < args.count {
                try? (lines.joined(separator: "\n") + "\n").write(toFile: args[i + 1], atomically: true, encoding: .utf8)
            }
            try? fm.removeItem(at: folder)
            exit(0)
        }
    }
}
