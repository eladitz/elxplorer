// Reading mailboxes: mbox files (Gmail and Google Takeout, Thunderbird, Apple Mail exports) and single .eml
// messages. The file is mapped, not loaded, so a mailbox of many gigabytes opens; each message is only
// decoded (MIME parts, base64, quoted-printable, character sets) when it's shown.

import Foundation
import UniformTypeIdentifiers

/// One row of the message list: just the headers.
struct MailSummary: Sendable {
    let range: Range<Int>
    var from = "", fromAddress = "", to = "", subject = "", date: Date?
    var attachments = false
    var haystack = ""   // lowercased from, to and subject, for searching
    var size: Int { range.count }
}

/// A message or one part of it. Multipart parts have children; the others hold their decoded body.
final class MailPart: @unchecked Sendable {
    var headers: [(String, String)] = []
    var type = "text/plain"
    var params: [String: String] = [:]
    var body = Data()
    var children: [MailPart] = []

    func header(_ name: String) -> String? {
        headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }.map { MIME.decodeWords($0.1) }
    }
    var disposition: String { MIME.params(header("Content-Disposition") ?? "")[""] ?? "" }
    var filename: String? {
        let name = MIME.params(header("Content-Disposition") ?? "")["filename"] ?? params["name"]
        return name.flatMap { $0.isEmpty ? nil : ($0 as NSString).lastPathComponent }
    }
    var contentID: String? { header("Content-ID")?.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }
    var text: String { MIME.text(body, params["charset"]) }

    /// Every part that isn't multipart, in order.
    var leaves: [MailPart] { children.isEmpty ? [self] : children.flatMap(\.leaves) }

    /// A file name for saving this part.
    var saveName: String {
        if let filename { return filename }
        if type == "message/rfc822" {
            let subject = MIME.parse(body).header("Subject") ?? ""
            return Mail.fileName(subject.isEmpty ? "Message" : subject) + ".eml"
        }
        let ext = UTType(mimeType: type)?.preferredFilenameExtension
        return "Attachment" + (ext.map { "." + $0 } ?? "")
    }
}

