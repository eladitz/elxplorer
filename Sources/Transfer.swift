// Copying and moving with progress. FileManager's copy says nothing until it's done, so folders are walked here and
// each file goes through copyfile, which reports as the bytes land. Dates, tags and permissions come along; on the same
// disk a copy is a clone and a move is a rename, both instant. Nothing that already exists is ever overwritten, and
// stopping removes the item that was half copied.

import Foundation
import Darwin

final class Transfer: @unchecked Sendable {
    struct Status {
        var preparing = true
        var bytesDone: Int64 = 0, bytesTotal: Int64 = 0
        var filesDone = 0, filesTotal = 0
        var name = ""
    }
    struct Result {
        var made: [URL] = []
        var skipped = 0
        var errors: [String] = []
        var stopped = false
    }
    let title: String
    let verb: String               // the progress window's title: Copying, Moving, Zipping
    let plan: [(from: URL, to: URL)]
    let move: Bool
    private var work: ((Transfer) -> Result)?
    var cloning = true             // tests turn these off to exercise the slow paths on one disk
    var sameDiskMoves = true
    private let lock = NSLock()
    private let asker = ConflictAsker()
    private var current = Status()
    private var stopFlag = false

    init(title: String, plan: [(from: URL, to: URL)], move: Bool) {
        self.title = title
        self.verb = move ? "Moving" : "Copying"
        self.plan = plan
        self.move = move
    }

    /// Some other long job shown and stopped the same way; `plan` names what it reads and writes, so a drive in use can't be ejected.
    init(title: String, verb: String, plan: [(from: URL, to: URL)], work: @escaping (Transfer) -> Result) {
        self.title = title
        self.verb = verb
        self.plan = plan
        self.move = false
        self.work = work
    }

