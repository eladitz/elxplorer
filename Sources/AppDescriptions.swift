// What an app is, in a sentence: a short list for well-known apps, then families by identifier prefix, then a
// sentence put together from what the app says about itself (its category, who signed it, where it came from).
// Works offline; nothing about your apps leaves the Mac.

import Foundation

enum AppDescriptions {
    static func describe(_ app: InstalledApp) -> String {
        let id = app.bundleID.lowercased()
        if let known = exact[id] { return known }
        if let (_, text) = families.first(where: { id.hasPrefix($0.0) }) { return text(app) }
        return fallback(app)
    }

    private static func fallback(_ app: InstalledApp) -> String {
        let by = app.developer.map { " from \($0)" } ?? ""
        let what: String
        switch app.category {
        case "Developer Tools": what = "A programming and development tool"
        case "Productivity": what = "A productivity app"
        case "Utilities": what = "A utility"
        case "Video": what = "A video app"
        case "Photography": what = "A photo app"
        case "Music": what = "A music app"
        case "Graphics Design": what = "A graphics and design app"
        case "Business": what = "A business app"
        case "Social Networking": what = "A messaging and social app"
        case "Education": what = "An education app"
        case "Reference": what = "A reference and reading app"
        case "Finance": what = "A finance app"
        case "Entertainment": what = "An entertainment app"
        case let c? where c.hasSuffix("Games"): what = "A game"
        case let c?: what = "An app in the \(c) category"
        case nil: what = app.bundleID.isEmpty ? "A small app or shortcut" : "An app"
        }
        var text = what + by
        if !text.hasSuffix(".") { text += "." }
        if app.fromAppStore { text += " Installed from the Mac App Store." }
        if app.bundleID.isEmpty { text += " It doesn't identify itself, so its leftovers can't be found." }
        return text
    }

    private static let families: [(String, (InstalledApp) -> String)] = [
        ("com.google.chrome.app.", { "A web app shortcut Chrome made for \($0.name); it opens the site in its own window." }),
        ("com.adobe.premierepro", { _ in "Adobe Premiere Pro: professional video editing, part of Creative Cloud." }),
        ("com.adobe.ame", { _ in "Adobe Media Encoder: exports and converts video for Premiere Pro and After Effects." }),
        ("com.adobe.premiererush", { _ in "Adobe Premiere Rush: quick video editing for social media." }),
        ("com.adobe.photoshop", { _ in "Adobe Photoshop: photo editing and image design, part of Creative Cloud." }),
        ("com.adobe.illustrator", { _ in "Adobe Illustrator: vector drawing and design." }),
        ("com.adobe.indesign", { _ in "Adobe InDesign: page layout for print and digital publishing." }),
        ("com.adobe.aftereffects", { _ in "Adobe After Effects: motion graphics and visual effects." }),
        ("com.adobe.lightroom", { _ in "Adobe Lightroom: organises and develops photos, RAW files included." }),
        ("com.adobe.bridge", { _ in "Adobe Bridge: browses and organises media files for the Adobe apps." }),
        ("com.adobe.aero", { _ in "Adobe Aero: builds augmented-reality scenes." }),
        ("com.adobe.acc", { _ in "Adobe Creative Cloud: installs, updates and signs in to the Adobe apps." }),
        ("com.jetbrains.", { "\($0.name): a JetBrains code editor (IDE)." }),
        ("com.microsoft.", { "\($0.name): a Microsoft app." }),
        ("com.blackmagic-design.", { "\($0.name): from Blackmagic Design, the makers of DaVinci Resolve and cinema cameras." }),
        ("com.sony.", { "\($0.name): Sony's camera software (Imaging Edge) for viewing, editing or shooting remotely." }),
        ("com.itzkin.", { "\($0.name): one of Elad Itzkin's apps." }),
        ("com.autodesk.", { "\($0.name): Autodesk software or its installer." }),
        ("com.apple.", { "\($0.name): an Apple app." }),
    ]

