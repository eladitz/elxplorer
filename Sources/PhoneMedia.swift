// Seeing a phone's photos and videos without copying them first. Photos are read once into a cache (HEIC, JPEG,
// PNG… whatever macOS can show). Videos play straight off the phone: AVFoundation asks for the byte ranges it
// needs and they're read over USB with GetPartialObject, so a 2 GB video starts at once and only what's watched
// is read.

import AppKit
import AVFoundation
import AVKit
import UniformTypeIdentifiers

/// Answers AVFoundation's requests for a phone video's bytes.
final class PhoneVideoLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "elxphonevideo"
    let device: MTPDevice
    let object: MTPObject
    let queue = DispatchQueue(label: "com.itzkin.elxplorer.phonevideo")

    init(_ device: MTPDevice, _ object: MTPObject) {
        self.device = device
        self.object = object
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = UTType(filenameExtension: object.ext)?.identifier ?? UTType.mpeg4Movie.identifier
            info.contentLength = Int64(object.size)
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        let size = Int64(object.size)
        let start = data.currentOffset != 0 ? data.currentOffset : data.requestedOffset
        let end = data.requestsAllDataToEndOfResource ? size : min(size, data.requestedOffset + Int64(data.requestedLength))
        let device = self.device, object = self.object
        device.queue.async {
            var at = start
            while at < end {
                if request.isCancelled { return }
                let n = min(Int64(512 << 10), end - at)   // small pieces, so a seek isn't stuck behind a big read
                guard let chunk = try? device.partial(object, offset: UInt64(at), length: UInt32(n)), !chunk.isEmpty else {
                    request.finishLoading(with: MTPError(message: "The phone stopped sending the video."))
                    return
                }
                data.respond(with: chunk)
                at += Int64(chunk.count)
            }
            request.finishLoading()
        }
        return true
    }
}

/// The preview pane: the photo, the video (playing from the phone), or the file's icon, with name, size and date.
@MainActor
final class PhoneMediaPreview: NSView {
    private let image = NSImageView()
    private let player = AVPlayerView()
    private let caption = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private var loader: PhoneVideoLoader?
    private var token = 0
    private(set) var shown: MTPObject?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
        image.imageScaling = .scaleProportionallyUpOrDown
        image.imageAlignment = .alignCenter
        player.controlsStyle = .inline
        player.showsFullScreenToggleButton = true
        player.isHidden = true
        caption.font = .systemFont(ofSize: 11)
        caption.textColor = .secondaryLabelColor
        caption.alignment = .center
        caption.maximumNumberOfLines = 4
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        setContentHuggingPriority(.init(1), for: .vertical)
        for v in [image, player, caption, spinner] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        // Whatever height it's given: never pull the list beside it smaller (the player would rather be tiny).
        for v in [image, player] as [NSView] {
            v.setContentHuggingPriority(.init(1), for: .vertical)
            v.setContentHuggingPriority(.init(1), for: .horizontal)
            v.setContentCompressionResistancePriority(.init(1), for: .vertical)
            v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        }
        NSLayoutConstraint.activate([
            image.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            image.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            image.bottomAnchor.constraint(equalTo: caption.topAnchor, constant: -10),
            player.topAnchor.constraint(equalTo: image.topAnchor), player.bottomAnchor.constraint(equalTo: image.bottomAnchor),
            player.leadingAnchor.constraint(equalTo: image.leadingAnchor), player.trailingAnchor.constraint(equalTo: image.trailingAnchor),
            caption.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            caption.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            caption.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            spinner.centerXAnchor.constraint(equalTo: image.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: image.centerYAnchor),
        ])
        clear("Select a photo or video to see it here.")
    }

    required init?(coder: NSCoder) { fatalError() }

    func clear(_ text: String = "") {
        token += 1
        shown = nil
        stopVideo()
        image.image = nil
        image.isHidden = false
        spinner.stopAnimation(nil)
        caption.stringValue = text
    }

    /// Stops a playing video (the pane is hidden or the tab closes).
    func stopVideo() {
        player.player?.pause()
        player.player = nil
        player.isHidden = true
        loader = nil
    }

    func show(_ o: MTPObject, on d: MTPDevice) {
        if shown?.handle == o.handle { return }
        clear()
        shown = o
        let date = o.modified.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? ""
        caption.stringValue = [o.name, [Format.size(Int64(o.size)), date].filter { !$0.isEmpty }.joined(separator: " · ")].joined(separator: "\n")
        if o.isVideo { return playVideo(o, d) }
        guard o.isImage, o.size < 150_000_000 else {
            image.image = o.isFolder ? NSWorkspace.shared.icon(for: .folder) : NSWorkspace.shared.icon(for: UTType(filenameExtension: o.ext) ?? .data)
            return
        }
        let cached = Self.cacheFile(o, d)
        if let img = NSImage(contentsOf: cached), (try? cached.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == Int(o.size) {
            image.image = img
            return
        }
        spinner.startAnimation(nil)
        let mine = token
        d.queue.async {
            try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
            let ok = (try? d.download(o, to: cached) { _ in }) != nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.token == mine else { return }
                    self.spinner.stopAnimation(nil)
                    if ok, let img = NSImage(contentsOf: cached) {
                        self.image.image = img
                        if let rep = img.representations.first { self.caption.stringValue += " · \(rep.pixelsWide) × \(rep.pixelsHigh)" }
                    } else {
                        self.image.image = NSWorkspace.shared.icon(for: UTType(filenameExtension: o.ext) ?? .image)
                        self.caption.stringValue += "\nCouldn't read the picture."
                    }
                }
            }
        }
    }

    private func playVideo(_ o: MTPObject, _ d: MTPDevice) {
        let loader = PhoneVideoLoader(d, o)
        self.loader = loader
        // A made-up address: AVFoundation can't fetch it, so it asks the loader for every byte.
        let url = URL(string: "\(PhoneVideoLoader.scheme)://phone/\(o.handle)/\(o.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "video.mp4")")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        image.isHidden = true
        player.isHidden = false
        player.player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    }

    /// Photos read once stay in the cache (per phone, by date, size and name: handles change across reconnects), so going back to one is instant.
    nonisolated static func cacheFile(_ o: MTPObject, _ d: MTPDevice) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.itzkin.elxplorer/PhonePreview/\(d.info.id)/\(Int(o.modified?.timeIntervalSince1970 ?? 0))-\(o.size)-\(o.name.replacingOccurrences(of: "/", with: "_"))")
    }
}
