// Copies that are running right now, so the window showing where they're going can say so in its bottom bar:
// what is being copied and from where, files and bytes done of how many, and how long is left. Phone copies
// (Copy/Move to Mac, drags off the phone) report here; Mac copies come from Transfers.

import AppKit

final class CopyJob: @unchecked Sendable {
    let source: String           // "Pixel 7"
    let destination: URL         // the folder the files go into
    let verb: String             // "Copying" / "Moving"
    let started = Date()
    let cancel: () -> Void
    private let lock = NSLock()
    private var _filesDone = 0, _filesTotal = 0, _skipped = 0
    private var _bytesDone: UInt64 = 0, _bytesTotal: UInt64 = 0, _bytesSkipped: UInt64 = 0
    private var _current = ""

    init(source: String, destination: URL, verb: String, cancel: @escaping () -> Void) {
        self.source = source
        self.destination = destination.standardizedFileURL
        self.verb = verb
        self.cancel = cancel
    }

    struct Snapshot {
        var filesDone, filesTotal, skipped: Int
        var bytesDone, bytesTotal, bytesSkipped: UInt64
        var current: String
    }
    var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(filesDone: _filesDone, filesTotal: _filesTotal, skipped: _skipped, bytesDone: _bytesDone,
                        bytesTotal: _bytesTotal, bytesSkipped: _bytesSkipped, current: _current)
    }
    func add(files: Int, bytes: UInt64) { lock.lock(); _filesTotal += files; _bytesTotal += bytes; lock.unlock() }
    func starting(_ name: String) { lock.lock(); _current = name; lock.unlock() }
    func progress(_ bytes: UInt64) { lock.lock(); _bytesDone += bytes; lock.unlock() }
    func fileDone() { lock.lock(); _filesDone += 1; lock.unlock() }
    /// Already at the destination whole (a copy picked up again): counted as done, and not in the speed.
    func skipped(_ bytes: UInt64) { lock.lock(); _filesDone += 1; _skipped += 1; _bytesDone += bytes; _bytesSkipped += bytes; lock.unlock() }
    /// For copies that keep their own count (Mac copies): take it over.
    func set(filesDone: Int, filesTotal: Int, bytesDone: UInt64, bytesTotal: UInt64, current: String) {
        lock.lock()
        _filesDone = filesDone; _filesTotal = filesTotal; _bytesDone = bytesDone; _bytesTotal = bytesTotal; _current = current
        lock.unlock()
    }
    var poll: (() -> Void)?

    /// The part of a half-copied file that was already there.
    func resumed(_ bytes: UInt64) { lock.lock(); _bytesDone += bytes; _bytesSkipped += bytes; lock.unlock() }

    /// "Copying from Pixel 7: 12 of 340 files · 1,2 GB of 8,4 GB · about 6 min left · IMG_2031.jpg"
    var line: String {
        let s = snapshot
        var parts = ["\(verb) from \(source): \(s.filesDone) of \(s.filesTotal) file\(s.filesTotal == 1 ? "" : "s")"]
        parts.append("\(Format.size(Int64(s.bytesDone))) of \(Format.size(Int64(s.bytesTotal)))")
        let moved = s.bytesDone - s.bytesSkipped
        let seconds = Date().timeIntervalSince(started)
        if moved > 0, seconds > 2, s.bytesTotal > s.bytesDone {
            let rate = Double(moved) / seconds
            parts.append("about \(Self.duration(Double(s.bytesTotal - s.bytesDone) / rate)) left")
            parts.append("\(Format.size(Int64(rate)))/s")
        }
        if s.skipped > 0 { parts.append("\(s.skipped) already there") }
        if !s.current.isEmpty { parts.append(s.current) }
        return parts.joined(separator: "  ·  ")
    }
    var fraction: Double {
        let s = snapshot
        return s.bytesTotal > 0 ? Double(s.bytesDone) / Double(s.bytesTotal) : 0
    }

    static func duration(_ s: Double) -> String {
        s < 60 ? "\(max(1, Int(s.rounded(.up)))) s"
            : s < 3600 ? "\(Int((s / 60).rounded(.up))) min"
            : "\(Int(s / 3600)) h \(Int(s.truncatingRemainder(dividingBy: 3600) / 60)) min"
    }
}

@MainActor
enum CopyJobs {
    static let changed = Notification.Name("ElxplorerCopyJobsChanged")
    private(set) static var all: [CopyJob] = []
    private static var timer: Timer?

    static func begin(_ job: CopyJob) {
        all.append(job)
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in
                MainActor.assumeIsolated {
                    all.forEach { $0.poll?() }
                    NotificationCenter.default.post(name: changed, object: nil)
                }
            }
        }
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static func end(_ job: CopyJob) {
        all.removeAll { $0 === job }
        if all.isEmpty { timer?.invalidate(); timer = nil }
        NotificationCenter.default.post(name: changed, object: nil)
    }

    /// The running copy into this folder, if any.
    static func into(_ folder: URL) -> CopyJob? {
        let f = folder.standardizedFileURL.path
        return all.last { $0.destination.path == f }
    }
}
