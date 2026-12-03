// The preview pane (Quick Look, which covers pictures, video, PDF, Office, 3D…) plus the file's details,
// and the Properties window.

import AppKit
import Quartz
import AVKit
import UniformTypeIdentifiers
import PDFKit
import SceneKit
import SceneKit.ModelIO
import ModelIO
import QuickLookThumbnailing

enum Details {
    /// Readable facts about a file from Spotlight's metadata: dimensions, duration, camera, pages, source…
    static func facts(_ url: URL) -> [(String, String)] {
        var rows: [(String, String)] = []
        guard let md = MDItemCreateWithURL(nil, url as CFURL) else { return rows }
        func value(_ key: CFString) -> Any? { MDItemCopyAttribute(md, key) }
        func number(_ key: CFString) -> Double? { (value(key) as? NSNumber)?.doubleValue }

        // Pictures: read straight from the file, which works where Spotlight hasn't indexed it (other drives, new downloads).
        let picture = image(url)
        if !picture.isEmpty { rows += picture }
        if picture.isEmpty, let w = number(kMDItemPixelWidth), let h = number(kMDItemPixelHeight) { rows.append(("Dimensions", "\(Int(w)) × \(Int(h))")) }
        if let s = number(kMDItemDurationSeconds), s > 0 {
            rows.append(("Length", Duration.seconds(s).formatted(.time(pattern: s >= 3600 ? .hourMinuteSecond : .minuteSecond))))
        }
        if let codecs = value(kMDItemCodecs) as? [String], !codecs.isEmpty { rows.append(("Codecs", codecs.joined(separator: ", "))) }
        if let rate = number(kMDItemTotalBitRate) ?? number(kMDItemAudioBitRate) { rows.append(("Bit rate", "\(Int(rate / 1000)) kbps")) }
        if picture.isEmpty { spotlightPhoto(&rows, value, number) }
        if let pages = number(kMDItemNumberOfPages) { rows.append(("Pages", "\(Int(pages))")) }
        if let title = value(kMDItemTitle) as? String, !title.isEmpty { rows.append(("Title", title)) }
        if let authors = value(kMDItemAuthors) as? [String], !authors.isEmpty { rows.append(("Authors", authors.joined(separator: ", "))) }
        if let version = value(kMDItemVersion) as? String { rows.append(("Version", version)) }
        if let from = value(kMDItemWhereFroms) as? [String], let first = from.first { rows.append(("Downloaded from", first)) }
        if picture.isEmpty, let lat = number(kMDItemLatitude), let lon = number(kMDItemLongitude) { rows.append(("GPS", String(format: "%.5f, %.5f", lat, lon))) }
        return rows
    }

    /// Camera and exposure from Spotlight, for files ImageIO can't read.
    private static func spotlightPhoto(_ rows: inout [(String, String)], _ value: (CFString) -> Any?, _ number: (CFString) -> Double?) {
        let camera = [value(kMDItemAcquisitionMake) as? String, value(kMDItemAcquisitionModel) as? String].compactMap { $0 }
        if !camera.isEmpty { rows.append(("Camera", camera.joined(separator: " "))) }
        var exposure: [String] = []
        if let f = number(kMDItemFNumber) { exposure.append(String(format: "ƒ/%.1f", f)) }
        if let t = number(kMDItemExposureTimeSeconds), t > 0 { exposure.append(t < 1 ? "1/\(Int((1 / t).rounded()))s" : String(format: "%.1fs", t)) }
        if let iso = number(kMDItemISOSpeed) { exposure.append("ISO \(Int(iso))") }
        if let mm = number(kMDItemFocalLength) { exposure.append("\(Int(mm)) mm") }
        if !exposure.isEmpty { rows.append(("Exposure", exposure.joined(separator: "  "))) }
    }