    func stop() { lock.lock(); stopFlag = true; lock.unlock() }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopFlag }
    var status: Status { lock.lock(); defer { lock.unlock() }; return current }
    private func update(_ change: (inout Status) -> Void) { lock.lock(); change(&current); lock.unlock() }

    private struct Stopped: Error {}
    private static let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]

    /// Does the work; call it off the main thread.
    func run() -> Result {
        if let work { return work(self) }
        var result = Result()
        let fm = FileManager.default
        var renames: Set<String> = []
        var bytes: Int64 = 0, files = 0
        for item in plan {
            if isStopped { break }
            if move, sameDiskMoves, !Self.exists(item.to), Self.sameDisk(item.from, item.to.deletingLastPathComponent()) { renames.insert(item.from.path); continue }
            let (b, f) = measure(item.from)
            bytes += b; files += f
            update { $0.bytesTotal = bytes; $0.filesTotal = files }
        }
        update { $0.preparing = false }
        for item in plan {
            if isStopped { result.stopped = true; break }
            update { $0.name = item.from.lastPathComponent }
            // Something already there (a folder being filled in) is never removed on failure; neither is what a
            // move already moved (its originals are gone by then).
            let existed = Self.exists(item.to)
            do {
                if renames.contains(item.from.path) {
                    try fm.moveItem(at: item.from, to: item.to)
                } else {
                    try copy(item.from, to: item.to)   // a move deletes each original once its copy is whole
                }
                result.made.append(item.to)
            } catch is Stopped {
                if !existed && !move { try? Self.forceRemove(item.to) }
                result.stopped = true
                break
            } catch {
                if !existed && !move { try? Self.forceRemove(item.to) }
                result.errors.append("\(item.from.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return result
    }

    private func measure(_ url: URL) -> (Int64, Int) {
        guard let v = try? url.resourceValues(forKeys: Self.keys) else { return (0, 1) }
        guard v.isDirectory == true, v.isSymbolicLink != true else { return (v.isRegularFile == true ? Int64(v.fileSize ?? 0) : 0, 1) }
        var bytes: Int64 = 0, files = 0
        for child in (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(Self.keys), options: [])) ?? [] {
            if isStopped { break }
            let (b, f) = measure(child)
            bytes += b; files += f
        }
        return (bytes, files)
    }

    static func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

    /// Something of this name is already where a file is going. Nil = leave it (skipped); else where to write.
    private func resolve(_ from: URL, _ to: URL, size: Int64) throws -> URL? {
        let fm = FileManager.default
        let mine = try? from.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let theirs = try? to.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
        // The same file, already copied (same size and same modified date): nothing to do.
        if theirs?.isDirectory != true, theirs?.fileSize == mine?.fileSize, let a = theirs?.contentModificationDate,
           let b = mine?.contentModificationDate, abs(a.timeIntervalSince(b)) < 2 {
            update { $0.bytesDone += size; $0.filesDone += 1 }
            if move { try fm.removeItem(at: from) }
            return nil
        }
        let source = from.deletingLastPathComponent().lastPathComponent
        switch asker.ask(to.lastPathComponent, in: to.deletingLastPathComponent(), existing: to,
                         incoming: (UInt64(max(0, size)), mine?.contentModificationDate), source: source) {
        case .replace:
            if theirs?.isDirectory == true { return FileOps.freeName(for: to.lastPathComponent, in: to.deletingLastPathComponent(), copySuffix: false) }
            try fm.trashItem(at: to, resultingItemURL: nil)   // replaced, but recoverable from the Trash
            return to
        case .skip:
            update { $0.bytesDone += size; $0.filesDone += 1 }
            return nil
        case .keepBoth: return FileOps.freeName(for: to.lastPathComponent, in: to.deletingLastPathComponent(), copySuffix: false)
        case .stop: throw Stopped()
        }
    }

    private func copy(_ from: URL, to proposed: URL) throws {
        if isStopped { throw Stopped() }
        let fm = FileManager.default
        var to = proposed
        let v = try from.resourceValues(forKeys: Self.keys)
        if v.isSymbolicLink == true {
            if Self.exists(to) { guard let free = try resolve(from, to, size: 0) else { return }; to = free }
            try fm.createSymbolicLink(atPath: to.path, withDestinationPath: fm.destinationOfSymbolicLink(atPath: from.path))
            if move { try fm.removeItem(at: from) }
            update { $0.filesDone += 1 }
        } else if v.isDirectory == true {
            var isDir: ObjCBool = false
            let merging = fm.fileExists(atPath: to.path, isDirectory: &isDir) && isDir.boolValue
            if !merging {
                if Self.exists(to) { to = FileOps.freeName(for: to.lastPathComponent, in: to.deletingLastPathComponent(), copySuffix: false) }
                try fm.createDirectory(at: to, withIntermediateDirectories: false)
            }
            // Writable until it's full, whatever the original's permissions say; they're copied at the end.
            for child in try fm.contentsOfDirectory(at: from, includingPropertiesForKeys: Array(Self.keys), options: []) {
                try copy(child, to: to.appendingPathComponent(child.lastPathComponent))
            }
            if !merging {
                guard copyfile(from.path, to.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_STAT)) == 0 else { throw Self.posixError() }
            }
            // A move takes the folder away once everything in it went (what was skipped stays, and so does it).
            if move, (try? fm.contentsOfDirectory(atPath: from.path))?.isEmpty == true { try fm.removeItem(at: from) }
        } else if v.isRegularFile == true {
            let size = Int64(v.fileSize ?? 0)
            if Self.exists(to) { guard let free = try resolve(from, to, size: size) else { return }; to = free }
            do {
                try copyFile(from, to: to, size: size)
            } catch {
                try? fm.removeItem(at: to)   // only the half-written file this copy made
                throw error
            }
            if move { try fm.removeItem(at: from) }
        } else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "It isn't a regular file, so it can't be copied."])
        }
        Self.keepCreationDate(from, to)
    }

    private final class Box { let transfer: Transfer; var counted: Int64 = 0; init(_ t: Transfer) { transfer = t } }

    private func copyFile(_ from: URL, to: URL, size: Int64) throws {
        update { $0.name = from.lastPathComponent }
        let box = Box(self)
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, _, _, context in
            guard let context else { return COPYFILE_CONTINUE }
            let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
            if box.transfer.isStopped { return COPYFILE_QUIT }
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
                var copied: off_t = 0
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                let step = Int64(copied) - box.counted
                box.counted = Int64(copied)
                box.transfer.update { $0.bytesDone += step }
            }
            return COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(box).toOpaque())
        let flags = COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW | (cloning ? COPYFILE_CLONE : 0)
        let outcome = copyfile(from.path, to.path, state, copyfile_flags_t(flags))
        withExtendedLifetime(box) {}
        if isStopped { throw Stopped() }
        guard outcome == 0 else { throw Self.posixError() }
        update { $0.bytesDone += size - box.counted; $0.filesDone += 1 }   // a clone reports nothing as it goes
    }

    private static func posixError() -> Error { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    /// copyfile keeps the modified date but not always the created one.
    private static func keepCreationDate(_ from: URL, _ to: URL) {
        guard let created = (try? from.resourceValues(forKeys: [.creationDateKey]))?.creationDate else { return }
        try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: to.path)
    }

    static func sameDisk(_ a: URL, _ b: URL) -> Bool {
        let key: Set<URLResourceKey> = [.volumeIdentifierKey]
        guard let x = (try? a.resourceValues(forKeys: key))?.volumeIdentifier as? NSObject,
              let y = (try? b.resourceValues(forKeys: key))?.volumeIdentifier as? NSObject else { return false }
        return x.isEqual(y)
    }

    /// Removes a half-copied item, even if a read-only folder has already been copied into it.
    private static func forceRemove(_ url: URL) throws {
        let fm = FileManager.default
        if let inside = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
            for case let child as URL in inside { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: child.path) }
        }
        try fm.removeItem(at: url)
    }
}

