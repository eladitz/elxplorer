// Reading inside compressed files with the system's tar (libarchive): zip, tar and its compressed
// forms, 7z, rar and more. Nothing to bundle, and it refuses paths that climb out of the folder it
// extracts into, so an archive can't write anywhere else.

import Foundation
import Darwin

/// One file or folder inside an archive. Built in the background, read-only afterwards.
final class ArchiveNode: @unchecked Sendable {
    let name: String
    let path: String   // exactly as the archive spells it, which is what tar has to be asked for
    var isFolder: Bool
    var size: Int64 = 0
    var children: [ArchiveNode] = []
    weak var parent: ArchiveNode?

    init(name: String, path: String, isFolder: Bool, parent: ArchiveNode?) {
        self.name = name
        self.path = path
        self.isFolder = isFolder
        self.parent = parent
    }

    /// Where tar puts this inside the folder it extracts into.
    var extractedPath: String { Archive.components(of: path).joined(separator: "/") }
}

struct ArchiveContents: @unchecked Sendable {
    var top: [ArchiveNode] = []
    var files = 0, folders = 0
    var bytes: Int64 = 0
}

struct ArchiveError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum Archive {
    static let extensions: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz", "lzma", "7z", "rar", "cpio", "jar", "iso", "xar"]

    /// Runs tar and waits. `started` receives the process, so a listing nobody wants any more can be stopped.
    private static func tar(_ arguments: [String], started: ((Process) -> Void)? = nil) throws -> (status: Int32, output: Data, errors: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        process.environment = ["LC_ALL": "en_US.UTF-8"]   // otherwise names that aren't plain ASCII come back as ????
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice     // a password prompt fails instead of waiting forever
        try process.run()
        started?(process)
        var message = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            message = errors.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, data, String(decoding: message, as: UTF8.self))
    }

    static func components(of path: String) -> [String] {
        path.split(separator: "/").map(String.init).filter { $0 != "." }
    }

    // MARK: Listing

    static func list(_ url: URL, started: ((Process) -> Void)? = nil) throws -> ArchiveContents {
        let result = try tar(["-tvf", url.path], started: started)
        guard result.status == 0 else { throw failure(result.errors, doing: "read") }
        return parse(String(decoding: result.output, as: UTF8.self))
    }

    static func parse(_ listing: String) -> ArchiveContents {
        var contents = ArchiveContents()
        var folders: [String: ArchiveNode] = [:]
        for line in listing.split(separator: "\n") {
            guard let entry = entry(line) else { continue }
            let parts = components(of: entry.path)
            // tar won't write through "..", so there'd be nothing to hand over. The rest is Mac clutter zip files carry.
            guard !parts.isEmpty, !parts.contains(".."), parts[0] != "__MACOSX", parts.last != ".DS_Store" else { continue }

            var parent: ArchiveNode?
            var key = ""
            for (index, name) in parts.dropLast().enumerated() {
                key += (index == 0 ? "" : "/") + name
                if let known = folders[key] { parent = known; continue }
                // A folder the archive never lists by itself is named by how its contents spell it.
                let spelled = spelling(of: index + 1, componentsIn: entry.path)
                let folder = ArchiveNode(name: name, path: spelled, isFolder: true, parent: parent)
                folders[key] = folder
                add(folder, under: parent, to: &contents)
                contents.folders += 1
                parent = folder
            }
            let name = parts[parts.count - 1]
            let full = key.isEmpty ? name : key + "/" + name
            if entry.isFolder {
                if folders[full] == nil {
                    let folder = ArchiveNode(name: name, path: trimmed(entry.path), isFolder: true, parent: parent)
                    folders[full] = folder
                    add(folder, under: parent, to: &contents)
                    contents.folders += 1
                }
            } else {
                let file = ArchiveNode(name: name, path: entry.path, isFolder: false, parent: parent)
                file.size = entry.size
                add(file, under: parent, to: &contents)
                contents.files += 1
                contents.bytes += entry.size
            }
        }
        sort(&contents.top)
        return contents
    }

    private static func add(_ node: ArchiveNode, under parent: ArchiveNode?, to contents: inout ArchiveContents) {
        if let parent { parent.children.append(node) } else { contents.top.append(node) }
    }

    private static func sort(_ nodes: inout [ArchiveNode]) {
        nodes.sort { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        for node in nodes where node.isFolder { sort(&node.children) }
    }

    private static func trimmed(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// The start of `path` up to and including its nth real component, leading "./" and all.
    private static func spelling(of count: Int, componentsIn path: String) -> String {
        var seen = 0
        var built = ""
        for piece in path.split(separator: "/", omittingEmptySubsequences: false) {
            built += (built.isEmpty && !path.hasPrefix("/") ? "" : "/") + piece
            if !piece.isEmpty, piece != "." { seen += 1 }
            if seen == count { break }
        }
        return built
    }

    /// One line of `tar -tv`: mode, links, owner, group, size, month, day, time or year, then the name.
    private static func entry(_ line: Substring) -> (path: String, size: Int64, isFolder: Bool)? {
        var rest = line
        var fields: [Substring] = []
        for _ in 0..<8 {
            rest = rest.drop { $0 == " " }
            guard let end = rest.firstIndex(of: " ") else { return nil }
            fields.append(rest[..<end])
            rest = rest[rest.index(after: end)...]
        }
        guard let kind = fields[0].first, !rest.isEmpty else { return nil }
        var name = String(rest)
        if kind == "l", let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
        if kind == "h", let link = name.range(of: " link to ") { name = String(name[..<link.lowerBound]) }
        name = unescaped(name)
        return (kind == "d" ? trimmed(name) : name, Int64(fields[4]) ?? 0, kind == "d" || name.hasSuffix("/"))
    }

    /// tar writes control characters and backslashes in the listing as \n, \\, \012 and so on.
    static func unescaped(_ name: String) -> String {
        guard name.contains("\\") else { return name }
        let bytes = Array(name.utf8)
        var out: [UInt8] = []
        var i = 0
        let named: [UInt8: UInt8] = [0x61: 7, 0x62: 8, 0x66: 12, 0x6E: 10, 0x72: 13, 0x74: 9, 0x76: 11, 0x5C: 0x5C]
        while i < bytes.count {
            guard bytes[i] == 0x5C, i + 1 < bytes.count else { out.append(bytes[i]); i += 1; continue }
            let next = bytes[i + 1]
            if let plain = named[next] {
                out.append(plain)
                i += 2
            } else if i + 3 < bytes.count, bytes[(i + 1)...(i + 3)].allSatisfy({ (0x30...0x37).contains($0) }) {
                out.append(UInt8(truncatingIfNeeded: Int(bytes[i + 1] - 0x30) << 6 | Int(bytes[i + 2] - 0x30) << 3 | Int(bytes[i + 3] - 0x30)))
                i += 4
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: Extracting

    /// Takes one file or folder out of `archive` and leaves it at `destination`, never over something already there.
    static func extract(_ node: ArchiveNode, from archive: URL, to destination: URL) throws {
        let fm = FileManager.default
        // On the destination's disk when possible, so the last step is a rename rather than a second copy.
        let temp = (try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true))
            ?? fm.temporaryDirectory.appendingPathComponent("Elxplorer-" + UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        // A single file can stop at the first match instead of reading the rest of the archive.
        let result = try tar(["-x"] + (node.isFolder ? [] : ["-q"]) + ["-f", archive.path, "-C", temp.path, "--", pattern(node.path)])
        let extracted = temp.appendingPathComponent(node.extractedPath)
        guard result.status == 0, (try? fm.attributesOfItem(atPath: extracted.path)) != nil else {
            throw failure(result.errors, doing: "extract")
        }
        let target = available(destination)
        try fm.moveItem(at: extracted, to: target)
        inheritQuarantine(from: archive, to: target)
    }

    /// tar reads what it's asked for as a pattern, and a file can really be called "a*b [1].txt".
    static func pattern(_ path: String) -> String {
        var out = ""
        for character in path {
            if "*?[]\\^$".contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    private static func available(_ wanted: URL) -> URL {
        let fm = FileManager.default
        guard (try? fm.attributesOfItem(atPath: wanted.path)) != nil else { return wanted }
        let folder = wanted.deletingLastPathComponent()
        let ext = wanted.pathExtension
        let base = wanted.deletingPathExtension().lastPathComponent
        var n = 2
        while true {
            let name = base + " \(n)" + (ext.isEmpty ? "" : "." + ext)
            let next = folder.appendingPathComponent(name)
            if (try? fm.attributesOfItem(atPath: next.path)) == nil { return next }
            n += 1
        }
    }

    /// What came out of a downloaded archive is as untrusted as the archive was, so Gatekeeper still checks it.
    private static func inheritQuarantine(from archive: URL, to target: URL) {
        let name = "com.apple.quarantine"
        let size = getxattr(archive.path, name, nil, 0, 0, 0)
        guard size > 0 else { return }
        var value = [UInt8](repeating: 0, count: size)
        guard getxattr(archive.path, name, &value, size, 0, 0) == size else { return }
        var paths = [target.path]
        if let walk = FileManager.default.enumerator(atPath: target.path) {
            for case let relative as String in walk { paths.append(target.path + "/" + relative) }
        }
        for path in paths { setxattr(path, name, value, size, 0, XATTR_NOFOLLOW) }
    }

    private static func failure(_ errors: String, doing verb: String) -> ArchiveError {
        let text = errors.lowercased()
        if text.contains("passphrase") || text.contains("encrypt") { return ArchiveError("This archive is password-protected.") }
        // tar's own words mean little here: a plain .gz of one file gets "missing type keyword in mtree specification".
        return ArchiveError(verb == "read" ? "Can't look inside this file. It may be damaged, or be one compressed file rather than an archive."
                                           : "Couldn't extract this from the archive. It may be damaged.")
    }
}
