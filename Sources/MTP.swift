// Phones and cameras over USB: MTP (and plain PTP) spoken directly with Apple's IOUSBHost, so nothing needs
// installing. Android phones in "File transfer" mode and most cameras show a still-image interface (class 6,
// subclass 1). Only one program can hold it at a time: Google's Android File Transfer grabs it whenever it runs.
// Everything here blocks; callers run it on `queue`.

import AppKit
import CryptoKit
import IOKit
import IOUSBHost

struct MTPStorage: Equatable {
    let id: UInt32
    let name: String
    let capacity: UInt64
    let free: UInt64
}

struct MTPObject {
    let handle: UInt32
    var storage: UInt32
    var parent: UInt32
    var name: String
    var size: UInt64
    var format: UInt16
    var modified: Date?
    var isFolder: Bool { format == 0x3001 }
    var isImage: Bool { (0x3800...0x38FF).contains(format) || ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "dng"].contains(ext) }
    var isVideo: Bool { ["mp4", "mov", "3gp", "mkv", "webm"].contains(ext) }
    var ext: String { (name as NSString).pathExtension.lowercased() }
}

struct MTPError: LocalizedError {
    let message: String
    var code: UInt16 = 0
    var errorDescription: String? { message }
    static let cancelled = MTPError(message: "Cancelled.")

    static func response(_ code: UInt16, _ op: String) -> MTPError {
        let text: String
        switch code {
        case 0x2009: text = "That item is no longer on the phone."
        case 0x200C: text = "The phone is full."
        case 0x200D, 0x200E: text = "The phone doesn't allow changes here."
        case 0x2013: text = "The phone doesn't have that storage any more."
        case 0x2019: text = "The phone is busy. Try again in a moment."
        case 0x201D: text = "The phone refused that name."
        case 0x2005: text = "The phone doesn't support this."
        default: text = "The phone answered \(String(format: "0x%04X", code)) to \(op)."
        }
        return MTPError(message: text, code: code)
    }
}

/// A phone or camera that is plugged in, as the USB registry lists it (not yet opened).
struct MTPDeviceInfo: Equatable {
    /// The phone itself: its USB serial number (with vendor and product), so it stays the same phone when it
    /// drops off the bus and comes back (it does, e.g. after a crash or when its USB mode changes).
    let id: UInt64
    let entry: UInt64       // registry entry ID of the interface right now (changes on every reconnect)
    let name: String
    let owner: String?      // "pid 3006, Android File Tra" when another program holds it

    static func scan() -> [MTPDeviceInfo] {
        var found: [MTPDeviceInfo] = []
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching(), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            if let info = info(s) { found.append(info) }
        }
        return found
    }

    static func matching() -> CFMutableDictionary {
        let d = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
        d["bInterfaceClass"] = 6
        d["bInterfaceSubClass"] = 1
        return d
    }

    static func info(_ s: io_service_t) -> MTPDeviceInfo? {
        var entry: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(s, &entry)
        func prop(_ entry: io_registry_entry_t, _ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        var device: io_registry_entry_t = 0
        IORegistryEntryGetParentEntry(s, kIOServicePlane, &device)
        defer { if device != 0 { IOObjectRelease(device) } }
        let name = (prop(s, "USB Product Name") ?? (device != 0 ? prop(device, "USB Product Name") : nil)) as? String ?? "Phone"
        let owner = (device != 0 ? prop(device, "UsbExclusiveOwner") : nil) as? String ?? prop(s, "UsbExclusiveOwner") as? String
        // FNV-1a of vendor, product and serial: stable across reconnects and launches.
        let serial = (device != 0 ? prop(device, "USB Serial Number") ?? prop(device, "kUSBSerialNumberString") : nil) as? String
        var id = UInt64(entry)
        if let serial, !serial.isEmpty {
            let key = "\((device != 0 ? prop(device, "idVendor") : nil) as? Int ?? 0):\((device != 0 ? prop(device, "idProduct") : nil) as? Int ?? 0):\(serial)"
            id = key.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 } & 0x7FFF_FFFF_FFFF_FFFF
        }
        return MTPDeviceInfo(id: id, entry: entry, name: name, owner: owner)
    }

    static func service(_ entry: UInt64) -> io_service_t {
        IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(entry))
    }
}

