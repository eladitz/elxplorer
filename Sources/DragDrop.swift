import AppKit

/// Dragging copies; holding Option moves. DropIntent decides, DragBadge says so beside the pointer.
@MainActor
enum DropIntent {
    static var moves: Bool { alwaysMove || NSEvent.modifierFlags.contains(.option) }
    /// Set while a file is dragged out of Sort Files: there, dropping on a folder means "file it there".
    static var alwaysMove = false

    /// Files, and files that only get written once dropped: what comes out of an archive, or another app's promise.
    static let draggedTypes: [NSPasteboard.PasteboardType] = [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { .init($0) }
    private static let promiseQueue = OperationQueue()

    private static func hasPromises(_ info: NSDraggingInfo) -> Bool {
        files(info).isEmpty && info.draggingPasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
    }

    /// Asks for promised files to be written into `folder`, which the folder's watcher then picks up. False when this drag holds none.
    static func receivePromises(_ info: NSDraggingInfo, into folder: URL?) -> Bool {
        guard let folder, hasPromises(info) else { return false }
        let phone = info.draggingPasteboard.pasteboardItems?.compactMap { $0.string(forType: PhonePromise.type) } ?? []
        if !phone.isEmpty, PhoneView.drop(phone, into: folder) { return true }
        guard let receivers = info.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] else { return false }
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: promiseQueue) { _, _ in }
        }
        return true
    }

    static func files(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// What dropping here would do, or nothing when the drop makes no sense: back where the files
    /// already are, or a folder into itself. Keeps the badge in step.
    static func validate(_ info: NSDraggingInfo, into folder: URL?, over view: NSView) -> NSDragOperation {
        if let folder, hasPromises(info) {   // can only ever be a copy: the original stays where it is
            DragBadge.shared.show(into: folder, over: view, copyOnly: true)
            return .copy
        }
        let urls = files(info)
        guard let folder, !urls.isEmpty, accepts(urls, into: folder) else {
            DragBadge.shared.hide()
            return []
        }
        DragBadge.shared.show(into: folder, over: view)
        // macOS narrows what another app's drag offers while Option is down, even though Option means
        // move here. The drop still reads `moves`, so answer with something the drag will accept.
        let wanted: NSDragOperation = moves ? .move : .copy
        let offered = info.draggingSourceOperationMask
        if offered.contains(wanted) { return wanted }
        if offered.contains(.copy) { return .copy }
        return offered.contains(.generic) ? .generic : wanted
    }

    private static func accepts(_ urls: [URL], into folder: URL) -> Bool {
        let target = folder.canonicalPath
        return !urls.allSatisfy { $0.deletingLastPathComponent().canonicalPath == target }
            && !urls.contains { target == $0.canonicalPath || target.hasPrefix($0.canonicalPath + "/") }
    }

    /// What our own drags offer. Inside the app the drop decides. Other apps choose from what's offered,
    /// and Finder would move within a disk, so a move is only on offer while Option is down. Delete is
    /// what the Dock's Trash asks for.
    static func sourceMask(_ context: NSDraggingContext) -> NSDragOperation {
        if context == .withinApplication { return [.copy, .move] }
        return moves ? [.move, .copy, .link, .generic, .delete] : [.copy, .link, .delete]
    }

    /// Dropped on the Trash: the Dock normally deals with the files itself; whatever it left behind goes to the Trash here.
    static func ended(_ session: NSDraggingSession, operation: NSDragOperation) {
        guard operation == .delete else { return }
        let urls = session.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let left = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
            if !left.isEmpty { NSWorkspace.shared.recycle(left) }
        }
    }
}

/// The label that follows the pointer during a drag: "Copy to “Folder”" or "Move to “Folder”".
@MainActor
final class DragBadge: NSObject {
    static let shared = DragBadge()

    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "⌥ to move")
    private let stack = NSStackView()
    private var timer: Timer?
    private weak var view: NSView?
    private var folder = ""
    private var shown: (folder: String, moves: Bool)?
    private var copyOnly = false

    private override init() {
        super.init()
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.appearance = NSAppearance(named: .darkAqua)

        title.font = .systemFont(ofSize: 12, weight: .medium)
        title.lineBreakMode = .byTruncatingMiddle
        title.widthAnchor.constraint(lessThanOrEqualToConstant: 300).isActive = true
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        stack.orientation = .horizontal
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 7, bottom: 4, right: 9)
        stack.setViews([icon, title, hint], in: .leading)
        stack.wantsLayer = true
        stack.layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.96).cgColor
        stack.layer?.cornerRadius = 7
        panel.contentView = stack
    }

    func show(into destination: URL, over view: NSView, copyOnly: Bool = false) {
        self.view = view
        self.copyOnly = copyOnly
        folder = FileManager.default.displayName(atPath: destination.path)
        if timer == nil {
            // Runs through the drag's own event loop, so Option shows the moment it's pressed, pointer still or not.
            let timer = Timer(timeInterval: 1.0 / 30, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        tick()
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        view = nil
        shown = nil
        panel.orderOut(nil)
    }

    private func render(moves: Bool) {
        if shown?.folder == folder, shown?.moves == moves, hint.isHidden == (moves || copyOnly) { return }
        shown = (folder, moves)
        icon.image = NSImage(systemSymbolName: moves ? "arrow.right.circle.fill" : "plus.circle.fill", accessibilityDescription: nil)
        icon.contentTintColor = moves ? .systemBlue : .systemGreen
        title.stringValue = "\(moves ? "Move" : "Copy") to “\(folder)”"
        hint.isHidden = moves || copyOnly
        panel.setContentSize(stack.fittingSize)
    }

    @objc private func tick() {
        let mouse = NSEvent.mouseLocation
        let escape = CGEventSource.keyState(.combinedSessionState, key: 0x35)
        guard NSEvent.pressedMouseButtons & 1 != 0, !escape, let view, let window = view.window,
              view.visibleRect.contains(view.convert(window.convertPoint(fromScreen: mouse), from: nil)) else {
            hide()
            return
        }
        render(moves: DropIntent.moves && !copyOnly)
        // Below and to the right of the pointer, kept on screen.
        var origin = NSPoint(x: mouse.x + 16, y: mouse.y - 22 - panel.frame.height)
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })?.visibleFrame {
            origin.x = min(origin.x, screen.maxX - panel.frame.width)
            origin.y = max(origin.y, screen.minY)
        }
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }
}
