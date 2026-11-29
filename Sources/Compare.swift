// Comparing two folders, everything inside them: names, how many files and folders, how much data, and the created
// and modified dates. That's instant, and a file of the same size and modified date counts as the same. Reading the
// contents of every file, byte by byte, is there to ask for, since it can take hours on a big drive.
// The tree is built off the main thread, then only touched on the main thread.

import Foundation

/// One side of a compared item, as found on disk.
final class CompareSide: @unchecked Sendable {
    enum Kind { case folder, file, link, other }
    let url: URL
    var kind = Kind.other
    var linkTarget: String?
    var bytes: Int64 = 0       // a folder's: everything inside
    var files = 0              // a folder's: everything inside that isn't a folder
    var folders = 0
    var created: Date?
    var modified: Date?
    var failed = false         // couldn't be read, so nothing can be claimed about it
    var entries: [CompareSide] = []

    init(url: URL) { self.url = url }
    var isFolder: Bool { kind == .folder }
}

/// One name, on either side or both.
final class CompareNode: @unchecked Sendable {
    enum State { case pending, same, different, onlyLeft, onlyRight, unreadable }
    let name: String
    let left: CompareSide?
    let right: CompareSide?
    weak var parent: CompareNode?
    var children: [CompareNode] = []
    var state = State.pending
    var createdDiffers = false
    var modifiedDiffers = false
    var hasDifference = false   // this or anything inside it isn't the same, dates included

    init(name: String, left: CompareSide?, right: CompareSide?) {
        self.name = name
        self.left = left
        self.right = right
    }

    var isFolder: Bool { (left ?? right)?.isFolder == true }
    /// Both sides are folders, so what's inside can be matched up (and copied across).
    var bothFolders: Bool { left?.isFolder == true && right?.isFolder == true }
}

struct CompareSummary {
    var leftFiles = 0, rightFiles = 0, leftFolders = 0, rightFolders = 0
    var leftBytes: Int64 = 0, rightBytes: Int64 = 0
    var onlyLeft: [CompareNode] = [], onlyRight: [CompareNode] = []   // the topmost ones: a whole folder counts once
    var onlyLeftItems = 0, onlyRightItems = 0
    var onlyLeftBytes: Int64 = 0, onlyRightBytes: Int64 = 0
    var different = 0, unreadable = 0, pending = 0
    var createdDiffer = 0, modifiedDiffer = 0

    var sameFiles: Bool { onlyLeft.isEmpty && onlyRight.isEmpty && different == 0 }
    /// Same names and same data; with the contents read, every byte equal too. Created dates are reported separately.
    var identical: Bool { sameFiles && unreadable == 0 && pending == 0 }
    var datesSame: Bool { createdDiffer == 0 && modifiedDiffer == 0 }
}

