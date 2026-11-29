// Uninstalling apps: finds what's installed, says who made each one, and gathers the files an app leaves behind in
// the Library folders (settings, caches, containers, helpers that start at login, installer receipts) so they can go
// to the Trash together. Only names that clearly belong to the app are ticked; looser matches, such as a shared
// container from the same developer, are listed but left for you to decide. Nothing is ever deleted outright.

import AppKit
import Security

struct InstalledApp: @unchecked Sendable {
    let url: URL
    let name: String
    let bundleID: String
    let executable: String?
    let version: String
    let category: String?        // "Developer Tools"
    let copyright: String?
    let developer: String?       // from the code signature, else the copyright line: "Google LLC"
    let teamID: String?
    let fromAppStore: Bool
    let isApple: Bool
    let protected: Bool          // part of macOS itself (Safari lives on the sealed system volume)
    let lastUsed: Date?
    let ownUninstaller: URL?     // the developer's own remover, such as "Uninstall Resolve.app"
    var size: Int64? = nil

    var isSelf: Bool { bundleID == Bundle.main.bundleIdentifier && Bundle.main.bundleIdentifier != nil }
    var canRemove: Bool { !protected && !isSelf }
    var whyNot: String? {
        protected ? "\(name) is part of macOS and can't be removed." : isSelf ? "This is the app you're using. Drag it to the Trash after quitting." : nil
    }
}

struct Leftover: @unchecked Sendable {
    let url: URL
    let kind: String
    var remove: Bool             // ticked: goes to the Trash
    let note: String?            // why it's left unticked
    let needsPassword: Bool
    var size: Int64? = nil
}

enum Uninstall {
    static var roots: [URL] { [URL(fileURLWithPath: "/Applications"), Home.url.appendingPathComponent("Applications")] }

    // MARK: What's installed

    /// Every app in /Applications and ~/Applications, and in folders inside them two levels down
    /// (DaVinci Resolve, Adobe and Chrome's web apps keep theirs in a folder). Slow-ish: call off the main thread.
    static func scan() -> [InstalledApp] {
        var found: [InstalledApp] = []
        var seen = Set<String>()
        let fm = FileManager.default
        func walk(_ dir: URL, _ depth: Int) {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
            for name in names where !name.hasPrefix(".") {
                let url = dir.appendingPathComponent(name)
                if url.pathExtension.lowercased() == "app" {
                    guard seen.insert(url.resolvingSymlinksInPath().path).inserted, let app = info(url) else { continue }
                    found.append(app)
                } else if depth < 2 {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
                          (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else { continue }
                    walk(url, depth + 1)
                }
            }
        }
        for root in roots { walk(root, 0) }
        return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func info(_ url: URL) -> InstalledApp? {
        let plist = (NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any])
            ?? (NSDictionary(contentsOf: url.appendingPathComponent("Wrapper/Info.plist")) as? [String: Any]) ?? [:]
        let id = plist["CFBundleIdentifier"] as? String ?? ""
        let name = url.deletingPathExtension().lastPathComponent
        let version = (plist["CFBundleShortVersionString"] as? String) ?? (plist["CFBundleVersion"] as? String) ?? ""
        let link = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)).map {
            URL(fileURLWithPath: $0, relativeTo: url.deletingLastPathComponent()).standardizedFileURL.path
        }
        let readOnly = (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
        let protected = readOnly || link?.hasPrefix("/System/") == true
        let (signer, team) = signature(url)
        let copyright = plist["NSHumanReadableCopyright"] as? String
        let apple = id.hasPrefix("com.apple.")
        return InstalledApp(
            url: url, name: name, bundleID: id, executable: plist["CFBundleExecutable"] as? String,
            version: version, category: category(plist["LSApplicationCategoryType"] as? String),
            copyright: copyright, developer: apple ? "Apple" : signer ?? developer(fromCopyright: copyright),
            teamID: team, fromAppStore: FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/_MASReceipt/receipt").path),
            isApple: apple, protected: protected,
            lastUsed: NSMetadataItem(url: url)?.value(forAttribute: "kMDItemLastUsedDate") as? Date,
            ownUninstaller: uninstaller(beside: url, name: name))
    }