final class MTPDevice: @unchecked Sendable {
    let info: MTPDeviceInfo
    let queue = DispatchQueue(label: "com.itzkin.elxplorer.mtp")
    private(set) var manufacturer = "", model = ""
    private var supported: Set<UInt16> = []
    private let iface: IOUSBHostInterface
    private let pipeIn: IOUSBHostPipe, pipeOut: IOUSBHostPipe
    private let maxPacket: Int
    private var tid: UInt32 = 0
    private let lock = NSLock()
    private var cancelFlag = false
    private static let chunk = 1 << 20   // bytes per USB request

    /// Ask to stop the transfer in progress (safe from any thread).
    func cancel() { lock.lock(); cancelFlag = true; lock.unlock() }
    var isCancelledNow: Bool { isCancelled }
    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelFlag }
    func resetCancel() { lock.lock(); cancelFlag = false; lock.unlock() }

    init(_ info: MTPDeviceInfo) throws {
        self.info = info
        let service = MTPDeviceInfo.service(info.entry)
        guard service != 0 else { throw MTPError(message: "\(info.name) was unplugged.") }
        defer { IOObjectRelease(service) }
        do {
            iface = try IOUSBHostInterface(__ioService: service, options: [], queue: DispatchQueue(label: "com.itzkin.elxplorer.usb"), interestHandler: nil)
        } catch {
            let owner = MTPDeviceInfo.info(service)?.owner
            throw MTPError(message: owner.map { "\(MTPDevice.ownerName($0)) is using \(info.name)." } ?? "Elxplorer couldn't open \(info.name): \(error.localizedDescription)")
        }
        var inAddr = 0, outAddr = 0, packet = 512
        var ep = IOUSBGetNextEndpointDescriptor(iface.configurationDescriptor, iface.interfaceDescriptor, nil)
        while let e = ep {
            if e.pointee.bmAttributes & 3 == 2 {
                if e.pointee.bEndpointAddress & 0x80 != 0 { inAddr = Int(e.pointee.bEndpointAddress) } else { outAddr = Int(e.pointee.bEndpointAddress) }
                packet = Int(e.pointee.wMaxPacketSize)
            }
            ep = IOUSBGetNextEndpointDescriptor(iface.configurationDescriptor, iface.interfaceDescriptor, UnsafePointer(OpaquePointer(e)))
        }
        guard inAddr != 0, outAddr != 0 else { iface.destroy(); throw MTPError(message: "\(info.name) has no file-transfer connection.") }
        pipeIn = try iface.copyPipe(withAddress: inAddr)
        pipeOut = try iface.copyPipe(withAddress: outAddr)
        maxPacket = max(packet, 64)
        try start()
    }

    /// "Android File Transfer" out of IOKit's "pid 3006, Android File Tra" (cut at 16 characters).
    static func ownerName(_ owner: String) -> String {
        let pidText = owner.split(separator: ",").first?.split(separator: " ").last.flatMap { Int32($0) }
        if let pid = pidText, let app = NSRunningApplication(processIdentifier: pid)?.localizedName { return app }
        return owner.split(separator: ",").dropFirst().joined(separator: ",").trimmingCharacters(in: .whitespaces)
    }

    private func start() throws {
        let d = try transaction(0x1001, [], tid0: true).data
        var r = Reader(d)
        r.u16(); r.u32(); r.u16(); r.string(); r.u16()
        supported = Set(r.u16Array())
        r.u16Array(); r.u16Array(); r.u16Array(); r.u16Array()
        manufacturer = r.string(); model = r.string()
        let open = try transaction(0x1002, [1], tid0: true, check: false)
        if open.code != 0x2001 && open.code != 0x201E { throw MTPError.response(open.code, "OpenSession") }
    }

    func close() {
        _ = try? transaction(0x1003, [], check: false)
        iface.destroy()
    }

    // MARK: Operations

    func storages() throws -> [MTPStorage] {
        var r = Reader(try transaction(0x1004, []).data)
        return try r.u32Array().compactMap { id in
            var s = Reader(try transaction(0x1005, [id]).data)
            s.u16(); s.u16(); s.u16()
            let capacity = s.u64(), free = s.u64()
            s.u32()
            let description = s.string(), label = s.string()
            return MTPStorage(id: id, name: description.isEmpty ? (label.isEmpty ? "Storage" : label) : description, capacity: capacity, free: free)
        }
    }

    /// The items in a folder (parent 0xFFFFFFFF = the storage's top level).
    func list(storage: UInt32, parent: UInt32) throws -> [MTPObject] {
        var r = Reader(try transaction(0x1007, [storage, 0, parent]).data)
        let handles = r.u32Array()
        if handles.isEmpty { return [] }
        // One request for every item's properties when the phone can (Android can); one per item otherwise.
        if supported.contains(0x9805), let all = try? propList(parent == 0xFFFFFFFF ? 0 : parent, depth: 1) {
            let wanted = Set(handles)
            let objects = all.filter { wanted.contains($0.handle) }.map { o -> MTPObject in var o = o; o.storage = storage; o.parent = parent; return o }
            if objects.count == handles.count { return objects }
        }
        return try handles.map { try object($0) }
    }

    func object(_ handle: UInt32) throws -> MTPObject {
        if supported.contains(0x9805), let o = try? propList(handle, depth: 0).first { return o }
        var r = Reader(try transaction(0x1008, [handle]).data)
        let storage = r.u32(), format = r.u16(); r.u16()
        var size = UInt64(r.u32())
        r.u16(); r.u32(); r.u32(); r.u32(); r.u32(); r.u32(); r.u32()
        let parent = r.u32(); r.u16(); r.u32(); r.u32()
        let name = r.string(); r.string()
        let modified = Self.date(r.string())
        if size == 0xFFFFFFFF, let big = try? transaction(0x9803, [handle, 0xDC04]).data, big.count >= 8 { var b = Reader(big); size = b.u64() }
        return MTPObject(handle: handle, storage: storage, parent: parent, name: name, size: size, format: format, modified: modified)
    }

    /// Properties for one item (depth 0) or a folder's children (depth 1). Android refuses "all properties" at
    /// once, so it's one request per property: four requests for a whole folder instead of one per item.
    private func propList(_ handle: UInt32, depth: UInt32) throws -> [MTPObject] {
        var byHandle: [UInt32: MTPObject] = [:], order: [UInt32] = []
        for prop: UInt32 in [0xDC07, 0xDC02, 0xDC04, 0xDC09] + (depth == 0 ? [0xDC0B, 0xDC01] : []) {
            var r = Reader(try transaction(0x9805, [handle, 0, prop, 0, depth]).data)
            for _ in 0..<r.u32() {
                let h = r.u32(), code = r.u16(), type = r.u16()
                let value = r.value(type)
                if r.failed { throw MTPError(message: "The phone sent a list Elxplorer couldn't read.") }
                if byHandle[h] == nil { byHandle[h] = MTPObject(handle: h, storage: 0, parent: 0, name: "", size: 0, format: 0x3000); order.append(h) }
                switch code {
                case 0xDC01: byHandle[h]?.storage = UInt32(truncatingIfNeeded: value.int)
                case 0xDC02: byHandle[h]?.format = UInt16(truncatingIfNeeded: value.int)
                case 0xDC04: byHandle[h]?.size = value.int
                case 0xDC07: byHandle[h]?.name = value.text
                case 0xDC09: byHandle[h]?.modified = Self.date(value.text)
                case 0xDC0B: byHandle[h]?.parent = UInt32(truncatingIfNeeded: value.int)
                default: break
                }
            }
        }
        return order.compactMap { byHandle[$0] }.filter { depth == 0 || $0.handle != handle }
    }

    /// Copies a file from the phone to `url`. `progress` gets bytes done so far.
    /// Copies a file off the phone. With `offset`, `url` already holds that many bytes of it (a copy that was cut
    /// off) and only the rest is read. `progress` gets the bytes written by this call. If the phone goes away
    /// halfway the part that arrived stays, so the copy can carry on later; a Cancel removes it.
    func download(_ object: MTPObject, to url: URL, offset: UInt64 = 0, progress: @escaping (UInt64) -> Void) throws {
        if offset == 0 || !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let out = try FileHandle(forWritingTo: url)
        var at = offset < object.size ? offset : 0
        try out.truncate(atOffset: at)
        try out.seek(toOffset: at)
        let start = at
        do {
            if at > 0 || (object.size >= 0xFFFFFFFF && supported.contains(0x95C1)) {
                // In pieces from where it is (and over 4 GB, because a single transfer can't state its length).
                let piece: UInt64 = 256 << 20
                while at < object.size {
                    let n = min(piece, object.size - at)
                    let before = at
                    if supported.contains(0x95C1) {
                        try transaction(0x95C1, [object.handle, UInt32(truncatingIfNeeded: at), UInt32(at >> 32), UInt32(n)]) { data in
                            out.write(data); at += UInt64(data.count); progress(at - start)
                        }
                    } else {
                        guard at + n <= 0xFFFFFFFF else { throw MTPError(message: "The phone can't carry on past 4 GB; copy \(object.name) again from the start.") }
                        try transaction(0x101B, [object.handle, UInt32(at), UInt32(n)]) { data in
                            out.write(data); at += UInt64(data.count); progress(at - start)
                        }
                    }
                    if at == before { throw MTPError(message: "\(object.name) stopped arriving.") }
                }
            } else {
                try transaction(0x1009, [object.handle]) { data in
                    out.write(data); at += UInt64(data.count); progress(at - start)
                }
            }
            try out.close()
        } catch {
            try? out.close()
            let cancelled = (error as? MTPError)?.message == MTPError.cancelled.message
            if cancelled || at == 0 { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    func thumbnail(_ handle: UInt32) throws -> Data { try transaction(0x100A, [handle]).data }

    /// `length` bytes from `offset` (GetPartialObject; the 64-bit form when the phone has it).
    func partial(_ object: MTPObject, offset: UInt64, length: UInt32) throws -> Data {
        if supported.contains(0x95C1) {
            return try transaction(0x95C1, [object.handle, UInt32(truncatingIfNeeded: offset), UInt32(offset >> 32), length]).data
        }
        guard offset + UInt64(length) <= 0xFFFFFFFF else { throw MTPError(message: "The phone can't read past 4 GB.") }
        return try transaction(0x101B, [object.handle, UInt32(offset), length]).data
    }

    /// SHA-256 of the whole file, read straight from the phone (nothing is saved).
    func sha256(_ object: MTPObject, progress: @escaping (UInt64) -> Void) throws -> Data {
        var hash = SHA256()
        var done: UInt64 = 0
        try transaction(0x1009, [object.handle]) { data in
            hash.update(data: data); done += UInt64(data.count); progress(done)
        }
        return Data(hash.finalize())
    }

    /// Sends a Mac file to the phone; returns the new item's handle.
    @discardableResult
    func upload(_ url: URL, name: String, storage: UInt32, parent: UInt32, progress: @escaping (UInt64) -> Void) throws -> UInt32 {
        let size = UInt64((try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let handle = try sendInfo(name: name, format: 0x3000, size: size, modified: modified, storage: storage, parent: parent)
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var sent: UInt64 = 0
        do {
            try transaction(0x100D, [], out: (size, { max in
                let data = (try? input.read(upToCount: max)) ?? Data()
                sent += UInt64(data.count); progress(sent)
                return data
            }))
        } catch {
            _ = try? transaction(0x100B, [handle, 0], check: false)   // don't leave half a file on the phone
            throw error
        }
        return handle
    }

    func makeFolder(_ name: String, storage: UInt32, parent: UInt32) throws -> UInt32 {
        try sendInfo(name: name, format: 0x3001, size: 0, modified: Date(), storage: storage, parent: parent)
    }

    func delete(_ handle: UInt32) throws { try transaction(0x100B, [handle, 0]) }

    func rename(_ handle: UInt32, to name: String) throws {
        var w = Writer(); w.string(name)
        let data = w.data
        try transaction(0x9804, [handle, 0xDC07], out: Self.once(data))
    }

    private func sendInfo(name: String, format: UInt16, size: UInt64, modified: Date, storage: UInt32, parent: UInt32) throws -> UInt32 {
        var w = Writer()
        w.u32(storage); w.u16(format); w.u16(0); w.u32(size >= 0xFFFFFFFF ? 0xFFFFFFFF : UInt32(size))
        w.u16(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0)
        w.u32(parent); w.u16(format == 0x3001 ? 1 : 0); w.u32(0); w.u32(0)
        w.string(name); w.string(Self.stamp(modified)); w.string(Self.stamp(modified)); w.string("")
        let data = w.data
        let r = try transaction(0x100C, [storage, parent], out: Self.once(data))
        guard r.params.count >= 3 else { throw MTPError(message: "The phone didn't accept \(name).") }
        return r.params[2]
    }

    // MARK: Transactions

    /// A data phase that is one small block.
    private static func once(_ data: Data) -> (UInt64, (Int) -> Data) {
        var given = false
        return (UInt64(data.count), { _ in defer { given = true }; return given ? Data() : data })
    }

    private struct Result { var code: UInt16; var params: [UInt32]; var data: Data }

    /// One MTP transaction: command, optional data phase (out: total length + a reader handing back up to n
    /// bytes; or in: delivered to `sink`, else collected), then the response.
    @discardableResult
    private func transaction(_ code: UInt16, _ params: [UInt32], tid0: Bool = false, check: Bool = true,
                             out: (UInt64, (Int) -> Data)? = nil, sink: ((Data) -> Void)? = nil) throws -> Result {
        let id: UInt32 = tid0 ? 0 : { tid += 1; return tid }()
        var w = Writer()
        w.u32(UInt32(12 + 4 * params.count)); w.u16(1); w.u16(code); w.u32(id)
        params.forEach { w.u32($0) }
        try write(w.data)

        if let (total, read) = out {
            var header = Writer()
            header.u32(total + 12 > 0xFFFFFFFF ? 0xFFFFFFFF : UInt32(total + 12)); header.u16(2); header.u16(code); header.u32(id)
            var first = header.data
            first.append(read(Self.chunk - 12))
            var sent = UInt64(first.count)
            try write(first)
            while sent < total + 12 {
                if isCancelled { try abort(id); throw MTPError.cancelled }
                let part = read(Self.chunk)
                if part.isEmpty { break }
                try write(part)
                sent += UInt64(part.count)
            }
            if sent % UInt64(maxPacket) == 0 { try write(Data()) }   // a zero-length packet ends the data
        }

        var collected = Data()
        var packet = try readPacket()
        if packet.count >= 12, packet[4] == 2 {
            let length = UInt64(Reader(packet).peekU32())
            var payload = packet.dropFirst(12)
            var got = UInt64(packet.count)
            func deliver(_ d: Data) { if let sink { sink(d) } else { collected.append(d) } }
            deliver(Data(payload))
            var last = packet.count
            while length == 0xFFFFFFFF ? last == Self.chunk : got < length {
                if isCancelled { try abort(id); throw MTPError.cancelled }
                payload = try readPacket()[...]
                got += UInt64(payload.count); last = payload.count
                if payload.isEmpty { break }
                deliver(Data(payload))
            }
            packet = try readPacket()
        }
        while packet.isEmpty { packet = try readPacket() }   // the zero-length packet after an exact-size data phase
        var r = Reader(packet)
        r.u32()
        guard r.u16() == 3 else { throw MTPError(message: "\(info.name) sent something unexpected.") }
        let result = r.u16()
        r.u32()
        var out: [UInt32] = []
        while r.remaining >= 4 { out.append(r.u32()) }
        if check && result != 0x2001 { throw MTPError.response(result, String(format: "0x%04X", code)) }
        return Result(code: result, params: out, data: collected)
    }

    private func write(_ d: Data) throws {
        let buffer = NSMutableData(data: d)
        var n = 0
        do { try pipeOut.__sendIORequest(with: buffer, bytesTransferred: &n, completionTimeout: 60) }
        catch { throw MTPError(message: "\(info.name) stopped answering. Is it still plugged in and unlocked?") }
    }

    private func readPacket() throws -> Data {
        let buffer = NSMutableData(length: Self.chunk)!
        var n = 0
        do { try pipeIn.__sendIORequest(with: buffer, bytesTransferred: &n, completionTimeout: 120) }
        catch { throw MTPError(message: "\(info.name) stopped answering. Is it still plugged in and unlocked?") }
        return Data(bytes: buffer.bytes, count: n)
    }

    /// PTP-over-USB cancel: tell the phone, clear both pipes, wait until it's ready again.
    private func abort(_ id: UInt32) throws {
        var w = Writer(); w.u16(0x4001); w.u32(id)
        let body = NSMutableData(data: w.data)
        var n = 0
        let interface = UInt16(iface.interfaceDescriptor.pointee.bInterfaceNumber)
        try? iface.__send(IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0x64, wValue: 0, wIndex: interface, wLength: 6), data: body, bytesTransferred: &n, completionTimeout: 5)
        try? pipeIn.__abort(with: .synchronous); try? pipeOut.__abort(with: .synchronous)
        try? pipeIn.clearStall(); try? pipeOut.clearStall()
        for _ in 0..<40 {
            let status = NSMutableData(length: 20)!
            try? iface.__send(IOUSBDeviceRequest(bmRequestType: 0xA1, bRequest: 0x67, wValue: 0, wIndex: interface, wLength: 20), data: status, bytesTransferred: &n, completionTimeout: 5)
            if n >= 4, Reader(status as Data).at(2) == 0x2001 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        resetCancel()
    }

    // MARK: Dates

    static func date(_ s: String) -> Date? {
        let digits = s.prefix(15)
        guard digits.count == 15 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f.date(from: String(digits))
    }

    static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f.string(from: d)
    }
}

// MARK: Little-endian reading and writing

struct Reader {
    private let d: Data
    private var i: Int
    private(set) var failed = false
    init(_ d: Data) { self.d = Data(d); i = 0 }
    var remaining: Int { d.count - i }
    func peekU32() -> UInt32 { d.count >= 4 ? d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian : 0 }
    func at(_ offset: Int) -> UInt16 { offset + 2 <= d.count ? d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) }.littleEndian : 0 }
    private mutating func int<T: FixedWidthInteger>(_: T.Type) -> T {
        let n = MemoryLayout<T>.size
        guard i + n <= d.count else { failed = true; i = d.count; return 0 }
        defer { i += n }
        return T(littleEndian: d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: T.self) })
    }
    @discardableResult mutating func u8() -> UInt8 { int(UInt8.self) }
    @discardableResult mutating func u16() -> UInt16 { int(UInt16.self) }
    @discardableResult mutating func u32() -> UInt32 { int(UInt32.self) }
    @discardableResult mutating func u64() -> UInt64 { int(UInt64.self) }
    @discardableResult mutating func string() -> String {
        let count = Int(u8())
        guard count > 0 else { return "" }
        var units: [UInt16] = []
        for _ in 0..<count { units.append(u16()) }
        if units.last == 0 { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }
    @discardableResult mutating func u16Array() -> [UInt16] { (0..<min(Int(u32()), remaining / 2)).map { _ in u16() } }
    @discardableResult mutating func u32Array() -> [UInt32] { (0..<min(Int(u32()), remaining / 4)).map { _ in u32() } }

    struct Value { var int: UInt64 = 0; var text = "" }
    /// One property value of the given MTP data type.
    mutating func value(_ type: UInt16) -> Value {
        switch type {
        case 0x0001, 0x0002: return Value(int: UInt64(u8()))
        case 0x0003, 0x0004: return Value(int: UInt64(u16()))
        case 0x0005, 0x0006: return Value(int: UInt64(u32()))
        case 0x0007, 0x0008: return Value(int: u64())
        case 0x0009, 0x000A: let low = u64(); u64(); return Value(int: low)
        case 0xFFFF: return Value(text: string())
        default:
            if type & 0x4000 != 0 {   // an array: skip it
                let n = Int(u32())
                for _ in 0..<min(n, remaining) { _ = value(type & ~0x4000) }
                return Value()
            }
            failed = true
            return Value()
        }
    }
}

struct Writer {
    private(set) var data = Data()
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func string(_ s: String) {
        if s.isEmpty { data.append(0); return }
        let units = Array(s.utf16.prefix(254)) + [0]
        data.append(UInt8(units.count))
        units.forEach { u16($0) }
    }
}
