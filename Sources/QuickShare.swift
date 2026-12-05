// Quick Share (Google's Nearby Share) receiving, so an Android phone can send files to this Mac over Wi-Fi with
// nothing installed: Share → Quick Share → this Mac. Elxplorer advertises itself on the local network (mDNS),
// the phone connects, both sides agree on keys (UKEY2), and the files arrive encrypted (AES-CBC + HMAC).
// Nothing is saved until you press Accept. Ported from NearDrop by Grishka (public domain), protocol notes in
// its PROTOCOL.md; the protobuf messages are written and read by hand here to need no libraries.

import AppKit
import CommonCrypto
import CryptoKit
import Network

// MARK: Protobuf, by hand

struct PB {
    private(set) var data = Data()
    private mutating func varint(_ v: UInt64) {
        var v = v
        while v >= 0x80 { data.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
        data.append(UInt8(v))
    }
    private mutating func key(_ field: Int, _ wire: UInt64) { varint(UInt64(field) << 3 | wire) }
    mutating func int(_ field: Int, _ v: Int64) { key(field, 0); varint(UInt64(bitPattern: v)) }
    mutating func bytes(_ field: Int, _ d: Data) { key(field, 2); varint(UInt64(d.count)); data.append(d) }
    mutating func string(_ field: Int, _ s: String) { bytes(field, Data(s.utf8)) }
    mutating func message(_ field: Int, _ m: PB) { bytes(field, m.data) }
    static func make(_ build: (inout PB) -> Void) -> PB { var p = PB(); build(&p); return p }
}

struct PBMessage {
    private var varints: [Int: [UInt64]] = [:]
    private var blobs: [Int: [Data]] = [:]

    init(_ data: Data) throws {
        let d = [UInt8](data)
        var i = 0
        func varint() throws -> UInt64 {
            var v: UInt64 = 0, shift: UInt64 = 0
            while true {
                guard i < d.count, shift < 64 else { throw QSError("A message from the phone was cut short.") }
                let b = d[i]; i += 1
                v |= UInt64(b & 0x7F) << shift
                if b < 0x80 { return v }
                shift += 7
            }
        }
        while i < d.count {
            let k = try varint()
            let field = Int(k >> 3)
            switch k & 7 {
            case 0: varints[field, default: []].append(try varint())
            case 1: guard i + 8 <= d.count else { throw QSError("Bad message.") }; i += 8
            case 2:
                let n = Int(try varint())
                guard n >= 0, i + n <= d.count else { throw QSError("A message from the phone was cut short.") }
                blobs[field, default: []].append(Data(d[i..<i + n])); i += n
            case 5: guard i + 4 <= d.count else { throw QSError("Bad message.") }; i += 4
            default: throw QSError("A message from the phone couldn't be read.")
            }
        }
    }