    /// Resolution, colour and EXIF of a picture, read from the file's header (the pixels aren't decoded).
    static func image(_ url: URL) -> [(String, String)] {
        guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return [] }
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let gps = p[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        func num(_ d: [CFString: Any], _ k: CFString) -> Double? { (d[k] as? NSNumber)?.doubleValue }
        func text(_ d: [CFString: Any], _ k: CFString) -> String? {
            (d[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).nilIfEmpty
        }
        var rows: [(String, String)] = []

        if var w = num(p, kCGImagePropertyPixelWidth), var h = num(p, kCGImagePropertyPixelHeight) {
            if let o = num(p, kCGImagePropertyOrientation), o >= 5 { swap(&w, &h) }   // stored sideways, shown upright
            let mp = w * h / 1_000_000
            rows.append(("Dimensions", "\(Int(w)) × \(Int(h))" + (mp >= 0.1 ? String(format: "  (%.1f MP)", mp) : "")))
        }
        if let dpi = num(p, kCGImagePropertyDPIWidth), dpi > 0 {
            let h = num(p, kCGImagePropertyDPIHeight) ?? dpi
            rows.append(("Resolution", h == dpi ? "\(Int(dpi.rounded())) dpi" : "\(Int(dpi.rounded())) × \(Int(h.rounded())) dpi"))
        }
        let profile = text(p, kCGImagePropertyProfileName)?.replacingOccurrences(of: " IEC61966-2.1", with: "")
        var colour = [text(p, kCGImagePropertyColorModel), profile].compactMap { $0 }
        if let bits = num(p, kCGImagePropertyDepth) { colour.append("\(Int(bits))-bit") }
        if (p[kCGImagePropertyHasAlpha] as? Bool) == true { colour.append("transparency") }
        if !colour.isEmpty { rows.append(("Color", colour.joined(separator: " · "))) }
        let frames = CGImageSourceGetCount(source)
        if frames > 1 { rows.append(("Frames", "\(frames)")) }

        if let taken = text(exif, kCGImagePropertyExifDateTimeOriginal) ?? text(tiff, kCGImagePropertyTIFFDateTime) {
            let f = DateFormatter(); f.dateFormat = "yyyy:MM:dd HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX")
            rows.append(("Taken", f.date(from: taken).map { Format.date.string(from: $0) } ?? taken))
        }
        let make = text(tiff, kCGImagePropertyTIFFMake), model = text(tiff, kCGImagePropertyTIFFModel)
        // Most models already start with the make ("Canon EOS R5"); don't say it twice.
        let repeatsMake = make.map { model?.localizedCaseInsensitiveContains($0) ?? false } ?? false
        let cam = [repeatsMake ? nil : make, model].compactMap { $0 }.joined(separator: " ")
        if !cam.isEmpty { rows.append(("Camera", cam)) }
        if let lens = text(exif, kCGImagePropertyExifLensModel) { rows.append(("Lens", lens)) }

        var exposure: [String] = []
        if let f = num(exif, kCGImagePropertyExifFNumber) { exposure.append(String(format: "ƒ/%.1f", f)) }
        if let t = num(exif, kCGImagePropertyExifExposureTime), t > 0 {
            exposure.append(t < 1 ? "1/\(Int((1 / t).rounded()))s" : String(format: "%.1fs", t))
        }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first { exposure.append("ISO \(iso.intValue)") }
        if let bias = num(exif, kCGImagePropertyExifExposureBiasValue), abs(bias) >= 0.05 { exposure.append(String(format: "%+.1f EV", bias)) }
        if !exposure.isEmpty { rows.append(("Exposure", exposure.joined(separator: "  "))) }
        if let mm = num(exif, kCGImagePropertyExifFocalLength) {
            var focal = String(format: mm < 10 ? "%.1f mm" : "%.0f mm", mm)
            if let eq = num(exif, kCGImagePropertyExifFocalLenIn35mmFilm), eq > 0, Int(eq) != Int(mm) { focal += "  (\(Int(eq)) mm full-frame)" }
            rows.append(("Focal length", focal))
        }
        if let flash = num(exif, kCGImagePropertyExifFlash) { rows.append(("Flash", Int(flash) & 1 == 1 ? "Fired" : "Off")) }
        if let wb = num(exif, kCGImagePropertyExifWhiteBalance) { rows.append(("White balance", wb == 0 ? "Auto" : "Manual")) }
        if let software = text(tiff, kCGImagePropertyTIFFSoftware) { rows.append(("Software", software)) }

        if var lat = num(gps, kCGImagePropertyGPSLatitude), var lon = num(gps, kCGImagePropertyGPSLongitude) {
            if text(gps, kCGImagePropertyGPSLatitudeRef) == "S" { lat = -lat }
            if text(gps, kCGImagePropertyGPSLongitudeRef) == "W" { lon = -lon }
            var place = String(format: "%.5f, %.5f", lat, lon)
            if let alt = num(gps, kCGImagePropertyGPSAltitude) {
                place += String(format: "  · %@%.0f m", num(gps, kCGImagePropertyGPSAltitudeRef) == 1 ? "−" : "", alt)
            }
            rows.append(("GPS", place))
        }
        return rows
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

@MainActor
final class PreviewPane: NSView {
    // Pictures and video get their own viewers (sharp, scalable, real playback controls);
    // everything else goes through Quick Look.
    var onClose: (() -> Void)?
    private let closeButton = NSButton()
    private let stage = NSView()
    private let preview = QLPreviewView(frame: .zero, style: .normal)!
    private let picture = NSImageView()
    private let player = AVPlayerView()
    private let pdf = PDFView()
    private let textScroll = NSTextView.scrollableTextView()
    private let model = SCNView()
    private let modelHint = NSTextField(labelWithString: "Drag to turn · Scroll to zoom · ⌥-drag to move")
    private let pile = PhotoPile()
    private let gallery = SelectionGrid()
    private let archive = ArchiveBrowser()
    private var pictureJob = 0
    private var pictureCache: [URL: NSImage] = [:]
    // Several items selected: the pile, a grid of all of them, or a carousel showing one at a time in its real viewer.
    private let modeBar = NSStackView()
    private let modes = NSSegmentedControl()
    private let previous = NSButton()
    private let next = NSButton()
    private let counter = NSTextField(labelWithString: "")
    private var modeBarHeight: NSLayoutConstraint!
    private var stageNormal: NSLayoutConstraint!
    private var stageTall: NSLayoutConstraint!
    private var many: [FileItem] = []     // in the order they were selected
    private var current = 0
    private var eventMonitor: Any?
    private var swipeX: CGFloat = 0, swipeY: CGFloat = 0
    private var swiped = false, lastNotch = Date.distantPast
    private static let modeIDs = ["pile", "grid", "carousel"]
    private let info = NSStackView()
    private var sizeJob: Thread?
    private var shown: URL?

    override init(frame: NSRect) {
        super.init(frame: frame)
        preview.autostarts = true
        preview.shouldCloseWithWindow = false
        info.orientation = .vertical
        info.alignment = .leading
        info.setClippingResistancePriority(.init(1), for: .horizontal)
        info.spacing = 4
        info.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 12, right: 12)
        let infoScroll = NSScrollView()
        let holder = FlippedView()   // details read from the top down, not pinned to the bottom
        holder.addSubview(info)
        info.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([info.topAnchor.constraint(equalTo: holder.topAnchor), info.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                                     info.trailingAnchor.constraint(equalTo: holder.trailingAnchor), info.bottomAnchor.constraint(equalTo: holder.bottomAnchor)])
        holder.translatesAutoresizingMaskIntoConstraints = false
        infoScroll.documentView = holder
        infoScroll.hasVerticalScroller = true
        infoScroll.drawsBackground = false
        picture.imageScaling = .scaleProportionallyDown
        picture.animates = true   // GIFs play
        // An image view wants to be as big as its image; here it should just fit whatever room the pane has.
        for v in [picture, preview, player, pdf, textScroll, model, pile, gallery, archive] as [NSView] {
            for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
                v.setContentCompressionResistancePriority(.init(1), for: axis)
                v.setContentHuggingPriority(.init(1), for: axis)
            }
        }
        player.controlsStyle = .inline
        player.showsFullScreenToggleButton = true
        pdf.autoScales = true
        pdf.displayMode = .singlePageContinuous
        pdf.backgroundColor = .clear
        if let text = textScroll.documentView as? NSTextView {
            text.isEditable = false
            text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            text.textContainerInset = NSSize(width: 6, height: 6)
            text.backgroundColor = .textBackgroundColor
        }
        textScroll.hasVerticalScroller = true
        // Drag turns the model like a turntable (left/right spins, up/down tilts, never flips over),
        // with a little momentum; scroll or pinch zooms, ⌥-drag moves it.
        model.allowsCameraControl = true
        model.defaultCameraController.interactionMode = .orbitTurntable
        model.defaultCameraController.inertiaEnabled = true
        model.autoenablesDefaultLighting = true
        model.backgroundColor = .clear
        modelHint.font = .systemFont(ofSize: 11)
        modelHint.textColor = .secondaryLabelColor
        modelHint.alignment = .center
        modelHint.translatesAutoresizingMaskIntoConstraints = false
        model.addSubview(modelHint)
        NSLayoutConstraint.activate([modelHint.centerXAnchor.constraint(equalTo: model.centerXAnchor),
                                     modelHint.bottomAnchor.constraint(equalTo: model.bottomAnchor, constant: -6)])
        for v in [preview, picture, player, pdf, textScroll, model, pile, gallery, archive] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            stage.addSubview(v)
            NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: stage.topAnchor, constant: 8),
                                         v.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -8),
                                         v.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: 8),
                                         v.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: -8)])
        }
        stage.wantsLayer = true
        gallery.isHidden = true
        gallery.onPick = { [weak self] index in self?.openInCarousel(index) }
        buildModeBar()
        for v in [modeBar, stage, infoScroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        modeBarHeight = modeBar.heightAnchor.constraint(equalToConstant: 0)
        stageNormal = stage.heightAnchor.constraint(equalTo: heightAnchor, multiplier: 0.6)
        stageTall = stage.heightAnchor.constraint(equalTo: heightAnchor, multiplier: 0.8)   // the grid needs the room
        NSLayoutConstraint.activate([
            modeBar.topAnchor.constraint(equalTo: topAnchor), modeBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            modeBar.trailingAnchor.constraint(equalTo: trailingAnchor), modeBarHeight, stageNormal,
            stage.topAnchor.constraint(equalTo: modeBar.bottomAnchor), stage.leadingAnchor.constraint(equalTo: leadingAnchor),
            stage.trailingAnchor.constraint(equalTo: trailingAnchor),
            infoScroll.topAnchor.constraint(equalTo: stage.bottomAnchor), infoScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            infoScroll.trailingAnchor.constraint(equalTo: trailingAnchor), infoScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            holder.widthAnchor.constraint(equalTo: infoScroll.contentView.widthAnchor),
            holder.topAnchor.constraint(equalTo: infoScroll.contentView.topAnchor),
        ])
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close Preview")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        closeButton.isBordered = false
        closeButton.toolTip = "Close Preview"
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        closeButton.wantsLayer = true   // stays above the viewers, which draw in layers of their own
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(closeButton)
        NSLayoutConstraint.activate([closeButton.topAnchor.constraint(equalTo: topAnchor, constant: 6),
                                     closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)])
    }

    @objc private func closePressed() { onClose?() }

    required init?(coder: NSCoder) { fatalError() }

    /// `items` in the order they were selected; with several, the most recent ends up on top of the pile.
    func show(_ items: [FileItem]) {
        if items.count > 1 { return showMany(items) }
        many = []
        setModeBar(visible: false)
        guard let item = items.first else {
            shown = nil
            display(nil)
            fill([], title: nil)
            return
        }
        showOne(item)
    }

    // MARK: Several selected

    private func buildModeBar() {
        modes.segmentCount = 3
        modes.trackingMode = .selectOne
        modes.controlSize = .small
        for (i, (symbol, label)) in [("square.stack", "Pile"), ("square.grid.2x2", "Grid"), ("rectangle.split.3x1", "Carousel")].enumerated() {
            modes.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: label), forSegment: i)
            modes.setToolTip(label, forSegment: i)
            modes.setWidth(30, forSegment: i)
        }
        modes.target = self
        modes.action = #selector(modeChanged)
        for (button, symbol, label, action) in [(previous, "chevron.left", "Previous", #selector(goPrevious)), (next, "chevron.right", "Next", #selector(goNext))] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.isBordered = false
            button.toolTip = label
            button.target = self
            button.action = action
            button.widthAnchor.constraint(equalToConstant: 22).isActive = true
        }
        counter.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        counter.textColor = .secondaryLabelColor
        let spring = NSView()
        spring.setContentHuggingPriority(.init(1), for: .horizontal)
        modeBar.setViews([modes, spring, previous, counter, next], in: .leading)
        modeBar.orientation = .horizontal
        modeBar.spacing = 4
        modeBar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 30)   // the close button sits at the end
        modeBar.isHidden = true
    }

    private func setModeBar(visible: Bool) {
        modeBar.isHidden = !visible
        modeBarHeight.constant = visible ? 30 : 0
        if !visible { setEventsWatched(false); setStage(tall: false) }
    }

    private func setStage(tall: Bool) {
        guard stageTall.isActive != tall else { return }
        stageNormal.isActive = false
        stageTall.isActive = false
        (tall ? stageTall : stageNormal)?.isActive = true
    }

    private func showMany(_ items: [FileItem]) {
        let before = many.map(\.url), urls = items.map(\.url)
        if urls != before {
            let viewing = many.indices.contains(current) ? many[current].url : nil
            // Something newly selected comes to the front, as on the pile; otherwise stay on what you're looking at.
            if let added = urls.lastIndex(where: { !before.contains($0) }), !before.isEmpty { current = added }
            else if let viewing, let same = urls.firstIndex(of: viewing) { current = same }
            else { current = urls.count - 1 }
        }
        many = items
        setModeBar(visible: true)
        render()
    }

    private func render() {
        let mode = Settings.shared.multiPreview
        modes.selectedSegment = Self.modeIDs.firstIndex(of: mode) ?? 0
        let carousel = mode == "carousel"
        for v in [previous, counter, next] as [NSView] { v.isHidden = !carousel }
        setEventsWatched(carousel)
        setStage(tall: mode == "grid")
        if carousel {
            guard many.indices.contains(current) else { return }
            counter.stringValue = "\(current + 1) of \(many.count)"
            showOne(many[current])
            return
        }
        shown = nil
        display(nil)
        if mode == "grid" {
            gallery.isHidden = false
            gallery.show(many)
            fillSummary(many)
        } else {
            showPile(many)
        }
    }

    @objc private func modeChanged() {
        Settings.shared.multiPreview = Self.modeIDs[max(0, modes.selectedSegment)]
        render()
    }

    private func openInCarousel(_ index: Int) {
        current = index
        Settings.shared.multiPreview = "carousel"
        render()
    }

    @objc private func goPrevious() { move(-1) }
    @objc private func goNext() { move(1) }

    /// One step along the carousel, sliding the way your fingers went. It goes round at the ends.
    private func move(_ step: Int) {
        guard many.count > 1 else { return }
        current = (current + step + many.count) % many.count
        let slide = CATransition()
        slide.type = .push
        slide.subtype = step > 0 ? .fromRight : .fromLeft
        slide.duration = 0.2
        slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
        stage.layer?.add(slide, forKey: "slide")
        render()
        preload()
    }

    /// The pictures either side, so the next one is there the moment it slides in.
    private func preload() {
        let near = [-1, 1].map { many[(current + $0 + many.count) % many.count] }.filter { viewer(for: $0) == .picture }
        pictureCache = pictureCache.filter { url, _ in url == many[current].url || near.contains { $0.url == url } }
        let longest = pictureSize
        for item in near where pictureCache[item.url] == nil {
            let url = item.url
            DispatchQueue.global(qos: .utility).async {
                let image = Self.renderPicture(url, longest: longest)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in self?.pictureCache[url] = image }
                }
            }
        }
    }

    /// Swipes, the mouse wheel and ← → while the carousel is showing.
    private func setEventsWatched(_ watched: Bool) {
        if watched, eventMonitor == nil {
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor else { return event }
                    if event.type == .keyDown { return self.handleKey(event) ? nil : event }
                    guard self.stage.bounds.contains(self.stage.convert(event.locationInWindow, from: nil)) else { return event }
                    return self.handleScroll(event) ? nil : event
                }
            }
        } else if !watched, let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setEventsWatched(false) }
    }

    /// ← and → step through the carousel while you're in the file list, which has no use for them.
    func handleKey(_ event: NSEvent) -> Bool {
        guard event.keyCode == 123 || event.keyCode == 124, window?.firstResponder is FileTable,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        move(event.keyCode == 124 ? 1 : -1)
        return true
    }

    func handleScroll(_ event: NSEvent) -> Bool {
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        guard event.hasPreciseScrollingDeltas else {
            // A mouse wheel: each notch is a step. Sideways always; up and down unless the viewer scrolls by itself.
            let sideways = abs(dx) > abs(dy)
            guard sideways || [.picture, .video].contains(viewer(for: many.indices.contains(current) ? many[current] : nil)) else { return false }
            let amount = sideways ? dx : dy
            guard amount != 0 else { return false }
            if Date().timeIntervalSince(lastNotch) > 0.12 {
                lastNotch = Date()
                move(amount < 0 ? 1 : -1)
            }
            return true
        }
        // A trackpad: a sideways swipe is one step, however far it goes; the coasting after it is ignored.
        if !event.momentumPhase.isEmpty { return swiped }
        if event.phase == .began { swipeX = 0; swipeY = 0; swiped = false }
        swipeX += dx
        swipeY += dy
        guard swiped || abs(swipeX) > abs(swipeY) else { return false }
        if !swiped, abs(swipeX) > 40 {
            swiped = true
            move(swipeX < 0 ? 1 : -1)
        }
        return true
    }

    var carouselPosition: Int { current }

    private func showOne(_ item: FileItem) {
        setStage(tall: viewer(for: item) == .archive)   // a list of files needs the room
        guard item.url != shown else { return }
        shown = item.url
        display(item)
        var rows: [(String, String)] = [("Type", item.kind),
                                         ("Location", Home.abbreviate(item.url.deletingLastPathComponent().path))]
        if let s = item.size { rows.append(("Size", Format.size(s))) }
        if let m = item.modified { rows.append(("Modified", Format.date.string(from: m))) }
        if let c = item.created { rows.append(("Created", Format.date.string(from: c))) }
        if !item.tags.isEmpty { rows.append(("Tags", item.tags.joined(separator: ", "))) }
        rows += Details.facts(item.url)
        fill(rows, title: item.name)
        if item.isFolder { measure(item.url) }
    }

    private func showPile(_ items: [FileItem]) {
        pile.isHidden = false
        pile.show(items.suffix(7).map(\.url), total: items.count)
        fillSummary(items)
    }

    private func fillSummary(_ items: [FileItem]) {
        // "9 JPEG images, 2 QuickTime movies": what's in the selection, most common first.
        let kinds = Dictionary(grouping: items, by: \.kind).map { ($0.key, $0.value.count) }.sorted { $0.1 > $1.1 }
        let summary = kinds.prefix(4).map { "\($0.1) \($0.0)" }.joined(separator: "\n") + (kinds.count > 4 ? "\n…" : "")
        let bytes = items.reduce(Int64(0)) { $0 + ($1.isFolder ? FolderSizes.shared.cached($1.url) ?? 0 : $1.size ?? 0) }
        fill([("Selected", "\(items.count) items"), ("Size", Format.size(bytes)), ("Contains", summary)], title: nil)
    }

    private enum Viewer { case quickLook, picture, video, pdf, text, model, archive }

    private func viewer(for item: FileItem?) -> Viewer {
        guard let item, !item.isFolder else { return .quickLook }
        if FileItem.modelExtensions.contains(item.url.pathExtension.lowercased()) { return .model }
        if Archive.extensions.contains(item.url.pathExtension.lowercased()) { return .archive }
        guard let type = item.typeID.flatMap(UTType.init) else { return .quickLook }
        if type.conforms(to: .image) { return .picture }
        if type.conforms(to: .audiovisualContent) { return .video }
        if type.conforms(to: .pdf) { return .pdf }
        if [.text, .sourceCode, .json, .xml, .propertyList].contains(where: { type.conforms(to: $0) }), !type.conforms(to: .rtf) { return .text }
        return .quickLook
    }

    private func display(_ item: FileItem?) {
        player.player?.pause()
        let viewer = viewer(for: item)
        preview.isHidden = viewer != .quickLook
        picture.isHidden = viewer != .picture
        player.isHidden = viewer != .video
        pdf.isHidden = viewer != .pdf
        textScroll.isHidden = viewer != .text
        model.isHidden = viewer != .model
        archive.isHidden = viewer != .archive
        archive.show(viewer == .archive ? item?.url : nil)
        pile.isHidden = true
        gallery.isHidden = true
        preview.previewItem = viewer == .quickLook ? item?.url as NSURL? : nil
        player.player = viewer == .video ? item.map { AVPlayer(url: $0.url) } : nil
        pdf.document = viewer == .pdf ? item.flatMap { PDFDocument(url: $0.url) } : nil
        picture.image = nil
        model.scene = nil
        (textScroll.documentView as? NSTextView)?.string = ""
        guard let url = item?.url else { return }
        switch viewer {
        case .picture: loadPicture(url)
        case .text: loadText(url)
        case .model: loadModel(url)
        default: break
        }
    }

    /// The first 200 KB of a text or code file, in whatever encoding it's in.
    private func loadText(_ url: URL) {
        pictureJob += 1
        let job = pictureJob
        DispatchQueue.global(qos: .userInitiated).async {
            let limit = 200_000
            let handle = try? FileHandle(forReadingFrom: url)
            let data = (try? handle?.read(upToCount: limit)) ?? Data()
            try? handle?.close()
            var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
            let full = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if full > limit { text += "\n\n… (the preview shows the first 200 KB)" }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.pictureJob == job else { return }
                    (self.textScroll.documentView as? NSTextView)?.string = text
                    self.textScroll.documentView?.scroll(.zero)
                }
            }
        }
    }

    /// A 3D model you can turn and zoom. STL, OBJ and PLY go through Model I/O; USD, DAE, Alembic load directly.
    private func loadModel(_ url: URL) {
        pictureJob += 1
        let job = pictureJob
        DispatchQueue.global(qos: .userInitiated).async {
            let scene = Model3D.scene(url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.pictureJob == job else { return }
                    self.model.scene = scene
                    self.model.pointOfView = nil   // let SceneKit frame the whole model
                    if let scene { self.model.defaultCameraController.frameNodes(scene.rootNode.childNodes) }
                    if ProcessInfo.processInfo.environment["ELX_DEBUG"] != nil {
                        var meshes = 0, vertices = 0
                        scene?.rootNode.enumerateHierarchy { node, _ in
                            if let g = node.geometry { meshes += 1; vertices += g.sources(for: .vertex).first?.vectorCount ?? 0 }
                        }
                        print("3D:", url.lastPathComponent, "meshes", meshes, "vertices", vertices)
                    }
                }
            }
        }
    }

    /// A screen-sized rendering made in the background, so a 100-megapixel RAW doesn't stall the window.
    private func loadPicture(_ url: URL) {
        pictureJob += 1
        let job = pictureJob
        if let ready = pictureCache[url] {
            picture.image = ready
            return
        }
        let longest = pictureSize
        DispatchQueue.global(qos: .userInitiated).async {
            let image = Self.renderPicture(url, longest: longest)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.pictureJob == job else { return }
                    self.picture.image = image
                }
            }
        }
    }

    private var pictureSize: CGFloat { 2 * max(bounds.width, 600) }

    nonisolated private static func renderPicture(_ url: URL, longest: CGFloat) -> NSImage? {
        var image: NSImage?
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: longest] as CFDictionary) {
            // Animated GIFs keep their frames; everything else uses the downsized copy.
            image = url.pathExtension.lowercased() == "gif" ? NSImage(contentsOf: url) : NSImage(cgImage: cg, size: .zero)
        } else {
            image = NSImage(contentsOf: url)   // SVG, PDF-as-image and other things ImageIO can't read
        }
        return image
    }

    /// Folder size is worked out in the background and added when it's ready.
    private func measure(_ url: URL) {
        sizeJob?.cancel()
        let job = Thread { [weak self] in
            let (bytes, files, folders) = Format.deepSize(url)
            if Thread.current.isCancelled { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.shown == url else { return }
                    self.addRow("Size", "\(Format.size(bytes)) · \(files) files, \(folders) folders")
                }
            }
        }
        sizeJob = job
        job.start()
    }

    private func fill(_ rows: [(String, String)], title: String?) {
        info.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let title {
            let t = NSTextField(wrappingLabelWithString: title)
            t.font = .boldSystemFont(ofSize: 13)
            info.addArrangedSubview(yielding(t))
        }
        rows.forEach { addRow($0.0, $0.1) }
        needsLayout = true
    }

    /// Text in the pane wraps to the pane; it never asks for more room (which would stretch the window).
    private func yielding(_ label: NSTextField) -> NSTextField {
        label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        label.setContentHuggingPriority(.init(1), for: .horizontal)
        label.preferredMaxLayoutWidth = max(100, bounds.width - 24)
        return label
    }

    // The pane takes whatever size the window gives it, never the other way round.
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    override func layout() {
        super.layout()
        let width = max(100, bounds.width - 24)
        func update(_ view: NSView) {
            if let label = view as? NSTextField, label.preferredMaxLayoutWidth != width { label.preferredMaxLayoutWidth = width }
            view.subviews.forEach(update)
        }
        update(info)
    }

    private func addRow(_ key: String, _ value: String) {
        let k = NSTextField(labelWithString: key)
        k.font = .systemFont(ofSize: 11)
        k.textColor = .secondaryLabelColor
        let v = yielding(NSTextField(wrappingLabelWithString: value))
        v.font = .systemFont(ofSize: 12)
        v.isSelectable = true
        let pair = NSStackView(views: [k, v])
        pair.orientation = .vertical
        pair.alignment = .leading
        pair.spacing = 0
        pair.setClippingResistancePriority(.init(1), for: .horizontal)
        info.addArrangedSubview(pair)
    }
}

