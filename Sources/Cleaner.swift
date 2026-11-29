// Clean Up: one walk over a folder or drive that finds the biggest files, exact duplicates and leftover junk
// (caches, logs, crash reports, build products, half-finished downloads, old installers). Duplicates are confirmed
// byte for byte with SHA-256, never by name or size alone. Cloud files that aren't downloaded are left alone, so a
// scan never pulls anything from iCloud or Dropbox. Runs off the main thread; nothing is changed here.

import Foundation
import CryptoKit
import UniformTypeIdentifiers

struct CleanItem: @unchecked Sendable {
    let url: URL
    let size: Int64
    let modified: Date?
    let isFolder: Bool
    var why: String              // what it is, in a sentence
    var safe = false             // junk that's safe to remove: ticked from the start
}

struct DuplicateGroup: @unchecked Sendable {
    let size: Int64              // of one copy
    var copies: [CleanItem]
    var wasted: Int64 { size * Int64(max(0, copies.count - 1)) }
}

final class CleanScan: @unchecked Sendable {
    struct Progress { var files = 0; var bytes: Int64 = 0; var folder = ""; var phase = "Looking at files" }
    struct Result {
        var biggest: [CleanItem] = []
        var duplicates: [DuplicateGroup] = []
        var junk: [CleanItem] = []
        var files = 0
        var stopped = false
        var unreadable = 0
    }

    let root: URL
    var minDuplicate: Int64 = 1_000_000          // smaller duplicates aren't worth the hashing
    var minBig: Int64 = 1_000_000
    var biggestCount = 400
    private let lock = NSLock()
    private var current = Progress()
    private var stopFlag = false

    init(root: URL) { self.root = root }

