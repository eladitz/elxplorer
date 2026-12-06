// The progress window for copies, moves and zips: one row for each, with a bar, how far along it is and a Cancel button.
// It stays out of the way for anything that finishes in a moment, and the Dock icon shows the percentage too.

import AppKit

@MainActor
enum Transfers {
    private static var rows: [TransferRow] = []
    private static var panel: NSPanel?
    private static let stack = NSStackView()
    private static var timer: Timer?

    static var isBusy: Bool { !rows.isEmpty }

    /// Whether a running copy or move is reading from or writing to this drive.
    static func touches(_ drive: URL) -> Bool {
        let inside = drive.path + "/"
        return rows.contains { $0.transfer.plan.contains { $0.from.path.hasPrefix(inside) || $0.to.path.hasPrefix(inside) } }
    }

    @discardableResult
    static func start(_ transfer: Transfer, done: @escaping (Transfer.Result) -> Void) -> Transfer {
        let row = TransferRow(transfer)
        rows.append(row)
        // The window showing where it goes says so in its bottom bar too.
        let into = transfer.plan.first.map { $0.to.deletingLastPathComponent() }
        let job = into.map { dest in
            CopyJob(source: transfer.plan.first.map { $0.from.deletingLastPathComponent().lastPathComponent } ?? "",
                    destination: dest, verb: transfer.verb, cancel: { transfer.stop() })
        }
        if let job {
            job.poll = { [weak transfer, weak job] in
                guard let s = transfer?.status else { return }
                job?.set(filesDone: s.filesDone, filesTotal: s.filesTotal, bytesDone: UInt64(max(0, s.bytesDone)),
                         bytesTotal: UInt64(max(0, s.bytesTotal)), current: s.name)
            }
            CopyJobs.begin(job)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = transfer.run()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    rows.removeAll { $0 === row }
                    row.removeFromSuperview()
                    if let job { CopyJobs.end(job) }
                    refresh()
                    done(result)
                }
            }
        }
        // Anything quick is over before this comes round, and never flashes a window at you.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard rows.contains(where: { $0 === row }) else { return }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
            present()
        }
        return transfer
    }

    /// Quitting: stops everything and waits for the half-copied items to be cleaned up.
    static func stopAllAndWait() {
        rows.forEach { $0.transfer.stop() }
        while !rows.isEmpty { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
    }

    private static func present() {
        let panel = self.panel ?? build()
        self.panel = panel
        if !panel.isVisible {
            if let parent = NSApp.keyWindow ?? NSApp.mainWindow {
                panel.setFrameOrigin(NSPoint(x: parent.frame.midX - panel.frame.width / 2, y: parent.frame.minY + 60))
            } else {
                panel.center()
            }
        }
        panel.orderFront(nil)
        refresh()
        if timer == nil {
            let t = Timer(timeInterval: 0.25, repeats: true) { _ in MainActor.assumeIsolated { refresh() } }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    private static func build() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 90), styleMask: [.titled, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.title = "Copying"
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        panel.contentView = stack
        return panel
    }

    private static func refresh() {
        rows.forEach { $0.refresh() }
        panel?.title = rows.count > 1 ? "\(rows.count) operations" : rows.first?.transfer.verb ?? "Copying"
        let statuses = rows.map(\.transfer.status)
        let total = statuses.reduce(Int64(0)) { $0 + $1.bytesTotal }, done = statuses.reduce(Int64(0)) { $0 + $1.bytesDone }
        NSApp.dockTile.badgeLabel = rows.isEmpty || total == 0 ? nil : "\(Int(100 * Double(done) / Double(total)))%"
        if rows.isEmpty {
            panel?.orderOut(nil)
            timer?.invalidate()
            timer = nil
        } else if let panel {
            panel.setContentSize(NSSize(width: 460, height: stack.fittingSize.height))
        }
    }
}

@MainActor
final class TransferRow: NSView {
    let transfer: Transfer
    private let title = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let detail = NSTextField(labelWithString: "")
    private let started = Date()

    init(_ transfer: Transfer) {
        self.transfer = transfer
        super.init(frame: .zero)
        title.stringValue = transfer.title
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingMiddle
        detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle
        bar.style = .bar
        bar.minValue = 0
        bar.maxValue = 1
        let stop = NSButton(title: "Cancel", target: self, action: #selector(stopPressed))
        stop.bezelStyle = .rounded
        stop.controlSize = .small
        for v in [title, bar, detail, stop] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        for label in [title, detail] { label.setContentCompressionResistancePriority(.init(1), for: .horizontal) }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: topAnchor),
            title.leadingAnchor.constraint(equalTo: leadingAnchor),
            title.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: stop.leadingAnchor, constant: -10),
            stop.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            stop.trailingAnchor.constraint(equalTo: trailingAnchor),
            detail.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 5),
            detail.leadingAnchor.constraint(equalTo: leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor),
            detail.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func stopPressed() {
        transfer.stop()
        detail.stringValue = "Stopping…"
    }

    func refresh() {
        guard !transfer.isStopped else { return }
        let s = transfer.status
        if s.preparing {
            bar.isIndeterminate = true
            bar.startAnimation(nil)
            detail.stringValue = s.filesTotal > 0 ? "Counting… \(s.filesTotal) files, \(Format.size(s.bytesTotal)) so far" : "Counting…"
            return
        }
        bar.stopAnimation(nil)
        bar.isIndeterminate = false
        bar.doubleValue = s.bytesTotal > 0 ? Double(s.bytesDone) / Double(s.bytesTotal) : 0
        var parts = ["\(Format.size(s.bytesDone)) of \(Format.size(s.bytesTotal))", "\(s.filesDone) of \(s.filesTotal) files"]
        let elapsed = Date().timeIntervalSince(started)
        if s.bytesDone > 0, s.bytesDone < s.bytesTotal, elapsed > 2 {
            let left = elapsed / Double(s.bytesDone) * Double(s.bytesTotal - s.bytesDone)
            parts.append(left < 60 ? "\(Int(left.rounded())) s left" : left < 3600 ? "\(Int((left / 60).rounded())) min left" : String(format: "%.1f h left", left / 3600))
        }
        detail.stringValue = parts.joined(separator: " · ") + (s.name.isEmpty ? "" : " · " + s.name)
    }
}