/// Properties (⌘I), like Explorer's: what it is, where it is, how big, when, and what's inside.
@MainActor
enum Properties {
    private static var windows: [NSWindow] = []

    static func show(_ item: FileItem) {
        let pane = PreviewPane(frame: NSRect(x: 0, y: 0, width: 380, height: 560))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 560),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "\(item.name) Properties"
        window.contentView = pane
        window.isReleasedWhenClosed = false
        window.center()
        pane.show([item])
        windows.append(window)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { note in
            MainActor.assumeIsolated { windows.removeAll { $0 === note.object as? NSWindow } }
        }
        window.makeKeyAndOrderFront(nil)
    }
}

/// Everything selected, as thumbnails. Click one to see it large in the carousel.
@MainActor
final class SelectionGrid: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    var onPick: ((Int) -> Void)?
    private let grid = NSCollectionView()
    private var items: [FileItem] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 100, height: 122)
        layout.minimumInteritemSpacing = 4
        layout.minimumLineSpacing = 6
        grid.collectionViewLayout = layout
        grid.register(IconItem.self, forItemWithIdentifier: IconItem.id)
        grid.dataSource = self
        grid.delegate = self
        grid.isSelectable = true
        grid.backgroundColors = [.clear]
        let scroll = NSScrollView()
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor)])
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ items: [FileItem]) {
        guard items.map(\.url) != self.items.map(\.url) else { return }
        self.items = items
        grid.reloadData()
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let tile = collectionView.makeItem(withIdentifier: IconItem.id, for: indexPath) as! IconItem
        let item = items[indexPath.item]
        tile.show(title: item.displayName, icon: item.icon, dimmed: false)
        tile.loadThumbnail(item.url)
        return tile
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        collectionView.deselectItems(at: indexPaths)
        if let index = indexPaths.first?.item { onPick?(index) }
    }
}