enum MIME {
    /// Where the headers end and the body starts (absolute indices into `d`).
    static func headerEnd(_ d: Data) -> (Int, Int) {
        let s = d.startIndex
        return d.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> (Int, Int) in
            let p = buf.bindMemory(to: UInt8.self)
            let n = p.count
            if n > 0 && p[0] == 10 { return (s, s + 1) }
            if n > 1 && p[0] == 13 && p[1] == 10 { return (s, s + 2) }
            var i = 0
            while i < n - 1 {
                if p[i] == 10 {
                    if p[i + 1] == 10 { return (s + i + 1, s + i + 2) }
                    if p[i + 1] == 13, i + 2 < n, p[i + 2] == 10 { return (s + i + 1, s + i + 3) }
                }
                i += 1
            }
            return (d.endIndex, d.endIndex)
        }
    }

    static func string(_ d: Data) -> String {
        String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1) ?? ""
    }

    /// Header lines, with folded lines joined. Values are left encoded; MailPart.header decodes them.
    static func headers(_ d: Data) -> [(String, String)] {
        var out: [(String, String)] = []
        for raw in string(d).components(separatedBy: "\n") {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if line.isEmpty { continue }
            if let f = line.first, f == " " || f == "\t" {
                if !out.isEmpty { out[out.count - 1].1 += " " + line.trimmingCharacters(in: .whitespaces) }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            out.append((String(line[..<colon]).trimmingCharacters(in: .whitespaces),
                        String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)))
        }
        return out
    }

    static func encoding(_ charset: String?) -> String.Encoding {
        guard var c = charset?.lowercased().trimmingCharacters(in: .whitespaces), !c.isEmpty else { return .utf8 }
        if c == "utf-8" || c == "utf8" || c == "us-ascii" || c == "ascii" { return .utf8 }
        if c == "gb2312" || c == "gbk" { c = "gb18030" }
        if c == "ks_c_5601-1987" { c = "euc-kr" }
        let cf = CFStringConvertIANACharSetNameToEncoding(c as CFString)
        if cf == kCFStringEncodingInvalidId { return .utf8 }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    /// Bytes to text in the declared character set, falling back to UTF-8 and then Latin-1 when it's wrong.
    static func text(_ d: Data, _ charset: String?) -> String {
        String(data: d, encoding: encoding(charset)) ?? String(data: d, encoding: .utf8)
            ?? String(data: d, encoding: .windowsCP1252) ?? String(data: d, encoding: .isoLatin1) ?? ""
    }

    private static let word = try! NSRegularExpression(pattern: "=\\?([^?\\s]+)\\?([BbQq])\\?([^?\\s]*)\\?=")

    /// "=?UTF-8?B?16nXnNeV150=?=" → "שלום". Neighbouring encoded words join without the space between them.
    static func decodeWords(_ s: String) -> String {
        guard s.contains("=?") else { return s }
        let ns = s as NSString
        var out = "", last = 0
        var pending = Data(), pendingCharset = "", hadWord = false
        func flush() { if !pending.isEmpty { out += text(pending, pendingCharset); pending = Data() } }
        for m in word.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let gap = ns.substring(with: NSRange(location: last, length: m.range.location - last))
            var charset = ns.substring(with: m.range(at: 1)).lowercased()
            if let star = charset.firstIndex(of: "*") { charset = String(charset[..<star]) }
            let onlySpace = gap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let afterWord = last > 0 && onlySpace && (pending.count > 0 || out.count > 0) && m.range.location != 0
            if !(afterWord && charset == pendingCharset && !pending.isEmpty) {
                flush()
                if !(afterWord && hadWord) { out += gap }
            }
            hadWord = true
            pendingCharset = charset
            let raw = Data(ns.substring(with: m.range(at: 3)).utf8)
            pending.append(ns.substring(with: m.range(at: 2)).uppercased() == "B" ? base64(raw) : quoted(raw, underscores: true))
            last = m.range.location + m.range.length
        }
        flush()
        out += ns.substring(from: last)
        return out
    }

    static func base64(_ d: Data) -> Data {
        var clean = Data(capacity: d.count)
        for b in d where (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 43 || b == 47 || b == 45 || b == 95 {
            clean.append(b == 45 ? 43 : b == 95 ? 47 : b)
        }
        if clean.count % 4 == 1 { clean.removeLast() }
        while clean.count % 4 != 0 { clean.append(61) }
        return Data(base64Encoded: clean) ?? Data()
    }

    private static func hex(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: return nil
        }
    }

    static func quoted(_ d: Data, underscores: Bool = false) -> Data {
        let b = [UInt8](d)
        var out = Data(capacity: b.count)
        var i = 0
        while i < b.count {
            let c = b[i]
            if c == 61 {
                if i + 1 < b.count, b[i + 1] == 10 { i += 2; continue }   // soft line break
                if i + 2 < b.count, b[i + 1] == 13, b[i + 2] == 10 { i += 3; continue }
                if i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) { out.append(h << 4 | l); i += 3; continue }
                out.append(c)
            } else {
                out.append(underscores && c == 95 ? 32 : c)
            }
            i += 1
        }
        return out
    }

    private static func percent(_ s: String) -> Data {
        let b = [UInt8](s.utf8)
        var out = Data(), i = 0
        while i < b.count {
            if b[i] == 37, i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) { out.append(h << 4 | l); i += 3 }
            else { out.append(b[i]); i += 1 }
        }
        return out
    }

    /// "text/plain; charset=utf-8; name*=UTF-8''f%C3%BC.txt" → ["": "text/plain", "charset": "utf-8", "name": "fü.txt"].
    static func params(_ value: String) -> [String: String] {
        var parts: [String] = [], cur = "", inQuotes = false
        for ch in value {
            if ch == "\"" { inQuotes.toggle(); cur.append(ch) }
            else if ch == ";" && !inQuotes { parts.append(cur); cur = "" }
            else { cur.append(ch) }
        }
        parts.append(cur)
        var out: [String: String] = ["": parts[0].trimmingCharacters(in: .whitespaces).lowercased()]
        var pieces: [String: [(Int, String, Bool)]] = [:]
        for p in parts.dropFirst() {
            guard let eq = p.firstIndex(of: "=") else { continue }
            var key = p[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var val = p[p.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.count >= 2, val.hasPrefix("\""), val.hasSuffix("\"") { val = String(val.dropFirst().dropLast()) }
            let encoded = key.hasSuffix("*")
            if encoded { key.removeLast() }
            var order = 0
            if let star = key.lastIndex(of: "*"), let n = Int(key[key.index(after: star)...]) { order = n; key = String(key[..<star]) }
            pieces[key, default: []].append((order, val, encoded))
        }
        for (key, list) in pieces {
            var charset = "utf-8", bytes = Data()
            for (i, piece) in list.sorted(by: { $0.0 < $1.0 }).enumerated() {
                guard piece.2 else { bytes.append(Data(piece.1.utf8)); continue }
                var v = piece.1
                if i == 0 {
                    let bits = v.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    if bits.count == 3 { if !bits[0].isEmpty { charset = String(bits[0]) }; v = String(bits[2]) }
                }
                bytes.append(percent(v))
            }
            out[key] = decodeWords(text(bytes, charset))
        }
        return out
    }

    /// A message or part, with its MIME tree.
    static func parse(_ d: Data, depth: Int = 0) -> MailPart {
        let part = MailPart()
        let (hEnd, bStart) = headerEnd(d)
        part.headers = headers(d[d.startIndex..<hEnd])
        let ct = params(part.header("Content-Type") ?? "")
        if let t = ct[""], t.contains("/") { part.type = t }
        part.params = ct
        let body = d[bStart..<d.endIndex]
        if part.type.hasPrefix("multipart/"), let boundary = ct["boundary"], !boundary.isEmpty, depth < 25 {
            part.children = split(body, boundary: boundary).map { parse($0, depth: depth + 1) }
            if !part.children.isEmpty { return part }
            part.type = "text/plain"
        }
        switch (part.header("Content-Transfer-Encoding") ?? "").lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64": part.body = base64(body)
        case "quoted-printable": part.body = quoted(body)
        default: part.body = Data(body)
        }
        return part
    }

    /// The parts of a multipart body, between "--boundary" lines.
    static func split(_ body: Data, boundary: String) -> [Data] {
        let marker = Data(("--" + boundary).utf8)
        var found: [Range<Int>] = []
        var from = body.startIndex
        while from < body.endIndex, let r = body.range(of: marker, in: from..<body.endIndex) {
            let atLineStart = r.lowerBound == body.startIndex || body[r.lowerBound - 1] == 10
            let next: UInt8 = r.upperBound < body.endIndex ? body[r.upperBound] : 10
            if atLineStart && (next == 45 || next == 13 || next == 10 || next == 32 || next == 9) { found.append(r) }
            from = r.upperBound
        }
        var parts: [Data] = []
        for (i, r) in found.enumerated() {
            if r.upperBound + 1 < body.endIndex, body[r.upperBound] == 45, body[r.upperBound + 1] == 45 { break }   // "--boundary--"
            var s = r.upperBound
            while s < body.endIndex, body[s] != 10 { s += 1 }
            s = min(s + 1, body.endIndex)
            var e = i + 1 < found.count ? found[i + 1].lowerBound : body.endIndex
            if e > s, body[e - 1] == 10 { e -= 1; if e > s, body[e - 1] == 13 { e -= 1 } }
            if e >= s { parts.append(body[s..<e]) }
        }
        return parts
    }
}