    func int(_ f: Int) -> Int64? { varints[f]?.last.map { Int64(bitPattern: $0) } }
    func bytes(_ f: Int) -> Data? { blobs[f]?.last }
    func string(_ f: Int) -> String? { bytes(f).flatMap { String(data: $0, encoding: .utf8) } }
    func message(_ f: Int) -> PBMessage? { bytes(f).flatMap { try? PBMessage($0) } }
    func messages(_ f: Int) -> [PBMessage] { (blobs[f] ?? []).compactMap { try? PBMessage($0) } }
}

/// A small diagnostics file (~/Library/Logs/Elxplorer Quick Share.log): what step a phone got to, never file contents.
func QSLog(_ format: String, _ args: CVarArg...) {
    let line = "\(Date()) " + String(format: format, arguments: args) + "\n"
    let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Elxplorer Quick Share.log")
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
    else { try? Data(line.utf8).write(to: url) }
}

struct QSError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

extension Data {
    var urlSafeBase64: String {
        base64EncodedString().replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
    }
    static func random(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }
}

// MARK: The listener

/// Keeps this Mac visible to Android's Quick Share while Elxplorer runs (if the setting is on).
@MainActor
final class QuickShare: NSObject, NetServiceDelegate {
    static let shared = QuickShare()
    private var listener: NWListener?
    private var service: NetService?
    private var connections: [ObjectIdentifier: QSInbound] = [:]
    private let endpointID = String((0..<4).map { _ in "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".randomElement()! })
    let queue = DispatchQueue(label: "com.itzkin.elxplorer.quickshare")

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "quickShare") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "quickShare"); newValue ? start() : stop() }
    }

    /// The name phones show: the Mac's own name.
    nonisolated func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) { QSLog("not published %@", errorDict) }
    nonisolated func netServiceDidPublish(_ sender: NetService) { QSLog("published") }

    static var deviceName: String { Host.current().localizedName ?? "Mac" }

    func start() {
        QSLog("start (enabled %d)", enabled ? 1 : 0)
        guard enabled, listener == nil, ProcessInfo.processInfo.environment["ELX_DEMO"] == nil else { return }
        guard let l = try? NWListener(using: .tcp) else { return }
        listener = l
        l.stateUpdateHandler = { [weak self] state in
            QSLog("listener %@", String(describing: state))
            if case .ready = state, let port = l.port?.rawValue {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.advertise(port: Int32(port)) } }
            }
        }
        l.newConnectionHandler = { [weak self] connection in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return connection.cancel() }
                    let inbound = QSInbound(connection, queue: self.queue)
                    let key = ObjectIdentifier(inbound)
                    self.connections[key] = inbound
                    inbound.finished = { [weak self] in self?.connections[key] = nil }
                    inbound.start()
                }
            }
        }
        l.start(queue: queue)
    }

    func stop() {
        service?.stop(); service = nil
        listener?.cancel(); listener = nil
    }

    private func advertise(port: Int32) {
        // Service name: 0x23, the endpoint ID, the first 3 bytes of SHA256("NearbySharing"), two zeros.
        var name = Data([0x23]) + Data(endpointID.utf8)
        name += Data([0xFC, 0x9F, 0x5E, 0, 0])
        let s = NetService(domain: "", type: "_FC9F5ED42C8A._tcp.", name: name.urlSafeBase64, port: port)
        s.setTXTRecord(NetService.data(fromTXTRecord: ["n": Data(Self.endpointInfo().urlSafeBase64.utf8)]))
        s.delegate = self
        s.publish()
        QSLog("advertising %@ on port %d", name.urlSafeBase64, port)
        service = s
    }

    /// Visible, device type 3 (laptop), 16 random bytes, then the name.
    static func endpointInfo() -> Data {
        var d = Data([3 << 1]) + Data.random(16)
        let name = Data(deviceName.utf8.prefix(255))
        d.append(UInt8(name.count))
        d.append(name)
        return d
    }
}

// MARK: One phone sending

final class QSFile {
    let name: String
    let size: Int64
    let payloadID: Int64
    var url: URL?
    var handle: FileHandle?
    var received: Int64 = 0
    var done = false
    init(name: String, size: Int64, payloadID: Int64) { self.name = name; self.size = size; self.payloadID = payloadID }
}

/// The receiving side of one Quick Share connection. Runs on QuickShare's queue; the window is told on main.
final class QSInbound: @unchecked Sendable {
    private enum Stage { case request, clientInit, clientFinish, connectionResponse, pairedKey, pairedResult, introduction, consent, receiving, closed }
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var stage = Stage.request
    var finished: (@MainActor () -> Void)?
    private var window: QuickShareWindow?

    private(set) var deviceName = "A phone"
    private var clientInitRaw = Data(), serverInitRaw = Data(), commitment = Data()
    private let ourKey = P256.KeyAgreement.PrivateKey()
    private var decryptKey = Data(), encryptKey = Data()
    private var receiveHMAC = SymmetricKey(size: .bits256), sendHMAC = SymmetricKey(size: .bits256)
    private var sendSequence: Int32 = 0, receiveSequence: Int32 = 0
    private var encrypted = false
    private(set) var pin = ""
    private var payloads: [Int64: Data] = [:]
    private var files: [Int64: QSFile] = [:]
    private var textPayload: (id: Int64, isLink: Bool)?
    private var folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    private var keepAlive: DispatchSourceTimer?

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.readFrame()
            case .failed, .cancelled: self?.closed(nil)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    // MARK: Framing: a 4-byte big-endian length, then the message

