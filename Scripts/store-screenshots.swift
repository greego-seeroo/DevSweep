// Renders DevSweep's App Store screens offscreen, from the real ContentView,
// filled with demo data so no one's real folders end up in a public listing.
// Built and run by Scripts/store-screenshots.sh; needs no Screen Recording
// permission (the window draws itself into a bitmap).
//
//   store-screenshots <output-dir>
//
// Writes <output-dir>/raw-<scene>.png — the window as drawn, 2x.
import SwiftUI
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppStore/screenshots")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

let defaults = UserDefaults.standard
defaults.set(true, forKey: "devsweep.welcomeSeen.v2")
defaults.set(true, forKey: "devsweep.didSizeFirstWindow.v1")
defaults.set("overview", forKey: "audience")
defaults.set(false, forKey: "devsweep.showProtected")

let GB: Int64 = 1_000_000_000
let MB: Int64 = 1_000_000
let home = SafetyGuard.home
func h(_ p: String) -> URL { home.appendingPathComponent(p) }
func ago(_ days: Double) -> String {
    Date().addingTimeInterval(-days * 86_400).formatted(date: .abbreviated, time: .shortened)
}
func place(_ folder: String, _ days: Double) -> String {
    String(localized: "\(folder)  ·  Last opened \(ago(days))")
}
func row(_ title: String, _ note: String, _ path: String, _ tag: SafetyTag, _ bytes: Int64, children: [ScanItem] = []) -> ScanItem {
    ScanItem(title: title, note: note, url: h(path), tag: tag, bytes: children.isEmpty ? bytes : 0, children: children)
}

// MARK: - Demo data

/// Apps really installed here, so their icons are real; sizes as measured.
func demoApps() -> [AppUsage] {
    let fm = FileManager.default
    let wanted = ["Xcode", "Android Studio 2", "Microsoft Teams", "Brave Browser", "Antigravity IDE", "Postman", "VLC", "Safari"]
    let measured = Scanner.storageBreakdown(disk: DiskSpace.current())?.apps ?? []
    return wanted.compactMap { name in measured.first { $0.name == name } }
        .filter { fm.fileExists(atPath: $0.url.path) }
}

func demoBreakdown() -> StorageBreakdown {
    let slices: [(String, Int64)] = [
        ("System", 61_400 * MB), ("Documents", 84_300 * MB), ("Developer", 41_600 * MB), ("macOS", 36_760 * MB),
        ("Applications", 23_900 * MB), ("Movies", 8_400 * MB), ("Trash", 1_900 * MB),
    ]
    let library = [("Developer", 41_600), ("Containers", 12_500), ("Application Support", 9_000),
                   ("Caches", 4_800), ("Group Containers", 1_200), ("Logs", 150)]
        .map { FolderUsage(name: $0.0, url: h("Library/\($0.0)"), bytes: Int64($0.1) * MB) }
    return StorageBreakdown(
        slices: slices.map { StorageSlice(key: $0.0, bytes: $0.1) }.sorted { $0.bytes > $1.bytes },
        used: slices.reduce(0) { $0 + $1.1 }, total: 494_380 * MB, purgeable: 1_200 * MB,
        apps: demoApps(), library: library, unmeasured: [])
}

