// The window for a phone sending by Quick Share: what's coming and the code to compare, Accept or Decline,
// then progress, then the files (Show opens them in Elxplorer).

import AppKit

@MainActor
final class QuickShareWindow: NSWindowController, NSWindowDelegate {
    private static var open: Set<QuickShareWindow> = []

    private var answer: ((Bool, URL) -> Void)?
    private var folder = Settings.shared.quickShareFolder ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    private let title = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let code = NSTextField(labelWithString: "")
    private let folderButton = NSButton(title: "", target: nil, action: nil)
    private let bar = NSProgressIndicator()
    private let primary = NSButton(title: "Accept", target: nil, action: nil)
    private let secondary = NSButton(title: "Decline", target: nil, action: nil)
    private var received: [URL] = []
    private var text: String?
    private var isLink = false
    private var finished = false

    static func ask(from device: String, files: [(String, Int64)], text: String?, pin: String,
                    answer: @escaping (Bool, URL) -> Void) -> QuickShareWindow {
        let w = QuickShareWindow(device: device, files: files, text: text, pin: pin)
        w.answer = answer
        open.insert(w)
        w.showWindow(nil)
        w.window?.center()
        NSApp.activate(ignoringOtherApps: true)
        NSApp.requestUserAttention(.informationalRequest)
        return w
    }

    private init(device: String, files: [(String, Int64)], text: String?, pin: String) {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 240), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Quick Share"
        window.level = .floating
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        let total = files.reduce(Int64(0)) { $0 + $1.1 }
        if files.isEmpty {
            title.stringValue = "\(device) wants to send you \(text.map { $0.hasPrefix("http") ? "a link" : "some text" } ?? "something")"
            detail.stringValue = text ?? ""
        } else {
            title.stringValue = "\(device) wants to send you " + (files.count == 1 ? "“\(files[0].0)”" : "\(files.count) files")
            let names = files.prefix(6).map { "\($0.0)   \(Format.size($0.1))" }
            detail.stringValue = names.joined(separator: "\n") + (files.count > 6 ? "\nand \(files.count - 6) more" : "") + (files.count > 1 ? "\n\nTogether \(Format.size(total))" : "")
        }
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 9
        detail.lineBreakMode = .byTruncatingMiddle
        code.stringValue = "Code \(pin): check that the phone shows the same."
        code.font = .systemFont(ofSize: 12, weight: .medium)

        folderButton.title = "Save to: \(folder.lastPathComponent)"
        folderButton.bezelStyle = .inline
        folderButton.target = self
        folderButton.action = #selector(chooseFolder)
        folderButton.isHidden = files.isEmpty

        bar.style = .bar
        bar.isIndeterminate = false
        bar.isHidden = true
        bar.minValue = 0
        bar.maxValue = 1

        primary.keyEquivalent = "\r"
        primary.target = self
        primary.action = #selector(primaryPressed)
        secondary.keyEquivalent = "\u{1b}"
        secondary.target = self
        secondary.action = #selector(secondaryPressed)
        let buttons = NSStackView(views: [folderButton, NSView(), secondary, primary])

        let icon = NSImageView(image: NSImage(systemSymbolName: "smartphone", accessibilityDescription: nil)
                                ?? NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)!)
        icon.symbolConfiguration = .init(pointSize: 30, weight: .regular)
        icon.contentTintColor = .controlAccentColor
        let texts = NSStackView(views: [title, detail, code, bar])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 8
        let top = NSStackView(views: [icon, texts])
        top.alignment = .top
        top.spacing = 14
        let all = NSStackView(views: [top, buttons])
        all.orientation = .vertical
        all.alignment = .leading
        all.spacing = 16
        all.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 16, right: 18)
        all.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = NSView()
        window.contentView!.addSubview(all)
        NSLayoutConstraint.activate([
            all.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
            all.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
            all.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            all.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor),
            buttons.widthAnchor.constraint(equalTo: all.widthAnchor, constant: -36),
            texts.widthAnchor.constraint(equalToConstant: 340),
            bar.widthAnchor.constraint(equalTo: texts.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func chooseFolder() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Save Here"
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                self.folder = url
                Settings.shared.quickShareFolder = url
                self.folderButton.title = "Save to: \(url.lastPathComponent)"
            }
        }
    }

    @objc private func primaryPressed() {
        if let answer {
            self.answer = nil
            answer(true, folder)
            primary.isEnabled = false
            secondary.isHidden = true
            folderButton.isHidden = true
            code.stringValue = "Receiving…"
            bar.isHidden = false
            return
        }
        if let text {   // after receiving text or a link
            if isLink, let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) { NSWorkspace.shared.open(url) }
            else { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
            return close()
        }
        // Show the received files in Elxplorer.
        if let first = received.first { (NSApp.delegate as? AppDelegate)?.reveal(first) }
        close()
    }

    @objc private func secondaryPressed() {
        if let answer { self.answer = nil; answer(false, folder) }
        close()
    }

    func progress(_ done: Int64, of total: Int64) {
        bar.doubleValue = total > 0 ? Double(done) / Double(total) : 0
        code.stringValue = "Receiving…  \(Format.size(done)) of \(Format.size(total))"
    }

    func received(_ urls: [URL]) {
        finished = true
        received = urls
        bar.isHidden = true
        code.stringValue = "Received \(urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files") in \(folder.lastPathComponent)."
        primary.title = "Show"
        primary.isEnabled = true
        secondary.title = "Done"
        secondary.isHidden = false
    }

    func receivedText(_ text: String, isLink: Bool) {
        finished = true
        self.text = text
        self.isLink = isLink
        detail.stringValue = text
        code.stringValue = isLink ? "A link." : "Text."
        bar.isHidden = true
        primary.title = isLink ? "Open Link" : "Copy"
        primary.isEnabled = true
        secondary.title = "Done"
        secondary.isHidden = false
    }

    func failed(_ message: String) {
        guard !finished else { return }
        finished = true
        answer = nil
        bar.isHidden = true
        code.stringValue = message + " Nothing half-sent was kept."
        primary.isHidden = true
        secondary.title = "Close"
        secondary.isHidden = false
    }

    /// The phone hung up while we were still asking: nothing to accept any more.
    func connectionEnded() {
        if answer != nil { failed("\(title.stringValue.components(separatedBy: " wants").first ?? "The phone") stopped waiting.") }
    }

    func windowWillClose(_ notification: Notification) {
        if let answer { self.answer = nil; answer(false, folder) }
        Self.open.remove(self)
    }
}