    private func readFrame() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] head, _, complete, error in
            guard let self, self.stage != .closed else { return }
            guard let head, head.count == 4, error == nil else { return self.closed(complete ? nil : QSError("The phone disconnected.")) }
            let length = head.reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, length < 5 << 20 else { return self.fail(QSError("The phone sent a message that was too large.")) }
            self.connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, error in
                guard let body, body.count == length, error == nil else { return self.closed(QSError("The phone disconnected.")) }
                do { try self.handle(body) } catch { return self.fail(error) }
                if self.stage != .closed { self.readFrame() }
            }
        }
    }

    private func send(_ frame: Data) {
        var d = Data([UInt8(frame.count >> 24 & 0xFF), UInt8(frame.count >> 16 & 0xFF), UInt8(frame.count >> 8 & 0xFF), UInt8(frame.count & 0xFF)])
        d.append(frame)
        connection.send(content: d, completion: .contentProcessed { _ in })
    }

    // MARK: The conversation

    private func handle(_ frame: Data) throws {
        QSLog("%@ frame of %d bytes", String(describing: stage), frame.count)
        switch stage {
        case .request:
            // OfflineFrame.v1.connection_request.endpoint_info: flags, 16 bytes, name length, name.
            let v1 = try PBMessage(frame).message(2)
            guard v1?.int(1) == 1, let info = v1?.message(2)?.bytes(6), info.count > 18 else { throw QSError("The phone's request wasn't understood.") }
            let n = Int(info[info.startIndex + 17])
            if info.count >= 18 + n, let name = String(data: info.subdata(in: info.startIndex + 18..<info.startIndex + 18 + n), encoding: .utf8) { deviceName = name }
            stage = .clientInit

        case .clientInit:
            let msg = try PBMessage(frame)
            guard msg.int(1) == 2, let initData = msg.bytes(2) else { throw QSError("Unexpected key exchange message.") }
            let clientInit = try PBMessage(initData)
            guard clientInit.int(1) == 1, clientInit.bytes(2)?.count == 32,
                  let p256 = clientInit.messages(3).first(where: { $0.int(1) == 100 }), let c = p256.bytes(2),
                  clientInit.string(4) == "AES_256_CBC-HMAC_SHA256" else { throw QSError("The phone asked for encryption Elxplorer doesn't speak.") }
            commitment = c
            clientInitRaw = frame
            let raw = ourKey.publicKey.rawRepresentation   // x ‖ y
            func signed(_ d: Data) -> Data { d.first.map { $0 & 0x80 != 0 } == true ? Data([0]) + d : d }   // Java BigInteger bytes
            let key = PB.make { k in
                k.int(1, 1)   // EC_P256
                k.message(2, PB.make { $0.bytes(1, signed(raw.prefix(32))); $0.bytes(2, signed(raw.suffix(32))) })
            }
            let serverInit = PB.make { s in s.int(1, 1); s.bytes(2, .random(32)); s.int(3, 100); s.bytes(4, key.data) }
            serverInitRaw = PB.make { $0.int(1, 3); $0.message(2, serverInit) }.data
            send(serverInitRaw)
            stage = .clientFinish

        case .clientFinish:
            let msg = try PBMessage(frame)
            guard msg.int(1) == 4, Data(SHA512.hash(data: frame)) == commitment,
                  let finish = msg.bytes(2), let keyData = try PBMessage(finish).bytes(1),
                  let ec = try PBMessage(keyData).message(2), let x = ec.bytes(1), let y = ec.bytes(2) else { throw QSError("The key exchange failed.") }
            func fixed(_ d: Data) -> Data { d.count >= 32 ? d.suffix(32) : Data(count: 32 - d.count) + d }
            let theirs = try P256.KeyAgreement.PublicKey(rawRepresentation: fixed(x) + fixed(y))
            let shared = try ourKey.sharedSecretFromKeyAgreement(with: theirs).withUnsafeBytes { Data($0) }
            let secret = SymmetricKey(data: SHA256.hash(data: shared))
            let info = clientInitRaw + serverInitRaw
            let auth = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data("UKEY2 v1 auth".utf8), info: info, outputByteCount: 32)
            let next = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data("UKEY2 v1 next".utf8), info: info, outputByteCount: 32)
            pin = Self.pin(auth)
            let d2dSalt = Data(SHA256.hash(data: Data("D2D".utf8)))
            let client = HKDF<SHA256>.deriveKey(inputKeyMaterial: next, salt: d2dSalt, info: Data("client".utf8), outputByteCount: 32)
            let server = HKDF<SHA256>.deriveKey(inputKeyMaterial: next, salt: d2dSalt, info: Data("server".utf8), outputByteCount: 32)
            let smSalt = Data(SHA256.hash(data: Data("SecureMessage".utf8)))
            func derive(_ k: SymmetricKey, _ label: String) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: k, salt: smSalt, info: Data(label.utf8), outputByteCount: 32)
            }
            decryptKey = derive(client, "ENC:2").withUnsafeBytes { Data($0) }
            receiveHMAC = derive(client, "SIG:1")
            encryptKey = derive(server, "ENC:2").withUnsafeBytes { Data($0) }
            sendHMAC = derive(server, "SIG:1")
            stage = .connectionResponse

        case .connectionResponse:
            guard try PBMessage(frame).message(2)?.int(1) == 2 else { throw QSError("The phone didn't confirm the connection.") }
            // Our response (the last plain message), then everything is encrypted.
            send(offline(type: 2) { v1 in
                v1.message(3, PB.make { r in r.int(1, 0); r.int(3, 1); r.message(4, PB.make { $0.int(1, 4) }) })
            })
            encrypted = true
            sendSharing(type: 3) { $0.message(4, PB.make { p in p.bytes(1, .random(72)); p.bytes(2, .random(6)) }) }
            stage = .pairedKey
            startKeepAlive()

        default:
            try receiveSecure(frame)
        }
    }

    /// The 4-digit code both screens show (Chromium's algorithm).
    private static func pin(_ key: SymmetricKey) -> String {
        var hash = 0, multiplier = 1
        key.withUnsafeBytes { bytes in
            for b in bytes {
                hash = (hash + Int(Int8(bitPattern: b)) * multiplier) % 9973
                multiplier = multiplier * 31 % 9973
            }
        }
        return String(format: "%04d", abs(hash))
    }

    private func offline(type: Int64, _ build: (inout PB) -> Void = { _ in }) -> Data {
        PB.make { f in
            f.int(1, 1)
            f.message(2, PB.make { v1 in v1.int(1, type); build(&v1) })
        }.data
    }

    // MARK: Encryption layer

    private func sendSecure(_ offlineFrame: Data) {
        sendSequence += 1
        let d2d = PB.make { $0.bytes(1, offlineFrame); $0.int(2, Int64(sendSequence)) }.data
        let iv = Data.random(16)
        guard let body = Self.aes(CCOperation(kCCEncrypt), d2d, key: encryptKey, iv: iv) else { return }
        let header = PB.make { h in
            h.int(1, 1)   // HMAC_SHA256
            h.int(2, 2)   // AES_256_CBC
            h.bytes(5, iv)
            h.message(6, PB.make { $0.int(1, 13); $0.int(2, 1) })   // DEVICE_TO_DEVICE_MESSAGE, version 1
        }
        let headerAndBody = PB.make { $0.message(1, header); $0.bytes(2, body) }.data
        let signature = Data(HMAC<SHA256>.authenticationCode(for: headerAndBody, using: sendHMAC))
        send(PB.make { $0.bytes(1, headerAndBody); $0.bytes(2, signature) }.data)
    }

    private func receiveSecure(_ frame: Data) throws {
        let msg = try PBMessage(frame)
        guard let headerAndBody = msg.bytes(1), let signature = msg.bytes(2),
              Data(HMAC<SHA256>.authenticationCode(for: headerAndBody, using: receiveHMAC)) == signature else { throw QSError("A message from the phone failed its check.") }
        let hb = try PBMessage(headerAndBody)
        guard let iv = hb.message(1)?.bytes(5), let body = hb.bytes(2),
              let plain = Self.aes(CCOperation(kCCDecrypt), body, key: decryptKey, iv: iv) else { throw QSError("A message from the phone couldn't be decrypted.") }
        let d2d = try PBMessage(plain)
        receiveSequence += 1
        guard d2d.int(2) == Int64(receiveSequence), let inner = d2d.bytes(1) else { throw QSError("Messages from the phone arrived out of order.") }
        guard let v1 = try PBMessage(inner).message(2) else { return }
        switch v1.int(1) {
        case 3: try payload(v1.message(4))
        case 5: sendSecure(offline(type: 5) { $0.message(6, PB.make { $0.int(1, 1) }) })   // keep-alive: answer it
        case 6: closed(files.values.allSatisfy(\.done) ? nil : QSError("\(deviceName) stopped sending."))
        default: break
        }
    }

    private static func aes(_ op: CCOperation, _ input: Data, key: Data, iv: Data) -> Data? {
        var out = Data(count: input.count + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { o in
            input.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(op, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), k.baseAddress, kCCKeySizeAES256,
                                v.baseAddress, i.baseAddress, input.count, o.baseAddress, o.count, &moved)
                    }
                }
            }
        }
        return status == kCCSuccess ? out.prefix(moved) : nil
    }

    // MARK: Payload layer

    private func payload(_ transfer: PBMessage?) throws {
        guard let transfer, let header = transfer.message(2), let chunk = transfer.message(3), let id = header.int(1) else { return }
        let flags = chunk.int(1) ?? 0, offset = chunk.int(2) ?? 0
        let body = chunk.bytes(3) ?? Data()
        if header.int(2) == 2 { return try fileChunk(id, offset: offset, body: body, last: flags & 1 == 1) }
        // Bytes: collect, then read the whole thing.
        var buffer = payloads[id] ?? Data()
        guard offset == buffer.count, (header.int(3) ?? 0) < 5 << 20 else { throw QSError("The phone's message didn't add up.") }
        buffer.append(body)
        payloads[id] = buffer
        guard flags & 1 == 1 else { return }
        payloads[id] = nil
        if let text = textPayload, text.id == id { return receivedText(buffer, isLink: text.isLink) }
        try sharing(PBMessage(buffer))
    }

    private func sendSharing(type: Int64, _ build: (inout PB) -> Void) {
        let frame = PB.make { f in f.int(1, 1); f.message(2, PB.make { v1 in v1.int(1, type); build(&v1) }) }.data
        let id = Int64.random(in: 1...Int64.max)
        // Like Android: the whole message, then an empty last chunk.
        for (body, flags, offset) in [(frame, Int64(0), Int64(0)), (Data(), Int64(1), Int64(frame.count))] {
            sendSecure(offline(type: 3) { v1 in
                v1.message(4, PB.make { t in
                    t.int(1, 1)   // DATA
                    t.message(2, PB.make { h in h.int(1, id); h.int(2, 1); h.int(3, Int64(frame.count)); h.int(4, 0) })
                    t.message(3, PB.make { c in c.int(1, flags); c.int(2, offset); if !body.isEmpty { c.bytes(3, body) } })
                })
            })
        }
    }

    private func sharing(_ frame: PBMessage) throws {
        guard let v1 = frame.message(2) else { return }
        if v1.int(1) == 6 { return closed(QSError("\(deviceName) cancelled.")) }
        switch stage {
        case .pairedKey:
            sendSharing(type: 4) { $0.message(5, PB.make { $0.int(1, 3) }) }   // UNABLE: no Google account check
            stage = .pairedResult
        case .pairedResult:
            stage = .introduction
        case .introduction:
            guard let intro = v1.message(2) else { return }
            stage = .consent
            for f in intro.messages(1) {
                guard let id = f.int(3) else { continue }
                let name = (f.string(1) ?? "File").replacingOccurrences(of: "/", with: "_")
                files[id] = QSFile(name: name.hasPrefix(".") ? "_" + name : name, size: f.int(4) ?? 0, payloadID: id)
            }
            var text: String?
            if files.isEmpty, let t = intro.messages(2).first, let id = t.int(4) {
                textPayload = (id, t.int(3) == 2)
                text = t.string(2) ?? "Text"
            }
            guard !files.isEmpty || text != nil else { return respond(4) }   // UNSUPPORTED_ATTACHMENT_TYPE
            let list = files.values.sorted { $0.name < $1.name }.map { ($0.name, $0.size) }
            let pin = self.pin, name = deviceName
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.window = QuickShareWindow.ask(from: name, files: list, text: text, pin: pin) { accept, folder in
                        self.queue.async { accept ? self.accept(into: folder) : self.respond(2) }
                    }
                }
            }
        default: break
        }
    }

    private func respond(_ status: Int64) {
        sendSharing(type: 2) { $0.message(3, PB.make { $0.int(1, status) }) }
        if status != 1 { disconnect() }
    }

    private func accept(into folder: URL) {
        self.folder = folder
        do {
            for f in files.values {
                let url = FileOps.freeName(for: f.name, in: folder, copySuffix: false)
                FileManager.default.createFile(atPath: url.path, contents: nil)
                f.url = url
                f.handle = try FileHandle(forWritingTo: url)
            }
        } catch {
            return fail(error)
        }
        stage = .receiving
        respond(1)
    }

    private func fileChunk(_ id: Int64, offset: Int64, body: Data, last: Bool) throws {
        guard stage == .receiving, let f = files[id] else { throw QSError("The phone sent a file that wasn't announced.") }
        guard offset == f.received, f.received + Int64(body.count) <= f.size else { throw QSError("\(f.name) arrived in the wrong order.") }
        if !body.isEmpty {
            f.handle?.write(body)
            f.received += Int64(body.count)
            reportProgress()
        }
        if last {
            try? f.handle?.close()
            f.handle = nil
            f.done = true
            if files.values.allSatisfy(\.done) { completed() }
        }
    }

    private var lastReport = Date.distantPast
    private func reportProgress() {
        let now = Date()
        guard now.timeIntervalSince(lastReport) > 0.1 else { return }
        lastReport = now
        let done = files.values.reduce(0) { $0 + $1.received }, total = files.values.reduce(0) { $0 + $1.size }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.window?.progress(done, of: total) } }
    }

    private func completed() {
        let urls = files.values.compactMap(\.url).sorted { $0.lastPathComponent < $1.lastPathComponent }
        files.removeAll()   // nothing left to clean up
        DispatchQueue.main.async { MainActor.assumeIsolated { self.window?.received(urls) } }
        disconnect()
    }

    private func receivedText(_ data: Data, isLink: Bool) {
        let text = String(decoding: data, as: UTF8.self)
        DispatchQueue.main.async { MainActor.assumeIsolated { self.window?.receivedText(text, isLink: isLink) } }
        disconnect()
    }

    private func startKeepAlive() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 10, repeating: 10)
        t.setEventHandler { [weak self] in
            guard let self, self.stage != .closed else { return }
            self.sendSecure(self.offline(type: 5) { $0.message(6, PB.make { $0.int(1, 0) }) })
        }
        t.resume()
        keepAlive = t
    }

    private func disconnect() {
        guard stage != .closed else { return }
        let bye = offline(type: 6) { $0.message(7, PB.make { _ in }) }
        encrypted ? sendSecure(bye) : send(bye)
        queue.asyncAfter(deadline: .now() + 0.5) { self.closed(nil) }
    }

    private func fail(_ error: Error) {
        guard stage != .closed else { return }
        closed(error)
    }

    /// The end, however it came: half-received files are removed.
    private func closed(_ error: Error?) {
        guard stage != .closed else { return }
        QSLog("closed at %@: %@", String(describing: stage), error?.localizedDescription ?? "fine")
        stage = .closed
        keepAlive?.cancel()
        connection.cancel()
        for f in files.values where !f.done {
            try? f.handle?.close()
            if let url = f.url { try? FileManager.default.removeItem(at: url) }
        }
        let wasReceiving = !files.isEmpty
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let error, wasReceiving || self.window != nil { self.window?.failed(error.localizedDescription) }
                self.window?.connectionEnded()
                self.finished?()
            }
        }
    }
}
