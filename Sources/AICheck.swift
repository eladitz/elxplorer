// "More Info": asks Claude whether a file is safe to remove. It runs the Claude Code command-line tool with your
// own Claude login (no API key, no separate bill), the fast Haiku model, and no tools, so it can only answer.
// It's sent the file's path, size, dates, kind and, for a folder, the names of up to 20 things inside: never
// the file's contents.

import Foundation

enum AICheck {
    enum Verdict: String { case safe = "Safe", careful = "Careful", keep = "Keep", unknown = "?" }
    struct Answer { let verdict: Verdict; let text: String }

    /// The `claude` tool, if Claude Code is installed. Apps don't get your shell's PATH, so this looks where it installs.
    static let tool: URL? = {
        let home = Home.url.path
        for p in [home + "/.local/bin/claude", home + "/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        where FileManager.default.isExecutableFile(atPath: p) { return URL(fileURLWithPath: p) }
        return nil
    }()

    static var askedBefore: Bool {
        get { UserDefaults.standard.bool(forKey: "aiCheckExplained") }
        set { UserDefaults.standard.set(newValue, forKey: "aiCheckExplained") }
    }

    nonisolated(unsafe) private static var cache: [String: Answer] = [:]
    private static let lock = NSLock()
    static func cached(_ url: URL) -> Answer? { lock.lock(); defer { lock.unlock() }; return cache[url.path] }

    private static let system = """
        You help Mac users decide whether a file or folder is safe to delete to free disk space. You only see its path, \
        size, dates and a local description, never its contents. Say what it most likely is and what deleting it would \
        do. Be concrete and brief; no preamble. Answer in this exact form: first line "VERDICT: Safe", "VERDICT: Careful" \
        or "VERDICT: Keep"; then at most three short sentences. Safe = regenerated automatically or clearly disposable. \
        Careful = may be personal work, the only copy, or needed by an app. Keep = system files or something important.
        """

    /// Calls back on the main thread. Takes a few seconds.
    static func ask(_ item: CleanItem, done: @escaping @Sendable (Result<Answer, Error>) -> Void) {
        if let hit = cached(item.url) { return done(.success(hit)) }
        guard let tool else {
            return done(.failure(Failure("Needs Claude Code, which isn't installed. Get it from claude.com/claude-code, sign in once, then try again.")))
        }
        let prompt = describe(item)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = run(tool, prompt)
            if case .success(let answer) = result { lock.lock(); cache[item.url.path] = answer; lock.unlock() }
            DispatchQueue.main.async { done(result) }
        }
    }

    static func describe(_ item: CleanItem) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        var lines = ["Path: " + Home.abbreviate(item.url.path),
                     "Type: " + (item.isFolder ? "folder" : "file"),
                     "Size: " + ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)]
        if let m = item.modified { lines.append("Last modified: " + f.string(from: m)) }
        if let used = NSMetadataItem(url: item.url)?.value(forAttribute: "kMDItemLastUsedDate") as? Date { lines.append("Last opened: " + f.string(from: used)) }
        if let kind = NSMetadataItem(url: item.url)?.value(forAttribute: "kMDItemKind") as? String { lines.append("Kind: " + kind) }
        lines.append("Local description: " + item.why)
        if item.isFolder, let names = try? FileManager.default.contentsOfDirectory(atPath: item.url.path) {
            lines.append("Contains (\(names.count) items), for example: " + names.sorted().prefix(20).joined(separator: ", "))
        }
        lines.append("Is it safe to delete?")
        return lines.joined(separator: "\n")
    }

    struct Failure: LocalizedError { let message: String; init(_ m: String) { message = m }; var errorDescription: String? { message } }

    private static func run(_ tool: URL, _ prompt: String) -> Result<Answer, Error> {
        let p = Process()
        p.executableURL = tool
        p.arguments = ["-p", "--model", "haiku", "--tools", "", "--no-session-persistence", "--strict-mcp-config",
                       "--setting-sources", "", "--system-prompt", system, "--output-format", "json"]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return .failure(Failure("Couldn't start Claude Code: \(error.localizedDescription)")) }
        input.fileHandleForWriting.write(Data(prompt.utf8))
        try? input.fileHandleForWriting.close()
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: timer)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let text = json["result"] as? String else {
            return .failure(Failure(p.terminationReason == .uncaughtSignal ? "Claude took too long to answer." : "Claude Code didn't answer. Open it once in Terminal and sign in, then try again."))
        }
        if json["is_error"] as? Bool == true { return .failure(Failure(text)) }
        return .success(parse(text))
    }

    static func parse(_ text: String) -> Answer {
        var lines = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        var verdict = Verdict.unknown
        if let first = lines.first, first.uppercased().hasPrefix("VERDICT:") {
            let v = first.dropFirst("VERDICT:".count).trimmingCharacters(in: .whitespaces).lowercased()
            verdict = v.hasPrefix("safe") ? .safe : v.hasPrefix("keep") ? .keep : v.hasPrefix("careful") ? .careful : .unknown
            lines.removeFirst()
        }
        return Answer(verdict: verdict, text: lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