enum Comparer {
    /// Finder writes these by itself whenever you look at a folder, so they say nothing about your files.
    static let ignored: Set<String> = [".DS_Store"]
    /// Disks store times differently (FAT rounds to 2 seconds), so a copy can differ by this much.
    static let dateTolerance: TimeInterval = 2
    private static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey,
                                                    .creationDateKey, .contentModificationDateKey]

    // MARK: Scanning

    static func scan(_ url: URL, cancelled: () -> Bool) -> CompareSide {
        let side = CompareSide(url: url)
        guard let v = try? url.resourceValues(forKeys: keys) else { side.failed = true; return side }
        side.created = v.creationDate
        side.modified = v.contentModificationDate
        if v.isSymbolicLink == true {
            side.kind = .link
            side.linkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            side.failed = side.linkTarget == nil
        } else if v.isDirectory == true {
            side.kind = .folder
            guard !cancelled(), let names = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: []) else {
                side.failed = true
                return side
            }
            for child in names where !ignored.contains(child.lastPathComponent) {
                let entry = scan(child, cancelled: cancelled)
                side.entries.append(entry)
                side.bytes += entry.bytes
                side.files += entry.isFolder ? entry.files : 1
                side.folders += entry.isFolder ? entry.folders + 1 : 0
            }
        } else {
            side.kind = v.isRegularFile == true ? .file : .other
            side.bytes = Int64(v.fileSize ?? 0)
        }
        return side
    }

    /// Matches the two scans up by name. Files of equal size stay pending until their contents have been read.
    static func merge(name: String, left: CompareSide?, right: CompareSide?) -> CompareNode {
        let node = CompareNode(name: name, left: left, right: right)
        if let l = left, let r = right {
            node.createdDiffers = differ(l.created, r.created)
            node.modifiedDiffers = !l.isFolder && !r.isFolder && differ(l.modified, r.modified)   // a folder's changes by itself
        }
        // Mac disks and others can spell the same accented name differently.
        func byName(_ side: CompareSide?) -> [String: CompareSide] {
            Dictionary((side?.entries ?? []).map { ($0.url.lastPathComponent.precomposedStringWithCanonicalMapping, $0) }, uniquingKeysWith: { a, _ in a })
        }
        let l = byName(left), r = byName(right)
        // A folder facing a file is simply different: nothing inside it is matched up or copied.
        let inside = left != nil && right != nil && !node.bothFolders ? [] : Set(l.keys).union(r.keys).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for key in inside {
            let child = merge(name: l[key]?.url.lastPathComponent ?? r[key]?.url.lastPathComponent ?? key, left: l[key], right: r[key])
            child.parent = node
            node.children.append(child)
        }
        node.state = ownState(node)
        return node
    }

    private static func differ(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return false
        case let (a?, b?): return abs(a.timeIntervalSince(b)) > dateTolerance
        default: return true
        }
    }

    private static func ownState(_ node: CompareNode) -> CompareNode.State {
        guard let l = node.left else { return .onlyRight }
        guard let r = node.right else { return .onlyLeft }
        if l.failed || r.failed { return .unreadable }
        guard l.kind == r.kind else { return .different }
        switch l.kind {
        case .folder: return roll(node)
        case .file: return l.bytes == r.bytes ? .pending : .different
        case .link: return l.linkTarget == r.linkTarget ? .same : .different
        case .other: return .same
        }
    }

    private static func roll(_ node: CompareNode) -> CompareNode.State {
        let states = node.children.map(\.state)
        if states.contains(where: { $0 == .different || $0 == .onlyLeft || $0 == .onlyRight }) { return .different }
        if states.contains(.unreadable) { return .unreadable }
        return states.contains(.pending) ? .pending : .same
    }

    /// After the contents are known: folders take their state from what's inside.
    static func settle(_ node: CompareNode) {
        node.children.forEach(settle)
        if node.bothFolders, node.left?.failed != true, node.right?.failed != true { node.state = roll(node) }
        node.hasDifference = node.state != .same && node.state != .pending || node.createdDiffers || node.modifiedDiffers
            || node.children.contains { $0.hasDifference }
    }

    static func summarize(_ root: CompareNode) -> CompareSummary {
        var s = CompareSummary()
        s.leftFiles = root.left?.files ?? 0; s.rightFiles = root.right?.files ?? 0
        s.leftFolders = root.left?.folders ?? 0; s.rightFolders = root.right?.folders ?? 0
        s.leftBytes = root.left?.bytes ?? 0; s.rightBytes = root.right?.bytes ?? 0
        func items(_ side: CompareSide) -> Int { side.isFolder ? side.files + side.folders + 1 : 1 }
        func walk(_ node: CompareNode) {
            switch node.state {
            case .onlyLeft where node.left != nil:
                s.onlyLeft.append(node); s.onlyLeftItems += items(node.left!); s.onlyLeftBytes += node.left!.bytes
                return
            case .onlyRight where node.right != nil:
                s.onlyRight.append(node); s.onlyRightItems += items(node.right!); s.onlyRightBytes += node.right!.bytes
                return
            case .unreadable where node.children.allSatisfy({ $0.state != .unreadable }): s.unreadable += 1
            case .pending where !node.isFolder: s.pending += 1
            case .different where !node.bothFolders: s.different += 1
            default: break
            }
            if node.createdDiffers { s.createdDiffer += 1 }
            if node.modifiedDiffers { s.modifiedDiffer += 1 }
            node.children.forEach(walk)
        }
        walk(root)
        return s
    }

    // MARK: Contents

    /// The pairs of files that still need reading.
    static func pending(_ node: CompareNode) -> [CompareNode] {
        (node.state == .pending && !node.isFolder ? [node] : []) + node.children.flatMap(pending)
    }

    /// Whether two files hold the same bytes; nil if one can't be read (or you stopped).
    static func sameBytes(_ a: URL, _ b: URL, cancelled: () -> Bool, read: (Int) -> Void) -> Bool? {
        guard let x = try? FileHandle(forReadingFrom: a), let y = try? FileHandle(forReadingFrom: b) else { return nil }
        defer { try? x.close(); try? y.close() }
        while !cancelled() {
            let chunks: (Data, Data)? = autoreleasepool {
                do { return (try x.read(upToCount: 4 << 20) ?? Data(), try y.read(upToCount: 4 << 20) ?? Data()) }   // nil means the end
                catch { return nil }
            }
            guard let (p, q) = chunks else { return nil }
            read(p.count)
            if p != q { return false }
            if p.isEmpty { return true }
        }
        return nil
    }

    // MARK: Copying what's missing

    /// Where each missing item goes: the same place inside the other folder.
    static func copyPlan(_ nodes: [CompareNode], toRight: Bool) -> [(from: URL, to: URL)] {
        nodes.compactMap { node in
            guard let from = (toRight ? node.left : node.right)?.url,
                  let into = (toRight ? node.parent?.right : node.parent?.left)?.url else { return nil }
            return (from, into.appendingPathComponent(node.name))
        }
    }
}

