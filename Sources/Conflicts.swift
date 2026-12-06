// What to do when something of the same name is already where a copy is going. Never guessed: Elxplorer asks
// (Replace, Skip, Keep Both, Stop), with "Do the same for the rest" for the remaining clashes of that copy.
// Not asked, because they aren't clashes: a folder of the same name is filled in (that's how a copy carries on),
// a file already there whole and identical is skipped, a half-copied one is continued.

import AppKit

enum ConflictChoice { case replace, skip, keepBoth, stop }

/// One per copy. Asks from the copy's own thread (it waits for the answer) and remembers "for the rest".
final class ConflictAsker: @unchecked Sendable {
    private let lock = NSLock()
    private var forAll: ConflictChoice?

    func ask(_ name: String, in folder: URL, existing: URL, incoming: (size: UInt64, date: Date?), source: String) -> ConflictChoice {
        lock.lock()
        if let forAll { lock.unlock(); return forAll }
        lock.unlock()
        let answer: (ConflictChoice, Bool) = {
            let work = { MainActor.assumeIsolated { Self.alert(name, folder, existing, incoming, source) } }
            return Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
        }()
        if answer.1 { lock.lock(); forAll = answer.0; lock.unlock() }
        return answer.0
    }

    @MainActor
    private static func alert(_ name: String, _ folder: URL, _ existing: URL, _ incoming: (size: UInt64, date: Date?), _ source: String) -> (ConflictChoice, Bool) {
        let v = try? existing.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
        func describe(_ size: UInt64?, _ date: Date?) -> String {
            [size.map { Format.size(Int64($0)) }, date.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) }]
                .compactMap { $0 }.joined(separator: ", ")
        }
        let alert = NSAlert()
        alert.messageText = "“\(name)” is already in \(folder.lastPathComponent)"
        let here = v?.isDirectory == true ? "a folder" : describe(v?.fileSize.map(UInt64.init), v?.contentModificationDate)
        alert.informativeText = "Already there: \(here)\nFrom \(source): \(describe(incoming.size, incoming.date))\n\nThey're different, so Elxplorer won't guess."
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Skip")
        alert.addButton(withTitle: "Keep Both")
        alert.addButton(withTitle: "Stop")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Do the same for the rest"
        NSApp.activate(ignoringOtherApps: true)
        let choice: ConflictChoice
        switch alert.runModal() {
        case .alertFirstButtonReturn: choice = .replace
        case .alertSecondButtonReturn: choice = .skip
        case .alertThirdButtonReturn: choice = .keepBoth
        default: choice = .stop
        }
        return (choice, alert.suppressionButton?.state == .on && choice != .stop)
    }
}