    private static let exact: [String: String] = [
        // Apple
        "com.apple.safari": "Apple's web browser, built into macOS.",
        "com.apple.iwork.pages": "Apple's word processor for documents, letters and books.",
        "com.apple.iwork.numbers": "Apple's spreadsheet app.",
        "com.apple.iwork.keynote": "Apple's presentation app, for slides.",
        "com.apple.garageband10": "Apple's music studio: record, play virtual instruments and make songs. Its sound library is large and stored separately.",
        "com.apple.imovieapp": "Apple's simple video editor.",
        "com.apple.finalcuttrial": "Trial of Final Cut Pro, Apple's professional video editor.",
        "com.apple.finalcut": "Final Cut Pro, Apple's professional video editor.",
        "com.apple.logic10": "Logic Pro, Apple's professional music production app.",
        "com.apple.dt.xcode": "Apple's tools for building Mac and iPhone apps. Very large; also keeps simulators and caches in ~/Library/Developer.",
        "com.apple.transporterapp": "Uploads apps and builds to App Store Connect.",
        "com.apple.configurator.ui": "Sets up and restores iPhones, iPads and Macs over USB.",
        "com.apple.appleseed.feedbackassistant": "Sends bug reports and feedback to Apple.",
        "com.apple.testflight": "Installs beta versions of apps for testing.",
        // Browsers
        "com.google.chrome": "Google's web browser. It also installs an updater that runs in the background.",
        "com.microsoft.edgemac": "Microsoft's web browser, built on the same engine as Chrome.",
        "org.mozilla.firefox": "Mozilla's open-source web browser.",
        "company.thebrowser.browser": "Arc, a web browser with a sidebar and spaces.",
        "com.brave.browser": "Brave, a privacy-focused web browser that blocks ads.",
        "com.operasoftware.opera": "Opera web browser.",
        // AI
        "com.openai.chat": "ChatGPT, OpenAI's AI assistant (the older desktop app).",
        "com.openai.codex": "OpenAI's ChatGPT desktop app with Codex, for coding with AI.",
        "com.anthropic.claudefordesktop": "Claude, Anthropic's AI assistant, with Claude Code for programming.",
        "com.google.geminimacos": "Google Gemini, Google's AI assistant.",
        "dev.lovable.build": "Lovable: builds websites and web apps by chatting with AI.",
        // Messaging and meetings
        "com.hnc.discord": "Discord: voice, video and text chat for communities and gaming.",
        "com.tinyspeck.slackmacgap": "Slack: team chat and messaging for work.",
        "ru.keepcoder.telegram": "Telegram: messaging app with chats, groups and channels.",
        "net.whatsapp.whatsapp": "WhatsApp: messaging and calls, linked to your phone.",
        "us.zoom.xos": "Zoom: video meetings and calls. Leaves helper files in several places.",
        "com.microsoft.teams": "Microsoft Teams: chat, meetings and calls for work and school.",
        "com.microsoft.teams2": "Microsoft Teams: chat, meetings and calls for work and school.",
        "app.tuple.app": "Tuple: remote pair programming with screen sharing.",
        "com.skype.skype": "Skype: video calls and chat.",
        "com.teamviewer.teamviewer": "TeamViewer: remote control of other computers and remote support. Installs background services.",
        "com.linear": "Linear: issue tracking and project planning for software teams.",
        "notion.id": "Notion: notes, documents and wikis.",
        // Media
        "com.spotify.client": "Spotify: music and podcast streaming.",
        "org.videolan.vlc": "VLC: plays almost any video or audio file.",
        "com.valvesoftware.steam": "Steam: Valve's game store and launcher. Games you installed live in its library folder.",
        "com.annapurnainteractive.stray": "Stray: an adventure game where you play a cat.",
        "com.amazon.lassen": "Amazon Kindle: reads your Kindle e-books.",
        "com.amazon.kc": "Kindle Create: turns manuscripts into Kindle e-books.",
        "com.amazon.kkbc": "Kindle Kids' Book Creator: makes illustrated children's e-books for Kindle.",
        "com.blurb.bookwright": "BookWright: designs photo books and print books for Blurb.",
        "com.electron.aftershoot": "AfterShoot: AI that culls and edits large batches of photos.",
        "com.blackmagic-design.davinciresolve": "DaVinci Resolve: professional video editing, colour grading and audio. Comes with its own uninstaller.",
        "com.blackmagic-design.blackmagicrawplayer": "Plays Blackmagic RAW camera footage.",
        "com.adobe.reader": "Adobe Acrobat Reader: opens, signs and comments on PDFs.",
        "com.adobe.dngconverter": "Converts camera RAW files to Adobe's DNG format.",
        "com.pdfeditor.pdfeditormac": "PDFgear: free PDF editor and converter.",
        "net.scribus": "Scribus: open-source desktop publishing and page layout.",
        "org.blenderfoundation.blender": "Blender: free 3D modelling, animation and rendering.",
        "com.mcneel.rhinoceros.8": "Rhino 8: precise 3D modelling (CAD) for design and manufacturing.",
        "com.grammarly.projectllama": "Grammarly: checks your writing for grammar and tone in every app.",
        // 3D printing and making
        "com.bambulab.bambu-studio": "Bambu Studio: prepares 3D models for Bambu Lab printers (a slicer).",
        "com.anycubic.anycubicslicer": "Anycubic Slicer Next: prepares 3D models for Anycubic printers.",
        "com.flashforge.orca-flashforge": "Flash Studio (Orca-Flashforge): slicer for Flashforge 3D printers.",
        "nl.ultimaker.cura_ultimaker_cura": "UltiMaker Cura: free slicer that prepares 3D models for printing.",
        "com.makeblock.xtool-studio": "xTool Studio: designs and runs jobs on xTool laser cutters.",
        "cc.arduino.ide2": "Arduino IDE: writes and uploads code to Arduino boards.",
        "org.processing.app": "Processing: a sketchbook for coding visual art and interactive graphics.",
        // Developer
        "com.google.android.studio": "Android Studio: Google's tool for building Android apps. Keeps large SDKs and emulators in your Library.",
        "com.google.android.mtpviewer": "Android File Transfer: copies files to and from Android phones over USB.",
        "com.mschrage.fig": "Fig: terminal autocomplete (discontinued, replaced by Amazon Q).",
        "dev.warp.warp-stable": "Warp: a modern terminal with AI help.",
        "com.googlecode.iterm2": "iTerm2: a powerful replacement for Terminal.",
        "com.microsoft.vscode": "Visual Studio Code: Microsoft's free code editor.",
        "com.blazesql.blaze": "BlazeSQL: asks databases questions in plain language and charts the results.",
        "org.pgadmin.pgadmin4": "pgAdmin 4: manages PostgreSQL databases.",
        "org.redislabs.redisinsight-v2": "RedisInsight: browses and manages Redis databases.",
        "net.galliumdigital.modern-csv": "Modern CSV: fast editor for CSV and spreadsheet files.",
        "com.docker.docker": "Docker Desktop: runs containers. Its disk image can be very large.",
        "com.github.githubclient": "GitHub Desktop: works with Git repositories without the command line.",
        "com.postmanlabs.mac": "Postman: tests web APIs.",
        // Utilities
        "com.knollsoft.rectangle": "Rectangle: snaps windows to halves and corners with shortcuts.",
        "com.manytricks.moom": "Moom: moves and resizes windows with the mouse or keyboard.",
        "org.pqrs.karabiner-elements.settings": "Karabiner-Elements: remaps keys on the keyboard. Installs a driver; use its own uninstaller in its settings.",
        "org.pqrs.karabiner-eventviewer": "Shows which keys Karabiner-Elements sees, for testing key mappings.",
        "net.fostersdownunder.menu-world-time": "Menu World Time: shows clocks for other time zones in the menu bar.",
        "com.leonboettger.neardrop": "QuickDrop: receives files from Android phones over Quick Share.",
        "com.eltima.cmd1.mas": "Commander One: a two-pane file manager.",
        "com.trendmicro.drunzip": "UnzipOne: opens ZIP, RAR, 7z and other archives.",
        "com.iboysoft.ntfs-assistant-website": "iBoysoft NTFS for Mac: writes to Windows (NTFS) drives. Installs a system driver.",
        "com.wdc.branded.sandisksecurity": "SanDisk Security: password-protects SanDisk USB drives. Comes with its own uninstaller.",
        "com.westerndigital.sandisksecurityinstaller": "Removes SanDisk Security.",
        "com.wdc.discovery.mycloud": "WD Discovery: manages Western Digital drives and backups.",
        "com.lc-tech.rescuepro-deluxe": "RescuePRO: recovers deleted photos and files from memory cards.",
        "com.bitdefender.bitdefendervirusscanner": "Bitdefender Virus Scanner: scans the Mac for malware on demand.",
        "com.simplexsolutionsinc.vpnguard": "VPN Unlimited: a paid VPN service by KeepSolid.",
        "com.governikus.ausweisapp2": "AusweisApp: uses the German ID card online.",
        "com.hp.smartmac": "HP Smart: sets up and prints or scans with HP printers.",
        "com.gaomon.gaomontablet": "Driver and settings for Gaomon drawing tablets.",
        "com.viewsonic.vdisplaymanager": "ViewSonic vDisplay Manager: adjusts ViewSonic monitors from the Mac.",
        "com.microsoft.onedrive": "OneDrive: Microsoft's cloud storage, synced with a folder on your Mac.",
        "com.microsoft.powerpoint": "Microsoft PowerPoint: presentations, part of Microsoft 365.",
        "com.microsoft.word": "Microsoft Word: documents, part of Microsoft 365.",
        "com.microsoft.excel": "Microsoft Excel: spreadsheets, part of Microsoft 365.",
        "com.microsoft.outlook": "Microsoft Outlook: email and calendar.",
        "com.microsoft.onenote.mac": "Microsoft OneNote: digital notebooks.",
        "com.getdropbox.dropbox": "Dropbox: cloud storage synced with a folder on your Mac.",
        "com.google.drivefs": "Google Drive: Google's cloud storage, synced to your Mac.",
        "com.1password.1password": "1Password: password manager.",
        "com.objective-see.lulu.app": "LuLu: a free firewall that asks before apps connect to the internet.",
        "com.raycast.macos": "Raycast: a launcher with commands and extensions, replacing Spotlight.",
        "com.runningwithcrayons.alfred": "Alfred: a launcher and productivity tool, replacing Spotlight.",
        "com.surteesstudios.bartender": "Bartender: hides and organises menu bar icons.",
        "org.whispersystems.signal-desktop": "Signal: private, encrypted messaging.",
        "com.figma.desktop": "Figma: interface and graphic design, together with others.",
        "com.canva.canvaeditor": "Canva: easy graphic design.",
        "com.obsproject.obs-studio": "OBS Studio: records and live-streams your screen and camera.",
        "com.parallels.desktop.console": "Parallels Desktop: runs Windows and Linux in virtual machines. Its virtual machines can be very large.",
        "com.vmware.fusion": "VMware Fusion: runs other operating systems in virtual machines.",
        "org.virtualbox.app.virtualbox": "VirtualBox: free virtual machines.",
        "com.utmapp.utm": "UTM: runs virtual machines and other operating systems.",
    ]
}