/// One comparison running in the background. Its callbacks arrive on the main thread.
final class CompareRun: @unchecked Sendable {
    struct Progress { var scanning = true; var read: Int64 = 0; var total: Int64 = 0; var differentSoFar = 0 }
    private let lock = NSLock()
    private var stopped = false
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func stop() { lock.lock(); stopped = true; lock.unlock() }

    /// `scanned` gets the tree once the names and sizes are in; `done` once it's finished (or you stopped).
    /// Without `readContents`, files of equal size are judged by their modified date.
    func start(left: URL, right: URL, readContents: Bool, scanned: @escaping @Sendable (CompareNode) -> Void,
               progress: @escaping @Sendable (Progress) -> Void, done: @escaping @Sendable () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let l = Comparer.scan(left) { isStopped }, r = Comparer.scan(right) { isStopped }
            let top = Comparer.merge(name: left.lastPathComponent, left: l, right: r)
            Comparer.settle(top)
            var work = Comparer.pending(top)
            if !readContents {
                for node in work { node.state = node.modifiedDiffers ? .different : .same }
                Comparer.settle(top)
                work = []
            }
            DispatchQueue.main.async { scanned(top) }
            let total = work.reduce(Int64(0)) { $0 + ($1.left?.bytes ?? 0) }
            var read: Int64 = 0, different = 0, last = Date.distantPast
            var answers: [(CompareNode, CompareNode.State)] = []
            for node in work {
                if isStopped { break }
                guard let a = node.left?.url, let b = node.right?.url else { continue }
                let same = Comparer.sameBytes(a, b, cancelled: { isStopped }) { n in
                    read += Int64(n)
                    if Date().timeIntervalSince(last) > 0.15 {
                        last = Date()
                        let p = Progress(scanning: false, read: read, total: total, differentSoFar: different)
                        DispatchQueue.main.async { progress(p) }
                    }
                }
                if isStopped { break }
                if same == false { different += 1 }
                answers.append((node, same == nil ? .unreadable : same! ? .same : .different))
            }
            let finished = answers
            DispatchQueue.main.async {
                for (node, state) in finished { node.state = state }
                Comparer.settle(top)
                done()
            }
        }
    }
}