func demoLargeFiles() -> [ScanGroup] {
    func product(_ name: String, _ files: [(String, Int64, Double)]) -> ScanGroup {
        let arranged = Scanner.arrangeProduct(files.map { (h("Downloads/\($0.0)"), $0.1, place("~/Downloads", $0.2), Date().addingTimeInterval(-$0.2 * 86_400)) })
        return ScanGroup(name: "installer:\(name.lowercased())", items: arranged.items, title: name,
                         subtitle: Scanner.productSubtitle(count: arranged.items.count, newest: arranged.newest))
    }
    return [
        ScanGroup(name: FileKind.partial.rawValue, items: [
            row("Project assets.zip.crdownload",
                String(localized: "A download that never finished. It cannot be opened; download it again if you still want it.  ·  \(place("~/Downloads", 40))"),
                "Downloads/Project assets.zip.crdownload", .safe, 412 * MB),
        ]),
        product("Lumen", [("Lumen-3.2.0.dmg", 486 * MB, 2), ("Lumen-3.1.4.dmg", 481 * MB, 35), ("Lumen-3.0.0.pkg", 474 * MB, 96)]),
        product("Orbit", [("Orbit-2.8.1.pkg", 212 * MB, 5), ("Orbit-2.7.0.pkg", 208 * MB, 61)]),
        ScanGroup(name: FileKind.installers.rawValue, items: [
            row("ubuntu-24.04-desktop-arm64.iso", place("~/Downloads", 120), "Downloads/ubuntu-24.04-desktop-arm64.iso", .review, 3_120 * MB),
        ]),
        ScanGroup(name: FileKind.videos.rawValue, items: [
            row("Team offsite 2026.mov", place("~/Movies", 210), "Movies/Team offsite 2026.mov", .review, 4_210 * MB),
            row("Screen Recording 2026-11-04.mov", place("~/Desktop", 28), "Desktop/Screen Recording 2026-11-04.mov", .review, 1_380 * MB),
        ]),
        ScanGroup(name: FileKind.archives.rawValue, items: [
            row("Photos backup 2025.zip", place("~/Downloads", 300), "Downloads/Photos backup 2025.zip", .review, 2_940 * MB),
        ]),
    ]
}

func demoDeveloper() -> [ScanGroup] {
    let dd = ["MyApp-bxqzlfmwehtgun", "Widgets-ckdyhnqoaruxle", "Playground-fuwqoeatbbcvlk"]
    return [
        ScanGroup(name: "Xcode", items: [
            row(String(localized: "Build output (DerivedData)"), "Everything Xcode built: indexes, intermediates, products. Rebuilt on the next build.",
                "Library/Developer/Xcode/DerivedData", .safe, 0,
                children: zip(dd, [9_800, 5_100, 1_300]).map { row($0.0, "", "Library/Developer/Xcode/DerivedData/\($0.0)", .safe, Int64($0.1) * MB) }),
            row("Device support files", "Debug symbols for every iOS version a device ever ran. Downloaded again when that device is next connected.",
                "Library/Developer/Xcode/iOS DeviceSupport", .review, 7_400 * MB),
        ]),
        ScanGroup(name: "Simulators", items: [
            row("Simulator caches", "Shared caches for the simulators. macOS rebuilds them on the next simulator launch.",
                "Library/Developer/CoreSimulator/Caches", .safe, 2_300 * MB),
        ]),
        ScanGroup(name: "Node & web", items: [
            row("npm cache", "Every package npm ever downloaded. `npm install` fetches what you need again.", ".npm/_cacache", .safe, 3_200 * MB),
        ]),
        ScanGroup(name: "JVM & Gradle", items: [
            row("Gradle caches", "Downloaded dependencies and build caches. The next Gradle build fetches what it needs — one slow build.", ".gradle/caches", .review, 6_100 * MB),
        ]),
        ScanGroup(name: "Project artifacts", items: [
            row("web-app › node_modules", "Installed dependencies. `npm install` restores them.  ·  ~/Projects/web-app", "Projects/web-app/node_modules", .safe, 1_100 * MB),
            row("api › target", "Rust build output. `cargo build` rebuilds it.  ·  ~/Projects/api", "Projects/api/target", .safe, 2_700 * MB),
        ]),
    ]
}