enum Mail {
    /// `"Dana Levi" <dana@example.com>` → "Dana Levi"; a bare address stays as it is.
    static func name(_ s: String) -> String {
        if let lt = s.firstIndex(of: "<") {
            let n = s[..<lt].trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
            if !n.isEmpty { return n }
            return s[s.index(after: lt)...].trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
    }

    /// The address alone: `"Dana" <dana@example.com>` → "dana@example.com".
    static func address(_ s: String) -> String {
        guard let lt = s.firstIndex(of: "<"), let gt = s[lt...].firstIndex(of: ">") else { return s.trimmingCharacters(in: .whitespaces) }
        return String(s[s.index(after: lt)..<gt])
    }

    /// Something safe to use as a file name.
    static func fileName(_ s: String) -> String {
        let cleaned = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Message" : String(cleaned.prefix(120))
    }

    private static let zones = ["GMT": "+0000", "UT": "+0000", "UTC": "+0000", "Z": "+0000", "EST": "-0500", "EDT": "-0400",
                                "CST": "-0600", "CDT": "-0500", "MST": "-0700", "MDT": "-0600", "PST": "-0800", "PDT": "-0700"]
    private static let formatters: [DateFormatter] = [
        "EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z", "d MMM yyyy HH:mm Z",
        "EEE, d MMM yy HH:mm:ss Z", "EEE MMM d HH:mm:ss yyyy", "EEE, d MMM yyyy HH:mm:ss",
    ].map { format in
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = format
        return f
    }

    static func date(_ raw: String) -> Date? {
        var s = raw
        if let p = s.firstIndex(of: "(") { s = String(s[..<p]) }
        var words = s.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        if let last = words.last, let z = zones[last.uppercased()] { words[words.count - 1] = z }
        s = words.joined(separator: " ")
        for f in formatters { if let d = f.date(from: s) { return d } }
        return nil
    }
}

final class Mailbox: @unchecked Sendable {
    let url: URL
    let title: String
    let data: Data
    /// A single message (.eml), not a mailbox.
    let isSingle: Bool

