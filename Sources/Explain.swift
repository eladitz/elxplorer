// What a file is, in one sentence, from where it lives and what kind of file it is: "Data of Slack",
// "Docker's virtual disk", "An installer: safe to delete once the app is installed". Works offline;
// the AI check (AICheck.swift) is for when this isn't enough.

import Foundation
import UniformTypeIdentifiers

enum Explain {
    /// Installed apps by bundle identifier, for naming the owners of Library folders. Filled once, off the main thread.
    nonisolated(unsafe) private static var appsByID: [String: String] = [:]
    private static let appsLock = NSLock()
    static func loadApps() {
        let apps = Uninstall.scan()
        var map: [String: String] = [:]
        for app in apps where !app.bundleID.isEmpty { map[app.bundleID.lowercased()] = app.name }
        appsLock.lock(); appsByID = map; appsLock.unlock()
    }

    /// "com.tinyspeck.slackmacgap.ShipIt" → "Slack"; nil if no installed app matches.
    static func appName(forID raw: String) -> String? {
        var id = raw.lowercased()
        for suffix in [".plist", ".savedstate", ".binarycookies"] where id.hasSuffix(suffix) { id.removeLast(suffix.count) }
        if id.hasPrefix("group.") { id.removeFirst(6) }
        appsLock.lock(); defer { appsLock.unlock() }
        while true {
            if let name = appsByID[id] { return name }
            guard let dot = id.lastIndex(of: "."), id[..<dot].contains(".") else { return nil }
            id = String(id[..<dot])
        }
    }

    static func describe(_ url: URL, isFolder: Bool) -> String {
        let path = url.path
        let home = Home.url.path
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let lib = home + "/Library/"

        // Where it lives says the most.
        func owner(after prefix: String) -> String? {
            guard path.hasPrefix(prefix) else { return nil }
            let first = String(path.dropFirst(prefix.count).split(separator: "/").first ?? "")
            return appName(forID: first) ?? first
        }
        if path.hasPrefix(home + "/.Trash/") { return "Already in the Trash." }
        if let app = owner(after: lib + "Containers/") { return "Data kept by \(app) (its private container). Removing it resets the app." }
        if let app = owner(after: lib + "Group Containers/") { return "Data shared between apps from the same developer (\(app))." }
        if let app = owner(after: lib + "Caches/") { return "Cache of \(app). Rebuilt by the app when needed." }
        if path.hasPrefix(lib + "Mobile Documents/") { return "A file in iCloud Drive. Deleting it removes it from all your devices." }
        if path.hasPrefix(lib + "CloudStorage/") { return "A file in a cloud folder (Dropbox, OneDrive, Google Drive). Deleting it deletes it in the cloud too." }
        if path.hasPrefix(lib + "Developer/CoreSimulator/") { return "An iPhone simulator's data, used by Xcode. Manage it in Xcode › Devices and Simulators." }
        if path.hasPrefix(lib + "Developer/") { return "Developer tools data (Xcode)." }
        if path.hasPrefix(lib + "Application Support/MobileSync/Backup") { return "A backup of an iPhone or iPad. Check it isn't your only backup." }
        if path.hasPrefix(lib + "Messages/") { return "Messages attachments and history. Delete from the Messages app instead." }
        if path.hasPrefix(lib + "Mail/") { return "Your Mail messages and mailboxes. Delete from the Mail app instead." }
        if let app = owner(after: lib + "Application Support/") { return "Data kept by \(app). Removing it may lose that app's settings or content." }
        if path.hasPrefix(lib) { return "Part of an app's or macOS's data in your Library." }
        if path.contains("/node_modules") { return "JavaScript packages for a project. Safe to delete if you don't work on it now; npm install brings them back." }
        if name == ".git" { return "The Git history of a project. Deleting it loses the project's version history." }
        if name == ".venv" { return "A Python virtual environment for a project. It can be recreated from the project's requirements." }
        if path.hasPrefix("/Library/") || path.hasPrefix("/usr/") || path.hasPrefix("/opt/") || path.hasPrefix("/private/") {
            return "A system or program file outside your home folder. Leave it unless you know what installed it."
        }

        // Then the kind of file.
        switch ext {
        case "photoslibrary": return "Your Photos library: every photo and video in the Photos app. Keep it, or move it to another drive from Photos."
        case "musiclibrary": return "Your Music library database."
        case "fcpbundle": return "A Final Cut Pro library: projects, media and renders. Delete renders from Final Cut to save space."
        case "dmg": return "A disk image, usually an app installer. Safe to delete once the app is installed."
        case "pkg", "mpkg": return "An installer package. Safe to delete once installed."
        case "iso", "img": return "A disk image (often an operating system installer)."
        case "ipsw": return "An iPhone or iPad software update. Downloaded again when needed."
        case "xip": return "An Xcode download. Safe to delete once Xcode is installed."
        case "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz": return "A compressed archive. It may be the only copy of what's inside, so check before deleting."
        case "sparsebundle", "sparseimage": return "A disk image that grows as it's filled, often a backup. Check before deleting."
        case "vmdk", "vdi", "qcow2", "vhd", "vhdx", "pvm", "vmwarevm", "utm": return "A virtual machine's disk: a whole computer with its files. Delete only if you don't need that machine."
        case "raw" where name == "Docker.raw": return "Docker's virtual disk with every image and container. Clean it from Docker instead."
        case "safetensors", "gguf", "ckpt", "pt", "pth", "onnx", "bin" where size(url) > 500_000_000: return "AI model weights. They can be downloaded again by the program that uses them."
        case "log": return "A log file. Only useful for troubleshooting."
        case "crash", "ips": return "A crash report."
        case "mov", "mp4", "m4v", "mkv", "avi", "mxf", "braw", "r3d", "mts": return "A video. Make sure it's backed up before deleting."
        case "psd", "psb": return "A Photoshop document."
        case "prproj": return "A Premiere Pro project."
        case "aep": return "An After Effects project."
        case "drp": return "A DaVinci Resolve project."
        case "blend": return "A Blender 3D scene."
        case "stl", "3mf", "obj", "step", "stp": return "A 3D model."
        case "gcode", "bgcode": return "A sliced print file for a 3D printer. It can be sliced again from the model."
        case "pdf": return "A PDF document."
        case "sqlite", "db": return "A database file used by a program."
        default: break
        }
        if isFolder { return "A folder." }
        if let type = UTType(filenameExtension: ext), let d = type.localizedDescription {
            return d.prefix(1).uppercased() + d.dropFirst() + "."
        }
        return ext.isEmpty ? "A file with no extension." : "A .\(ext) file."
    }

    private static func size(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }
}