    func stop() { lock.lock(); stopFlag = true; lock.unlock() }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopFlag }
    var progress: Progress { lock.lock(); defer { lock.unlock() }; return current }
    private func update(_ change: (inout Progress) -> Void) { lock.lock(); change(&current); lock.unlock() }

    private static let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey,
        .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey]

    /// Never walked: the system, virtual memory, other drives (when scanning the startup disk) and Time Machine.
    private static let skipped: Set<String> = ["/System", "/private/var/vm", "/Volumes", "/dev", "/cores", "/private/var/db",
        "/Library/Apple", "/.Spotlight-V100", "/.fseventsd", "/.DocumentRevisions-V100", "/.MobileBackups", "/.Trashes"]

    func run() -> Result {
        var result = Result()
        var big: [CleanItem] = []
        var bySize: [Int64: [URL]] = [:]
        var dates: [String: Date] = [:]
        let home = Home.url.path
        let library = home + "/Library"
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: Self.keys, options: [],
                                         errorHandler: { [weak self] _, _ in self?.unreadable += 1; return true }) else { return result }
        var lastShown = Date()
        while let url = walker.nextObject() as? URL {
            if isStopped { result.stopped = true; break }
            let path = url.path
            if Self.skipped.contains(path) || path == home + "/.Trash" { walker.skipDescendants(); continue }
            guard let v = try? url.resourceValues(forKeys: Set(Self.keys)), v.isSymbolicLink != true else { continue }
            if v.isDirectory == true {
                if Date().timeIntervalSince(lastShown) > 0.15 { lastShown = Date(); update { $0.folder = path } }
                // A package (an app, a Photos library, a virtual machine) counts as one item, like in the file list.
                if v.isPackage == true {
                    walker.skipDescendants()
                    if path.hasSuffix(".app") { continue }      // apps belong to Uninstall Apps
                    let size = Uninstall.size(of: url)
                    if size >= minBig { big.append(CleanItem(url: url, size: size, modified: v.contentModificationDate, isFolder: true, why: "")) }
                    update { $0.bytes += size }
                    continue
                }
                // Project folders full of small files never hold anything big worth listing one by one.
                let name = url.lastPathComponent
                if name == ".git" || name == "node_modules" || name == ".venv" || name == "__pycache__" {
                    walker.skipDescendants()
                    let size = Uninstall.size(of: url)
                    if size >= minBig { big.append(CleanItem(url: url, size: size, modified: v.contentModificationDate, isFolder: true, why: "")) }
                    update { $0.bytes += size }
                }
                continue
            }
            guard v.isRegularFile == true else { continue }
            if Self.isDataless(path) { continue }          // in the cloud only: reading it would download it
            let size = Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0)
            let length = Int64(v.fileSize ?? 0)
            result.files += 1
            update { $0.files += 1; $0.bytes += size }
            if size >= minBig { big.append(CleanItem(url: url, size: size, modified: v.contentModificationDate, isFolder: false, why: "")) }
            // Duplicates only among your own files: not app data in Library, nor hidden folders.
            if length >= minDuplicate, !path.hasPrefix(library + "/"), !path.contains("/."), path.hasPrefix(home + "/") || root.path != "/" {
                bySize[length, default: []].append(url)
                if let d = v.contentModificationDate { dates[path] = d }
            }
            if let junk = Junk.loose(url, size: size, modified: v.contentModificationDate) { result.junk.append(junk) }
        }
        result.unreadable = unreadable
        if result.stopped { return result }

        result.biggest = Array(big.sorted { $0.size > $1.size }.prefix(biggestCount))
        update { $0.phase = "Comparing possible duplicates"; $0.folder = "" }
        result.duplicates = duplicates(bySize, dates)
        if isStopped { result.stopped = true; return result }
        update { $0.phase = "Looking for caches and leftovers" }
        let fixed = Junk.fixed(inside: root)
        let loose = result.junk.filter { l in !fixed.contains { $0.isFolder && l.url.path.hasPrefix($0.url.path + "/") } }
        result.junk = fixed + loose
        result.junk.sort { $0.size > $1.size }
        return result
    }

    private var unreadable = 0

    /// Files with identical bytes: same length first, then the first and last 64 KB, then the whole file.
    private func duplicates(_ bySize: [Int64: [URL]], _ dates: [String: Date]) -> [DuplicateGroup] {
        var groups: [DuplicateGroup] = []
        let candidates = bySize.filter { $0.value.count > 1 }.sorted { $0.key > $1.key }
        var checked = 0
        for (length, urls) in candidates {
            if isStopped { break }
            checked += 1
            update { $0.folder = "\(checked) of \(candidates.count) sizes" }
            // Hard links are one file under two names, not a copy.
            var seenInodes = Set<UInt64>()
            let distinct = urls.filter { url in
                var st = stat()
                guard stat(url.path, &st) == 0 else { return false }
                return seenInodes.insert(UInt64(st.st_ino)).inserted
            }
            guard distinct.count > 1 else { continue }
            var byEnds: [Data: [URL]] = [:]
            for url in distinct { if let h = Self.ends(url, length) { byEnds[h, default: []].append(url) } }
            for (_, sameEnds) in byEnds where sameEnds.count > 1 {
                var byHash: [Data: [URL]] = [:]
                for url in sameEnds {
                    if isStopped { return groups }
                    update { $0.phase = "Comparing possible duplicates"; $0.folder = url.lastPathComponent }
                    if let h = Self.hash(url) { byHash[h, default: []].append(url) }
                }
                for (_, same) in byHash where same.count > 1 {
                    let copies = same.map { CleanItem(url: $0, size: length, modified: dates[$0.path], isFolder: false, why: "") }
                        .sorted { ($0.modified ?? .distantFuture) < ($1.modified ?? .distantFuture) }
                    groups.append(DuplicateGroup(size: length, copies: copies))
                }
            }
        }
        return groups.sorted { $0.wasted > $1.wasted }
    }

    private static func ends(_ url: URL, _ length: Int64) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var data = (try? h.read(upToCount: 65536)) ?? Data()
        if length > 131072 {
            try? h.seek(toOffset: UInt64(length - 65536))
            data.append((try? h.read(upToCount: 65536)) ?? Data())
        }
        return Data(SHA256.hash(data: data))
    }

    private static func hash(_ url: URL) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var sha = SHA256()
        while true {
            guard let chunk = try? h.read(upToCount: 4 << 20), !chunk.isEmpty else { break }
            sha.update(data: chunk)
        }
        return Data(sha.finalize())
    }

    /// iCloud Drive, Dropbox and OneDrive keep placeholders whose bytes are only in the cloud.
    static func isDataless(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_flags & 0x40000000) != 0     // SF_DATALESS
    }
}