    /// Who signed it: "Developer ID Application: Google LLC (EQHXZ8M8AV)" → "Google LLC", and the team ID.
    static func signature(_ url: URL) -> (String?, String?) {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return (nil, nil) }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return (nil, nil) }
        let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
        guard let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first,
              var who = SecCertificateCopySubjectSummary(leaf) as String? else { return (nil, team) }
        // The App Store re-signs with Apple's own certificate, which says nothing about the maker.
        if who.hasPrefix("Apple Mac OS Application Signing") || who == "Software Signing" { return (nil, team) }
        for prefix in ["Developer ID Application: ", "Apple Development: ", "Apple Distribution: ", "Mac Developer: ", "3rd Party Mac Developer Application: "]
        where who.hasPrefix(prefix) { who.removeFirst(prefix.count) }
        if let paren = who.range(of: " (", options: .backwards), who.hasSuffix(")") { who = String(who[..<paren.lowerBound]) }
        if who.contains("Local Signing") { return (nil, team) }
        return (who, team)
    }

    /// "Copyright © 2012–2024 Spotify AB. All rights reserved." → "Spotify AB".
    static func developer(fromCopyright text: String?) -> String? {
        guard var s = text?.split(separator: "\n").first.map(String.init) else { return nil }
        for junk in ["All rights reserved", "All Rights Reserved", "Copyright", "copyright", "(c)", "(C)", "©", "Inc. and its affiliates"] {
            s = s.replacingOccurrences(of: junk, with: " ")
        }
        s = s.replacingOccurrences(of: "[0-9]{4}\\s*[-–,]?\\s*", with: " ", options: .regularExpression)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " .,;-–").union(.whitespaces))
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return s.count >= 2 && s.count <= 60 ? s : nil
    }

    static func category(_ type: String?) -> String? {
        guard let type, type.hasPrefix("public.app-category.") else { return nil }
        return type.dropFirst("public.app-category.".count).split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// An "Uninstall …" or "Remove …" app the developer put next to this one.
    static func uninstaller(beside app: URL, name: String) -> URL? {
        let dir = app.deletingLastPathComponent()
        let atRoot = roots.contains { $0.standardizedFileURL.path == dir.standardizedFileURL.path }
        let first = name.split(separator: " ").first.map { $0.lowercased() } ?? name.lowercased()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        for other in names where other.lowercased().hasSuffix(".app") && other != app.lastPathComponent {
            let l = other.lowercased()
            guard l.contains("uninstall") || l.hasPrefix("remove ") else { continue }
            // Loose in /Applications, "SanDisk Security Uninstaller" must not be offered for every app.
            if atRoot && !l.contains(first) { continue }
            return dir.appendingPathComponent(other)
        }
        return nil
    }

    // MARK: What it leaves behind

    private struct Place {
        let dir: URL
        let kind: String
        var byName = false        // apps also name these folders after themselves ("Discord", "discord")
        var vendor = false        // background helpers often carry only the developer's prefix ("com.google.keystone")
        var crash = false         // "Discord-2024-05-01-101010.ips"
    }

    private static func places() -> [Place] {
        let user = Home.url.appendingPathComponent("Library")
        let system = URL(fileURLWithPath: "/Library")
        func u(_ p: String) -> URL { user.appendingPathComponent(p) }
        func s(_ p: String) -> URL { system.appendingPathComponent(p) }
        return [
            Place(dir: u("Application Support"), kind: "App data", byName: true),
            Place(dir: u("Caches"), kind: "Cache", byName: true),
            Place(dir: u("Preferences"), kind: "Settings"),
            Place(dir: u("Preferences/ByHost"), kind: "Settings"),
            Place(dir: u("Saved Application State"), kind: "Window state"),
            Place(dir: u("Containers"), kind: "App container"),
            Place(dir: u("Group Containers"), kind: "Shared container"),
            Place(dir: u("Application Scripts"), kind: "Scripts"),
            Place(dir: u("HTTPStorages"), kind: "Web data"),
            Place(dir: u("WebKit"), kind: "Web data"),
            Place(dir: u("Cookies"), kind: "Cookies"),
            Place(dir: u("Logs"), kind: "Logs", byName: true),
            Place(dir: u("Logs/DiagnosticReports"), kind: "Crash report", crash: true),
            Place(dir: u("LaunchAgents"), kind: "Starts at login", vendor: true),
            Place(dir: s("Application Support"), kind: "App data (all users)", byName: true),
            Place(dir: s("Caches"), kind: "Cache (all users)", byName: true),
            Place(dir: s("Preferences"), kind: "Settings (all users)"),
            Place(dir: s("Logs"), kind: "Logs (all users)", byName: true),
            Place(dir: s("LaunchAgents"), kind: "Starts at login (all users)", vendor: true),
            Place(dir: s("LaunchDaemons"), kind: "Background service", vendor: true),
            Place(dir: s("PrivilegedHelperTools"), kind: "Helper tool", vendor: true),
            Place(dir: URL(fileURLWithPath: "/private/var/db/receipts"), kind: "Installer receipt"),
        ]
    }

    private static let generic: Set<String> = ["support", "data", "cache", "caches", "logs", "temp", "tmp", "helper", "update",
        "updater", "app", "apps", "settings", "plugins", "plug-ins", "tools", "utilities", "default", "shared", "common", "launcher",
        "installer", "uninstaller", "electron", "java", "python", "node", "chrome", "google", "microsoft", "adobe", "apple"]

    /// Does this Library entry carry the app's identifier? "com.foo.app", "com.foo.app.plist", "com.foo.app.savedState",
    /// "group.com.foo.app", "TEAMID.com.foo.app".
    static func carries(_ entry: String, _ id: String, team: String?) -> Bool {
        let n = entry.lowercased(), id = id.lowercased()
        guard !id.isEmpty else { return false }
        if n == id || n.hasPrefix(id + ".") { return true }
        if n == "group." + id || n.hasPrefix("group." + id + ".") { return true }
        if let team = team?.lowercased(), n == team + "." + id || n.hasPrefix(team + "." + id + ".") { return true }
        return false
    }

    /// The app itself (or the folder it came in, when that folder holds nothing else), then everything it left
    /// in the Library folders. `among` is every installed app, so files that belong to another one stay out.
    static func leftovers(for app: InstalledApp, among apps: [InstalledApp]) -> [Leftover] {
        let fm = FileManager.default
        let others = apps.filter { $0.url.path != app.url.path }
        var out: [Leftover] = []
        var taken = Set<String>()
        func add(_ url: URL, _ kind: String, remove: Bool, note: String? = nil) {
            guard taken.insert(url.path).inserted else { return }
            let parent = url.deletingLastPathComponent().path
            out.append(Leftover(url: url, kind: kind, remove: remove, note: note, needsPassword: !fm.isWritableFile(atPath: parent)))
        }

        // The app: its folder too, if that folder exists only for it (Adobe Photoshop 2026/, Blackmagic RAW/ has two).
        let dir = app.url.deletingLastPathComponent()
        let atRoot = roots.contains { $0.standardizedFileURL.path == dir.standardizedFileURL.path }
        let siblings = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.lowercased().hasSuffix(".app") && $0 != app.url.lastPathComponent }
        let soloFolder = !atRoot && !dir.lastPathComponent.hasSuffix(".localized") && siblings.allSatisfy { $0.lowercased().contains("uninstall") }
        if soloFolder { add(dir, "App folder", remove: true) } else { add(app.url, "Application", remove: true) }

        guard !app.bundleID.isEmpty else { return out }
        let id = app.bundleID.lowercased()
        let twins = others.filter { $0.bundleID.lowercased() == id }       // Gemini.app and Gemini 2.app share one
        let names = Set([app.name, app.executable].compactMap { $0?.lowercased() }.filter { $0.count >= 4 && !generic.contains($0) })
        let otherNames = Set(others.flatMap { [$0.name, $0.executable].compactMap { $0?.lowercased() } })
        let parts = id.split(separator: ".")
        let vendor = parts.count >= 3 ? parts.prefix(2).joined(separator: ".") : nil
        // Not a developer at all: these prefixes are shared by unrelated apps.
        let appleVendor = vendor.map { ["com.apple", "com.electron", "com.github", "io.github", "org.chromium", "com.google.chrome"].contains($0) } ?? true
        let sameVendor = vendor.map { v in others.filter { $0.bundleID.lowercased().hasPrefix(v + ".") } } ?? []
        let sameVendorNames = list(sameVendor.map(\.name))
        let sameTeam = list(others.filter { $0.teamID != nil && $0.teamID == app.teamID }.map(\.name))
        let sharedNote = twins.isEmpty ? nil : "Also used by \(twins.map(\.url.lastPathComponent).joined(separator: ", ")), which stays installed."

        // Belongs to another installed app with a longer, closer identifier ("com.google.Chrome.app.xyz" isn't Chrome's).
        func claimedByOther(_ entry: String) -> Bool {
            others.contains { $0.bundleID.count > app.bundleID.count && carries(entry, $0.bundleID, team: $0.teamID) }
        }

        for place in places() {
            guard let entries = try? fm.contentsOfDirectory(atPath: place.dir.path) else { continue }
            for entry in entries where !entry.hasPrefix(".") {
                let url = place.dir.appendingPathComponent(entry)
                let lower = entry.lowercased()
                if carries(entry, app.bundleID, team: app.teamID) {
                    if claimedByOther(entry) { continue }
                    add(url, place.kind, remove: sharedNote == nil, note: sharedNote)
                } else if place.byName, names.contains(lower) {
                    let clash = otherNames.contains(lower) ? "Another installed app has the same name." : nil
                    add(url, place.kind, remove: clash == nil && sharedNote == nil, note: clash ?? sharedNote)
                } else if place.crash, names.contains(where: { lower.hasPrefix($0 + "-") || lower.hasPrefix($0 + "_") }) {
                    add(url, place.kind, remove: true)
                } else if place.kind == "Shared container", let team = app.teamID?.lowercased(), !app.isApple, lower.hasPrefix(team + ".") {
                    let alone = !others.contains { $0.teamID?.lowercased() == team }
                    add(url, place.kind, remove: alone, note: alone ? nil : "Shared by \(sameTeam) from the same developer; tick it only if you use none of them.")
                } else if place.vendor, let vendor, !appleVendor, !app.isApple, lower.hasPrefix(vendor + "."), !claimedByOther(entry) {
                    let alone = sameVendor.isEmpty
                    add(url, place.kind, remove: alone, note: alone ? nil : "From the same developer as \(sameVendorNames); it may serve them too.")
                }
            }
        }
        return out
    }

    /// "Edge, OneNote and 4 more".
    private static func list(_ names: [String]) -> String {
        let unique = Array(NSOrderedSet(array: names)) as? [String] ?? names
        switch unique.count {
        case 0: return "other apps"
        case 1: return unique[0]
        case 2: return unique[0] + " and " + unique[1]
        default: return unique[0] + ", " + unique[1] + " and \(unique.count - 2) more"
        }
    }

    // MARK: Sizes

    static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isDirectoryKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        guard values.isDirectory == true else { return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0) }
        var total: Int64 = 0
        let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true })
        while let item = walker?.nextObject() as? URL {
            let v = try? item.resourceValues(forKeys: keys)
            total += Int64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? 0)
        }
        return total
    }

    // MARK: Removing

    /// Quits the app if it's running. False if it's still running after a while (it may be asking to save).
    static func quit(_ app: InstalledApp, force: Bool = false) -> Bool {
        let running = runningCopies(app)
        guard !running.isEmpty else { return true }
        for copy in running { if force { copy.forceTerminate() } else { copy.terminate() } }
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, running.contains(where: { !$0.isTerminated }) {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
        return running.allSatisfy(\.isTerminated)
    }

    /// This copy only: Gemini.app and Gemini 2.app share an identifier.
    static func runningCopies(_ app: InstalledApp) -> [NSRunningApplication] {
        let path = app.url.resolvingSymlinksInPath().path
        return NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID)
            .filter { $0.bundleURL.map { $0.resolvingSymlinksInPath().path == path } ?? true }
    }

    static func isRunning(_ app: InstalledApp) -> Bool { !runningCopies(app).isEmpty }

    /// Moves everything to the Trash. Your own files go the usual way, with Put Back. Files owned by the system
    /// (an app installed as root, /Library helpers) are moved there with your administrator password, through
    /// macOS's own password dialog. Calls back with whatever couldn't be moved and, if any, the reason.
    @MainActor
    static func trash(_ urls: [URL], done: @escaping (_ failed: [URL], _ reason: String?) -> Void) {
        NSWorkspace.shared.recycle(urls) { _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let left = urls.filter(exists)
                    guard !left.isEmpty else { return done([], nil) }
                    let reason = trashAsAdmin(left)
                    let still = left.filter(exists)
                    done(still, still.isEmpty ? nil : reason ?? "macOS didn't allow it.")
                }
            }
        }
    }

    private static func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

    /// One password prompt for all of them. Each lands in ~/.Trash under its own name, or with the time added
    /// when that name is already there. Returns the error macOS gave, if any.
    @MainActor
    private static func trashAsAdmin(_ urls: [URL]) -> String? {
        func sh(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let trash = Home.url.appendingPathComponent(".Trash").path
        let stamp = { let f = DateFormatter(); f.dateFormat = "HH.mm.ss"; return f.string(from: Date()) }()
        var lines: [String] = []
        for url in urls {
            let name = url.lastPathComponent
            let ext = url.pathExtension, stem = url.deletingPathExtension().lastPathComponent
            let alt = stem + " " + stamp + (ext.isEmpty ? "" : "." + ext)
            let dest = trash + "/" + name, other = trash + "/" + alt
            lines.append("if [ -e \(sh(dest)) ]; then /bin/mv \(sh(url.path)) \(sh(other)); else /bin/mv \(sh(url.path)) \(sh(dest)); fi")
        }
        let command = lines.joined(separator: "; ")
        let quoted = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let prompt = "Elxplorer needs your password to move system files to the Trash."
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \"\(quoted)\" with prompt \"\(prompt)\" with administrator privileges")?.executeAndReturnError(&error)
        guard let error else { return nil }
        if (error[NSAppleScript.errorNumber] as? Int) == -128 { return "The password request was cancelled." }
        let message = error[NSAppleScript.errorMessage] as? String ?? "\(error)"
        if message.contains("Operation not permitted") {
            return "macOS blocked it (App Management). Allow Elxplorer in System Settings › Privacy & Security › App Management, then try again."
        }
        return message
    }
}