/// The tab on the window's right edge while the preview is away: click to open it.
final class PreviewOpener: NSView {
    var onOpen: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "Open Preview"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Open Preview")
        let icons = NSStackView(views: ["chevron.left", "sidebar.right"].map { symbol in
            let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
            icon.symbolConfiguration = .init(pointSize: 12, weight: .medium)
            icon.contentTintColor = .secondaryLabelColor
            return icon
        })
        icons.orientation = .vertical
        icons.spacing = 7
        icons.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icons)
        NSLayoutConstraint.activate([icons.centerXAnchor.constraint(equalTo: centerXAnchor), icons.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     widthAnchor.constraint(equalToConstant: 24), heightAnchor.constraint(equalToConstant: 60)])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        // Rounded on the left, flush with the window's edge on the right.
        let shape = NSBezierPath(roundedRect: NSRect(x: 0.5, y: 0.5, width: bounds.width + 10, height: bounds.height - 1), xRadius: 7, yRadius: 7)
        NSColor.controlBackgroundColor.setFill()
        shape.fill()
        NSColor.separatorColor.setStroke()
        shape.stroke()
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onOpen?() }
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Several selected items as a pile of cards: the newest selection on top, straight and in full view;
/// earlier ones peek out beneath it, turned a little, like prints on a table.
@MainActor
final class PhotoPile: NSView {
    private var urls: [URL] = []          // bottom → top
    private var total = 0
    private var images: [URL: CGImage] = [:]
    private static let cache = NSCache<NSURL, CGImage>()
    private let badge = CATextLayer()
    private let angles: [CGFloat] = [0, -7, 5, -4, 8, -9, 3]       // by distance from the top card
    private let offsets: [CGPoint] = [.zero, CGPoint(x: -14, y: 8), CGPoint(x: 16, y: -6), CGPoint(x: -8, y: -12),
                                      CGPoint(x: 12, y: 12), CGPoint(x: -18, y: -2), CGPoint(x: 6, y: 16)]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        badge.fontSize = 13
        badge.font = NSFont.boldSystemFont(ofSize: 13)
        badge.alignmentMode = .center
        badge.foregroundColor = NSColor.white.cgColor
        badge.backgroundColor = NSColor.controlAccentColor.cgColor
        badge.cornerRadius = 11
        badge.contentsScale = 2
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ urls: [URL], total: Int) {
        self.urls = urls
        self.total = total
        images = images.filter { urls.contains($0.key) }
        for url in urls where images[url] == nil {
            if let cached = Self.cache.object(forKey: url as NSURL) { images[url] = cached } else { load(url) }
        }
        needsLayout = true
    }

    private func load(_ url: URL) {
        let size = 700
        DispatchQueue.global(qos: .userInitiated).async {
            var image: CGImage?
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: size] as CFDictionary)
            }
            let deliver: @Sendable (CGImage?) -> Void = { image in
                guard let image else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        Self.cache.setObject(image, forKey: url as NSURL)
                        guard self.urls.contains(url) else { return }
                        self.images[url] = image
                        self.needsLayout = true
                    }
                }
            }
            if let image { deliver(image); return }
            // Not a picture: Quick Look's thumbnail (a PDF's first page, a video's frame, a document's icon).
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size), scale: 1, representationTypes: .all)
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in deliver(rep?.cgImage) }
        }
    }

    override func layout() {
        super.layout()
        layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        let box = CGSize(width: bounds.width * 0.72, height: bounds.height * 0.72)
        guard box.width > 20, box.height > 20 else { return }
        for (i, url) in urls.enumerated() {
            let depth = urls.count - 1 - i          // 0 for the top card
            let image = images[url]
            let aspect = image.map { CGFloat($0.width) / CGFloat(max($0.height, 1)) } ?? 1
            let scale = min(box.width / aspect, box.height)
            let size = CGSize(width: scale * aspect, height: scale)
            let card = CALayer()
            card.bounds = CGRect(origin: .zero, size: size)
            let offset = offsets[min(depth, offsets.count - 1)]
            card.position = CGPoint(x: bounds.midX + offset.x, y: bounds.midY + offset.y)
            card.contents = image
            card.contentsGravity = .resizeAspectFill
            card.masksToBounds = false
            card.backgroundColor = NSColor.secondarySystemFill.cgColor
            card.borderColor = NSColor.white.cgColor
            card.borderWidth = 4
            card.cornerRadius = 3
            card.shadowColor = NSColor.black.cgColor
            card.shadowOpacity = 0.35
            card.shadowRadius = 6
            card.shadowOffset = CGSize(width: 0, height: -2)
            card.setAffineTransform(CGAffineTransform(rotationAngle: angles[min(depth, angles.count - 1)] * .pi / 180))
            layer?.addSublayer(card)
        }
        if total > 1 {
            badge.string = "\(total)"
            let width = max(22, CGFloat("\(total)".count) * 9 + 12)
            badge.frame = CGRect(x: bounds.maxX - width - 12, y: bounds.maxY - 34, width: width, height: 22)
            layer?.addSublayer(badge)
        }
    }
}
