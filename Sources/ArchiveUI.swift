// The preview of a compressed file: what's inside, as a tree. Select anything and drag it out to extract it.

import AppKit
import UniformTypeIdentifiers

/// What a drag out of the archive promises. The file only gets written if and where it's dropped.
final class ArchiveDragItem: NSObject, @unchecked Sendable {
    let node: ArchiveNode
    let archive: URL
    weak var browser: ArchiveBrowser?

    init(node: ArchiveNode, archive: URL, browser: ArchiveBrowser) {
        self.node = node
        self.archive = archive
        self.browser = browser
    }
}

final class ArchiveExtractor: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    static let shared = ArchiveExtractor()   // providers hold their delegate weakly

    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 3
        return queue
    }()

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (provider.userInfo as? ArchiveDragItem)?.node.name ?? "Extracted"
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let item = provider.userInfo as? ArchiveDragItem else {
            completionHandler(ArchiveError("Nothing to extract."))
            return
        }
        Self.onMain { item.browser?.extraction(began: 1) }
        do {
            try Archive.extract(item.node, from: item.archive, to: url)
            completionHandler(nil)
            Self.onMain { item.browser?.extraction(began: -1) }
        } catch {
            completionHandler(error)
            let message = error.localizedDescription
            Self.onMain {
                item.browser?.extraction(began: -1)
                item.browser?.show(failure: message, extracting: item.node.name)
            }
        }
    }

    private static func onMain(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }
}

@MainActor
final class ArchiveBrowser: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let status = NSTextField(wrappingLabelWithString: "")
    private let outline = NSOutlineView()
    private let scroll = NSScrollView()
    private var archive: URL?
    private var contents = ArchiveContents()
    private var summary = ""
    private var extracting = 0
    private var job = 0
    private var listing: Process?

    override init(frame: NSRect) {
        super.init(frame: frame)
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor

        let name = NSTableColumn(identifier: .init("name"))
        name.resizingMask = .autoresizingMask
        let size = NSTableColumn(identifier: .init("size"))
        size.width = 62
        size.minWidth = 62
        size.resizingMask = []
        outline.addTableColumn(name)
        outline.addTableColumn(size)
        outline.outlineTableColumn = name
        outline.headerView = nil
        outline.style = .plain
        outline.allowsMultipleSelection = true
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.autoresizesOutlineColumn = false
        outline.dataSource = self
        outline.delegate = self
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.backgroundColor = .clear
        outline.autoresizingMask = [.width]

        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        for view in [status, scroll] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        status.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        scroll.setContentCompressionResistancePriority(.init(1), for: .vertical)
        scroll.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        NSLayoutConstraint.activate([
            status.topAnchor.constraint(equalTo: topAnchor, constant: 22),   // clear of the close button
            status.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            status.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        // The name takes whatever the size column leaves, however wide the pane is dragged.
        guard let name = outline.tableColumn(withIdentifier: .init("name")), let size = outline.tableColumn(withIdentifier: .init("size")) else { return }
        name.width = max(80, scroll.contentView.bounds.width - size.width - outline.intercellSpacing.width * 2)
    }

    func show(_ url: URL?) {
        guard url != archive else { return }
        listing?.terminate()
        listing = nil
        archive = url
        job += 1
        contents = ArchiveContents()
        outline.reloadData()
        summary = url == nil ? "" : "Reading…"
        updateStatus()
        guard let url else { return }
        let job = job
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Archive.list(url) { process in
                DispatchQueue.main.async { MainActor.assumeIsolated { if self.job == job { self.listing = process } else { process.terminate() } } }
            } }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.job == job else { return }
                    self.listing = nil
                    self.finished(result)
                }
            }
        }
    }

    private func finished(_ result: Result<ArchiveContents, Error>) {
        switch result {
        case .failure(let error):
            summary = error.localizedDescription
        case .success(let found):
            contents = found
            outline.reloadData()
            // One folder holding everything, as most zips are: open it, so the files show straight away.
            if found.top.count == 1, found.top[0].isFolder { outline.expandItem(found.top[0]) }
            var parts = ["\(found.files) \(found.files == 1 ? "file" : "files")"]
            if found.folders > 0 { parts.append("\(found.folders) \(found.folders == 1 ? "folder" : "folders")") }
            parts.append(Format.size(found.bytes))
            summary = found.files + found.folders == 0 ? "This archive is empty." : parts.joined(separator: " · ") + "\nDrag items out to extract them."
        }
        updateStatus()
    }

    private func updateStatus() {
        status.stringValue = extracting > 0 ? "Extracting \(extracting) \(extracting == 1 ? "item" : "items")…" : summary
    }

    func extraction(began change: Int) {
        extracting += change
        updateStatus()
    }

    func show(failure message: String, extracting name: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn't extract “\(name)”"
        alert.informativeText = message
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    // MARK: Outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? ArchiveNode)?.children.count ?? contents.top.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? ArchiveNode)?.children[index] ?? contents.top[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? ArchiveNode)?.isFolder == true
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? ArchiveNode, let id = tableColumn?.identifier else { return nil }
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? makeCell(id)
        if id.rawValue == "name" {
            cell.textField?.stringValue = node.name
            cell.imageView?.image = icon(for: node)
        } else {
            cell.textField?.stringValue = node.isFolder ? "" : Format.size(node.size)
        }
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingMiddle
        text.font = .systemFont(ofSize: 12)
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        var constraints = [text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                           text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2)]
        if id.rawValue == "name" {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            constraints += [image.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                            image.widthAnchor.constraint(equalToConstant: 16), image.heightAnchor.constraint(equalToConstant: 16),
                            text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 4)]
        } else {
            text.alignment = .right
            text.textColor = .secondaryLabelColor
            constraints.append(text.leadingAnchor.constraint(equalTo: cell.leadingAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }

    private func icon(for node: ArchiveNode) -> NSImage {
        NSWorkspace.shared.icon(for: Self.type(of: node))
    }

    private static func type(of node: ArchiveNode) -> UTType {
        node.isFolder ? .folder : UTType(filenameExtension: (node.name as NSString).pathExtension) ?? .data
    }

    // MARK: Dragging out

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? ArchiveNode, let archive else { return nil }
        // A file selected along with its folder is already coming out with the folder.
        var parent = node.parent
        while let folder = parent {
            if outlineView.isRowSelected(outlineView.row(forItem: folder)) { return nil }
            parent = folder.parent
        }
        let provider = NSFilePromiseProvider(fileType: Self.type(of: node).identifier, delegate: ArchiveExtractor.shared)
        provider.userInfo = ArchiveDragItem(node: node, archive: archive, browser: self)
        return provider
    }
}