    init(_ url: URL) throws {
        var file = url
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue { file = url.appendingPathComponent("mbox") }
        self.url = file
        title = url.deletingPathExtension().lastPathComponent
        data = try Data(contentsOf: file, options: .alwaysMapped)
        isSingle = !data.starts(with: Data("From ".utf8))
    }

    // A message starts at a "From " line with a sender and a date. Checking for the date keeps a line in a message
    // that happens to start with "From " from splitting it.
    private static let separator = try! NSRegularExpression(
        pattern: "^From \\S+ +(Mon|Tue|Wed|Thu|Fri|Sat|Sun) +(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) ")

    /// Where each message is in the file.
    func ranges() -> [Range<Int>] {
        guard !isSingle else { return data.isEmpty ? [] : [0..<data.count] }
        var starts = [0]
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            let n = buf.count
            let needle: [UInt8] = Array("\nFrom ".utf8)
            var p = 0
            while p < n, let hit = memmem(base + p, n - p, needle, needle.count) {
                let off = base.distance(to: UnsafeRawPointer(hit)) + 1
                let line = String(decoding: UnsafeRawBufferPointer(rebasing: buf[off..<min(n, off + 160)]), as: UTF8.self)
                if Self.separator.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil { starts.append(off) }
                p = off + 5
            }
        }
        return zip(starts, starts.dropFirst() + [data.count]).map { $0..<$1 }
    }

    /// Where the message itself starts, after the mailbox's "From " line.
    private func messageStart(_ r: Range<Int>) -> Int {
        guard !isSingle else { return r.lowerBound }
        var s = r.lowerBound
        while s < r.upperBound, data[s] != 10 { s += 1 }
        return min(s + 1, r.upperBound)
    }

    func summary(_ r: Range<Int>) -> MailSummary {
        let s = messageStart(r)
        let head = data[s..<min(r.upperBound, s + 256 * 1024)]
        let (hEnd, _) = MIME.headerEnd(head)
        let fields = MIME.headers(head[head.startIndex..<hEnd])
        func get(_ n: String) -> String {
            MIME.decodeWords(fields.first { $0.0.caseInsensitiveCompare(n) == .orderedSame }?.1 ?? "")
        }
        var m = MailSummary(range: r)
        m.fromAddress = get("From")
        m.from = Mail.name(m.fromAddress)
        m.to = get("To")
        m.subject = get("Subject")
        m.date = Mail.date(get("Date"))
        m.attachments = get("Content-Type").lowercased().hasPrefix("multipart/mixed") || get("X-MS-Has-Attach").lowercased() == "yes"
        m.haystack = (m.fromAddress + " " + m.to + " " + m.subject).lowercased()
        return m
    }

    /// The message as it was sent: a .eml file's contents. Undoes the ">From " escaping mailboxes add.
    func raw(_ r: Range<Int>) -> Data {
        var slice = data[messageStart(r)..<r.upperBound]
        while slice.last == 10 || slice.last == 13 { slice = slice.dropLast() }
        guard !isSingle, slice.range(of: Data("\n>".utf8)) != nil else { return Data(slice) }
        let from = Data("From ".utf8)
        var out = Data(capacity: slice.count)
        var lineStart = true
        var i = slice.startIndex
        while i < slice.endIndex {
            let b = slice[i]
            if lineStart && b == 62 {
                var j = i
                while j < slice.endIndex, slice[j] == 62 { j += 1 }
                if slice[j..<min(j + 5, slice.endIndex)] == from { i += 1; lineStart = false; continue }
            }
            out.append(b)
            lineStart = b == 10
            i += 1
        }
        return out
    }

    func message(_ r: Range<Int>) -> MailPart { MIME.parse(raw(r)) }
}

/// Turns a message into a page to show: its text or HTML, inline pictures, and the list of attachments.
enum MailRender {
    struct Result { let html: String; let attachments: [MailPart]; let hasRemote: Bool }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
    private static let link = try! NSRegularExpression(pattern: "https?://[^\\s<>\"]+[^\\s<>\".,;:!?)\\]']")
    private static let remote = try! NSRegularExpression(pattern: "(src|background|srcset)\\s*=\\s*[\"']?\\s*(https?:)?//|url\\(\\s*[\"']?\\s*(https?:)?//",
                                                         options: .caseInsensitive)