/// Things that are safe, or nearly safe, to remove, and why.
enum Junk {
    /// Known places, when the scan covers them: caches, logs, crash reports, Xcode and package-manager leftovers.
    static func fixed(inside root: URL) -> [CleanItem] {
        let home = Home.url
        guard root.path == "/" || home.path == root.path || home.path.hasPrefix(root.path + "/") else { return [] }
        let lib = home.appendingPathComponent("Library")
        var out: [CleanItem] = []
        let fm = FileManager.default
        func add(_ url: URL, _ why: String, safe: Bool = true, min: Int64 = 1_000_000) {
            guard fm.fileExists(atPath: url.path) else { return }
            let size = Uninstall.size(of: url)
            guard size >= min else { return }
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            out.append(CleanItem(url: url, size: size, modified: date, isFolder: isDir.boolValue, why: why, safe: safe))
        }
        func each(_ dir: URL, _ why: (String) -> String, safe: Bool = true, skip: (String) -> Bool = { _ in false }) {
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where !name.hasPrefix(".") && !skip(name) {
                add(dir.appendingPathComponent(name), why(name), safe: safe)
            }
        }
        // Apple's own caches are guarded by macOS and come straight back; other apps rebuild theirs.
        each(lib.appendingPathComponent("Caches"), { "Cache of \(Explain.appName(forID: $0) ?? $0). The app rebuilds it when needed; quit the app first." },
             skip: { $0.hasPrefix("com.apple.") || $0 == "CloudKit" || $0 == "FamilyCircle" })
        each(lib.appendingPathComponent("Logs"), { "Log files from \(Explain.appName(forID: $0) ?? $0). Only useful for troubleshooting." },
             skip: { $0 == "DiagnosticReports" || $0.hasPrefix("com.apple.") })
        add(lib.appendingPathComponent("Logs/DiagnosticReports"), "Crash reports. Only useful when reporting a bug.", min: 200_000)
        let xcode = lib.appendingPathComponent("Developer/Xcode")
        add(xcode.appendingPathComponent("DerivedData"), "Xcode build products and indexes. Xcode rebuilds them on the next build.")
        each(xcode.appendingPathComponent("iOS DeviceSupport"), { "Debug symbols for iOS \($0). Xcode downloads them again when you connect that device." })
        each(xcode.appendingPathComponent("watchOS DeviceSupport"), { "Debug symbols for watchOS \($0). Downloaded again when needed." })
        add(xcode.appendingPathComponent("Archives"), "Xcode archives of apps you built. Needed to read crash reports from those builds; keep the recent ones.", safe: false)
        add(lib.appendingPathComponent("Developer/CoreSimulator/Caches"), "Simulator caches. Rebuilt when you run a simulator.")
        each(lib.appendingPathComponent("iTunes/iPhone Software Updates"), { "iPhone software update (\($0)). Downloaded again if ever needed." })
        each(lib.appendingPathComponent("Application Support/MobileSync/Backup"),
             { _ in "Backup of an iPhone or iPad made by this Mac. Check it's not your only backup before removing." }, safe: false)
        add(lib.appendingPathComponent("Containers/com.apple.mail/Data/Library/Mail Downloads"), "Attachments Mail saved when you opened them. They're still in the emails.")
        add(home.appendingPathComponent(".npm/_cacache"), "npm's download cache. Packages download again when needed.")
        add(home.appendingPathComponent(".gradle/caches"), "Gradle build cache. Rebuilt by the next build.")
        add(home.appendingPathComponent(".cache/pip"), "pip's download cache for Python packages.")
        add(home.appendingPathComponent(".cache/huggingface"), "Downloaded AI models from Hugging Face. They download again when a program needs them, which can take long.", safe: false)
        add(home.appendingPathComponent(".cocoapods/repos"), "CocoaPods spec repositories. Downloaded again by pod install.")
        add(home.appendingPathComponent(".m2/repository"), "Maven's downloaded Java libraries. Downloaded again by the next build.", safe: false)
        add(home.appendingPathComponent("Library/Containers/com.docker.docker/Data/vms"), "Docker's virtual disk with every image and container. Clean it from Docker instead.", safe: false)
        return out
    }

    private static let partial: Set<String> = ["crdownload", "part", "partial", "download", "opdownload", "tmp", "temp"]
    private static let installers: Set<String> = ["dmg", "pkg", "mpkg", "iso", "xip"]

    /// Junk recognised by its name wherever the scan meets it.
    static func loose(_ url: URL, size: Int64, modified: Date?) -> CleanItem? {
        let name = url.lastPathComponent, ext = url.pathExtension.lowercased()
        let age = modified.map { Date().timeIntervalSince($0) / 86400 } ?? 0
        if partial.contains(ext), age > 2 {
            return CleanItem(url: url, size: size, modified: modified, isFolder: false,
                             why: ext == "tmp" || ext == "temp" ? "A temporary file left behind by a program, \(Int(age)) days old." : "An unfinished download, \(Int(age)) days old. It can't be opened.", safe: true)
        }
        if name.hasPrefix("~$"), size < 1_000_000 {
            return CleanItem(url: url, size: size, modified: modified, isFolder: false, why: "A lock file Microsoft Office leaves while a document is open. Left over from a crash.", safe: true)
        }
        if installers.contains(ext), age > 30, url.deletingLastPathComponent().lastPathComponent == "Downloads" {
            return CleanItem(url: url, size: size, modified: modified, isFolder: false,
                             why: "An installer downloaded \(Int(age)) days ago. Once the app is installed, it isn't needed.", safe: ext != "iso")
        }
        return nil
    }
}