// MARK: - Zipping

extension Transfer {
    /// Compress to ZIP as a job with progress and Cancel. Everything goes in as it is: nothing is re-encoded.
    static func zipping(_ urls: [URL]) throws -> Transfer {
        guard let first = urls.first else { throw FileError("Nothing to compress.") }
        let folder = first.deletingLastPathComponent()
        let out = FileOps.freeName(for: urls.count == 1 ? first.lastPathComponent + ".zip" : "Archive.zip", in: folder, copySuffix: false)
        let what = urls.count == 1 ? "“\(first.lastPathComponent)”" : "\(urls.count) items"
        return Transfer(title: "Zipping \(what) into “\(out.lastPathComponent)”", verb: "Zipping", plan: urls.map { ($0, out) }) {
            $0.zip(urls.map(\.lastPathComponent), in: folder, to: out)
        }
    }

    /// tar names each file as it starts on it; the zip's growth shows how far into that file it is.
    private func zip(_ names: [String], in folder: URL, to out: URL) -> Result {
        var result = Result()
        var sizes: [String: Int64] = [:]
        for name in names { Self.sizes(of: folder.appendingPathComponent(name), as: name, into: &sizes) }
        let total = sizes.values.reduce(0, +)
        update { $0.bytesTotal = total; $0.filesTotal = sizes.count; $0.preparing = false }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-c", "-v", "--format", "zip", "-f", out.path, "--exclude", ".DS_Store", "-C", folder.path, "--"] + names
        p.environment = ["COPYFILE_DISABLE": "1", "LC_ALL": "en_US.UTF-8"]   // no "._" files; names as they are
        p.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        p.standardError = errors
        let seen = Seen()
        errors.fileHandleForReading.readabilityHandler = { seen.add($0.availableData) }
        do { try p.run() } catch {
            result.errors.append(error.localizedDescription)
            return result
        }
        var finished: Int64 = 0, files = 0, handled = 0, current: String?, startedAt: Int64 = 0
        while p.isRunning {
            if isStopped { p.terminate() }
            let written = ((try? FileManager.default.attributesOfItem(atPath: out.path))?[.size] as? NSNumber)?.int64Value ?? 0
            let (done, now) = seen.progress
            for name in done.dropFirst(handled) {
                if let size = sizes[name] { finished += size; files += 1 }
            }
            handled = done.count
            if now != current { current = now; startedAt = written }
            let partway = current.flatMap { sizes[$0] }.map { min($0, max(0, written - startedAt)) } ?? 0
            update {
                $0.bytesDone = min(total, finished + partway)
                $0.filesDone = files
                $0.name = current.map { ($0 as NSString).lastPathComponent } ?? ""
            }
            usleep(200_000)
        }
        p.waitUntilExit()
        errors.fileHandleForReading.readabilityHandler = nil
        if isStopped || p.terminationStatus != 0 {
            try? FileManager.default.removeItem(at: out)   // never leave half a zip behind
            if isStopped { result.stopped = true } else {
                let message = seen.lastProblem.map { $0.hasPrefix("tar: ") ? String($0.dropFirst(5)) : $0 }
                result.errors.append("Compressing failed" + (message.map { ": " + $0 } ?? "."))
            }
            return result
        }
        update { $0.bytesDone = total; $0.filesDone = sizes.count }
        result.made = [out]
        return result
    }

    /// Every file under `url`, by the path it will have in the zip.
    private static func sizes(of url: URL, as name: String, into sizes: inout [String: Int64]) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return }
        if v.isDirectory == true, v.isSymbolicLink != true {
            let base = url.path.count + 1
            let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys)
            while let child = walk?.nextObject() as? URL {
                guard let c = try? child.resourceValues(forKeys: Set(keys)), c.isRegularFile == true, child.lastPathComponent != ".DS_Store" else { continue }
                sizes[name + "/" + String(child.path.dropFirst(base))] = Int64(c.fileSize ?? 0)
            }
        } else if v.isRegularFile == true {
            sizes[name] = Int64(v.fileSize ?? 0)
        }
    }

    /// What tar has said so far. It writes "a name" as it starts an item and ends the line once the item
    /// is in, so a line still open is the one being packed. Anything else it says is trouble.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private var done: [String] = []
        private var problem: String?

        func add(_ data: Data) {
            lock.lock(); defer { lock.unlock() }
            buffer.append(data)
            while let end = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...end)
                if line.hasPrefix("a ") { done.append(String(line.dropFirst(2))) } else if !line.isEmpty { problem = line }
            }
        }
        var progress: (done: [String], current: String?) {
            lock.lock(); defer { lock.unlock() }
            let open = String(decoding: buffer, as: UTF8.self)
            return (done, open.hasPrefix("a ") ? String(open.dropFirst(2)) : nil)
        }
        var lastProblem: String? { lock.lock(); defer { lock.unlock() }; return problem }
    }
}