    static func plain(_ s: String) -> String {
        let e = escape(s)
        let linked = link.stringByReplacingMatches(in: e, range: NSRange(location: 0, length: (e as NSString).length),
                                                   withTemplate: "<a href=\"$0\">$0</a>")
        return "<div class=\"plain\" dir=\"auto\">" + linked + "</div>"
    }

    private static func isAttachment(_ p: MailPart) -> Bool {
        if p.disposition == "attachment" { return true }
        if p.type == "text/plain" || p.type == "text/html" { return p.filename != nil && p.disposition != "inline" }
        if p.type.hasPrefix("image/") { return false }
        return true
    }

    private static func renderable(_ p: MailPart) -> Bool {
        p.children.isEmpty ? (p.type == "text/html" || p.type == "text/plain") : p.children.contains(where: renderable)
    }

    private static func render(_ p: MailPart, _ attachments: inout [MailPart], _ html: inout Bool) -> [String] {
        if p.children.isEmpty {
            if isAttachment(p) { attachments.append(p); return [] }
            if p.type == "text/html" { html = true; return [p.text] }
            if p.type.hasPrefix("image/") {
                if p.filename != nil { attachments.append(p) }
                return ["<img class=\"inline\" src=\"data:\(p.type);base64,\(p.body.base64EncodedString())\">"]
            }
            return [plain(p.text)]
        }
        switch p.type {
        case "multipart/alternative":
            let best = p.children.last { $0.type == "text/html" || (!$0.children.isEmpty && renderable($0)) }
                ?? p.children.last(where: renderable) ?? p.children[0]
            return render(best, &attachments, &html)
        case "multipart/related":
            // The first part is the message; the others are its pictures, reached by "cid:" links.
            var out = render(p.children[0], &attachments, &html)
            for extra in p.children.dropFirst() where extra.contentID == nil {
                out += render(extra, &attachments, &html)
            }
            for extra in p.children.dropFirst() where extra.contentID != nil && extra.disposition == "attachment" { attachments.append(extra) }
            return out
        default:
            return p.children.flatMap { render($0, &attachments, &html) }
        }
    }

    static func result(_ message: MailPart, allowRemote: Bool) -> Result {
        var attachments: [MailPart] = []
        var anyHTML = false
        var body = render(message, &attachments, &anyHTML).joined(separator: "<hr>")
        // Pictures sent with the message.
        for leaf in message.leaves {
            guard let id = leaf.contentID, !id.isEmpty, body.contains("cid:" + id) else { continue }
            body = body.replacingOccurrences(of: "cid:" + id, with: "data:\(leaf.type);base64," + leaf.body.base64EncodedString())
        }
        let hasRemote = remote.firstMatch(in: body, range: NSRange(location: 0, length: (body as NSString).length)) != nil
        let web = allowRemote ? " https: http:" : ""
        let policy = "default-src 'none'; img-src data:\(web); style-src 'unsafe-inline'\(web); font-src data:\(web); media-src data:\(web)"
        // Plain text follows dark mode. HTML mail is designed on white, so it gets white unless it sets its own colors.
        let scheme = anyHTML ? "html{background:#fff;color:#111}" : ":root{color-scheme:light dark}"
        let page = """
            <!doctype html><html><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="\(policy)">
            <style>\(scheme) body{margin:14px 18px;font:14px -apple-system,sans-serif;overflow-wrap:break-word}
            .plain{white-space:pre-wrap;font:13.5px/1.45 -apple-system,sans-serif} img.inline{max-width:100%;height:auto;display:block;margin:8px 0}
            hr{border:0;border-top:1px solid #8884;margin:18px 0}</style></head><body>\(body.isEmpty ? "<p style=\"opacity:.6\">This message has no text.</p>" : body)</body></html>
            """
        return Result(html: page, attachments: attachments, hasRemote: hasRemote && !allowRemote)
    }

    private static let tags = try! NSRegularExpression(pattern: "<(style|script)[^>]*>.*?</\\1>|<[^>]+>", options: [.caseInsensitive, .dotMatchesLineSeparators])

    /// The words of a message, for searching message text.
    static func searchableText(_ message: MailPart) -> String {
        message.leaves.compactMap { p -> String? in
            if p.type == "text/plain" { return p.text }
            if p.type == "text/html" {
                let t = p.text
                return tags.stringByReplacingMatches(in: t, range: NSRange(location: 0, length: (t as NSString).length), withTemplate: " ")
                    .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            }
            return nil
        }.joined(separator: "\n")
    }
}