func demoSystemData() -> [ScanGroup] {
    let caches = [("Safari", 1_240), ("Music", 860), ("Maps", 420), ("Xcode", 390), ("Mail", 210)]
        .map { row($0.0, "com.apple.\($0.0.lowercased())", "Library/Caches/com.apple.\($0.0.lowercased())", .review, Int64($0.1) * MB) }
    return [
        ScanGroup(name: "App caches", items: [
            row("App caches", "Files your apps saved so they load faster — one folder per app. Apps rebuild these, but some may sign you out or re-download data afterwards. Tick the big ones you recognise rather than everything.",
                "Library/Caches", .review, 0, children: caches),
        ]),
        ScanGroup(name: "Logs & diagnostics", items: [
            row("App logs", "Diagnostic text files your apps wrote. Only useful when troubleshooting a problem; apps start new ones automatically.",
                "Library/Logs", .safe, 0,
                children: [("DiagnosticReports", 96), ("Safari", 31), ("Xcode", 21)].map {
                    row($0.0, "", "Library/Logs/\($0.0)", .safe, Int64($0.1) * MB)
                }),
        ]),
        ScanGroup(name: "iPhone & iPad backups", items: [
            row("iPhone backup — March 2025", "A full backup Finder made of an iPhone. Delete it only if the device is backed up elsewhere (iCloud) or you no longer need it.",
                "Library/Application Support/MobileSync/Backup/00008110-0012", .review, 12_300 * MB),
        ]),
    ]
}

// MARK: - Drawing

@MainActor func settle(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

@MainActor func snapshot(_ window: NSWindow, _ name: String) {
    guard let frame = window.contentView?.superview else { return }
    frame.layoutSubtreeIfNeeded()
    frame.display()
    guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
    frame.cacheDisplay(in: frame.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("raw-\(name).png"))
    print("  \(name)")
}

@MainActor func run() async {
    let model = ScanModel()
    let controller = NSHostingController(rootView: ContentView().environmentObject(model))
    controller.sceneBridgingOptions = [.toolbars]
    let window = NSWindow(contentViewController: controller)
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
    window.title = "DevSweep"
    window.appearance = NSAppearance(named: .aqua)
    window.setContentSize(NSSize(width: 1240, height: 760))
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)

    func waitIdle() async {
        for _ in 0..<2400 where model.scanning { await settle(0.05) }
        await settle(0.4)
    }
    func stage(_ mode: Audience, _ groups: [ScanGroup]) async {
        model.setAudience(mode)
        await waitIdle()
        model.groups = groups
        model.collapsed = []
        model.lastReport = nil
        model.disk = DiskSpace(total: 494_380 * MB, free: 494_380 * MB - 258_260 * MB)
        model.trashBytes = 1_900 * MB
        model.trashReadable = false
        model.status = ""
    }

    await waitIdle()
    // 1. Overview — the new home screen.
    await stage(.overview, [])
    model.breakdown = demoBreakdown()
    model.breakdownDate = Date().addingTimeInterval(-120)
    model.summaries = [
        .developer: CleanupSummary(bytes: 38_200 * MB, safe: 23_700 * MB, date: Date().addingTimeInterval(-3_600)),
        .everyday: CleanupSummary(bytes: 15_570 * MB, safe: 148 * MB, date: Date().addingTimeInterval(-7_200)),
        .files: CleanupSummary(bytes: 13_400 * MB, safe: 1_841 * MB, date: Date().addingTimeInterval(-900)),
    ]
    await settle(1.5)
    snapshot(window, "01-overview")

    // 2. Large Files — installers by product, old builds ticked.
    let files = demoLargeFiles()
    await stage(.files, files)
    if let lumen = files.first(where: { $0.title == "Lumen" }) { model.selectSafe(in: lumen) }
    await settle(1.2)
    snapshot(window, "02-large-files")

    // 3. Developer.
    await stage(.developer, demoDeveloper())
    model.selectAllSafe()
    await settle(1.2)
    snapshot(window, "03-developer")
    model.clearSelection()

    // 4. System Data.
    await stage(.everyday, demoSystemData())
    await settle(1.2)
    snapshot(window, "04-system-data")

    model.setAudience(.overview)
    exit(0)
}

NSApplication.shared.setActivationPolicy(.accessory)
Task { @MainActor in await run() }
NSApplication.shared.run()
