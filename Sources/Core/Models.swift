import Foundation

// MARK: - Safety tags

enum SafetyTag: Int, Comparable, CaseIterable {
    case safe = 0
    case review = 1
    case never = 2

    /// The one-word badge on every row and in the filter. Localized.
    var label: String {
        switch self {
        case .safe:
            return String(localized: "Safe",
                          comment: "Safety badge on a row: the item can be removed without loss. One short word; also a filter segment.")
        case .review:
            return String(localized: "Review",
                          comment: "Safety badge on a row: read the note before removing. One short word; also a filter segment and referenced in the confirm sheet.")
        case .never:
            return String(localized: "Protected",
                          comment: "Safety badge on a row: DevSweep never moves this. One short word; also a filter segment.")
        }
    }

    var headline: String {
        switch self {
        case .safe:
            return String(localized: "Safe to delete", comment: "Heading of the explainer shown when the Safe filter is active.")
        case .review:
            return String(localized: "Read before deleting", comment: "Heading of the explainer shown when the Review filter is active.")
        case .never:
            return String(localized: "Protected", comment: "Heading of the explainer shown when the Protected filter is active.")
        }
    }

    var blurb: String {
        switch self {
        case .safe:
            return String(localized: "Leftover files that your tools rebuild automatically. Deleting them costs you nothing but one slower build.",
                          comment: "Explainer under the Safe heading.")
        case .review:
            return String(localized: "These come back too, but slowly — a big download or a long rebuild. Each row says what it costs. Read it before you tick.",
                          comment: "Explainer under the Review heading. 'Tick' means select the checkbox.")
        case .never:
            return String(localized: "Settings, credentials and the tools themselves. DevSweep will not touch these; they are shown so you can see they were considered.",
                          comment: "Explainer under the Protected heading.")
        }
    }

    /// The explainer for a tag in a given mode. Safe and Review mean
    /// different things in Large Files, where nothing rebuilds your files.
    func blurb(for audience: Audience) -> String {
        switch (self, audience) {
        case (.safe, .files):
            return String(localized: "Leftovers such as older installers and unfinished downloads.",
                          comment: "Explainer under the Safe heading in Large Files mode.")
        case (.review, .files):
            return String(localized: "Your own files. Nothing brings them back once the Trash is emptied, so open one before you tick it.",
                          comment: "Explainer under the Review heading in Large Files mode.")
        case (.safe, .everyday):
            return String(localized: "Temporary files apps recreate on their own.",
                          comment: "Explainer under the Safe heading in System Data mode.")
        case (.review, .everyday):
            return String(localized: "Apps rebuild these, but you may have to sign in again or wait for a download.",
                          comment: "Explainer under the Review heading in System Data mode.")
        default:
            return blurb
        }
    }

    static func < (a: SafetyTag, b: SafetyTag) -> Bool { a.rawValue < b.rawValue }
}

// MARK: - Scan items

struct ScanItem: Identifiable, Hashable {
    var id: String { url.path }
    let title: String
    let note: String
    let url: URL
    let tag: SafetyTag
    var bytes: Int64 = 0
    var children: [ScanItem] = []

    var isContainer: Bool { !children.isEmpty }

    /// Total bytes this row represents.
    var totalBytes: Int64 {
        isContainer ? children.reduce(0) { $0 + $1.bytes } : bytes
    }

    /// Rows that a delete would actually act on.
    var deletableLeaves: [ScanItem] {
        guard tag != .never else { return [] }
        if isContainer { return children.filter { SafetyGuard.isDeletable($0.url) } }
        return SafetyGuard.isDeletable(url) ? [self] : []
    }
}

struct ScanGroup: Identifiable {
    var id: String { name }
    /// Stable key: identifies the group in the scan cache and the collapsed set.
    let name: String
    var items: [ScanItem]
    /// A heading to show instead of the translated `name` — a product name
    /// found on disk ("ZotulaAgent"), never translated. Optional so cached
    /// scans written before it existed still load.
    var title: String? = nil
    /// One line under the heading ("24 installers · newest 0.15.2").
    var subtitle: String? = nil

    var totalBytes: Int64 { items.reduce(0) { $0 + $1.totalBytes } }

    /// The same group with other rows, keeping its heading.
    func with(items: [ScanItem]) -> ScanGroup {
        ScanGroup(name: name, items: items, title: title, subtitle: subtitle)
    }
}

extension Array where Element == ScanGroup {
    /// The same groups with every row at one of `paths` removed. Used when rows
    /// stop existing — trashed by us, or deleted behind our back — so the list
    /// reflects reality immediately instead of after a full rescan.
    ///
    /// Mirrors `scanCatalog`'s rule for empties: a row that ends up at zero bytes
    /// disappears unless it is Protected, which is shown regardless of size.
    func removing(paths: Set<String>) -> [ScanGroup] {
        guard !paths.isEmpty else { return self }
        return compactMap { group in
            let items = group.items.compactMap { item -> ScanItem? in
                guard !paths.contains(item.id) else { return nil }
                var item = item
                item.children.removeAll { paths.contains($0.id) }
                if item.totalBytes == 0 && item.tag != .never { return nil }
                return item
            }
            guard !items.isEmpty else { return nil }
            // A product that lost a build: recount it and re-pick its newest,
            // so the last build left is never offered as an "older" one.
            if items.count != group.items.count && group.name.hasPrefix("installer:") {
                return Scanner.refreshProduct(group.with(items: items))
            }
            return group.with(items: items)
        }
    }

    /// The old list with freshly measured rows swapped in. Used while a rescan
    /// streams: rows the new scan has finished replace their old versions in
    /// place, rows it has not reached yet keep their old numbers, and rows it
    /// found for the first time are appended. Group order is preserved, new
    /// groups go at the end — the final result reorders everything anyway.
    func merging(_ fresh: [ScanGroup]) -> [ScanGroup] {
        guard !isEmpty else { return fresh }
        var byID: [String: ScanItem] = [:]
        for item in fresh.flatMap(\.items) { byID[item.id] = item }

        var seenGroups = Set<String>()
        var result: [ScanGroup] = map { group in
            seenGroups.insert(group.name)
            var items = group.items.map { byID[$0.id] ?? $0 }
            let have = Set(items.map(\.id))
            if let newer = fresh.first(where: { $0.name == group.name }) {
                items.append(contentsOf: newer.items.filter { !have.contains($0.id) })
            }
            // The fresh scan's heading wins: its subtitle counts the new rows.
            let heading = fresh.first(where: { $0.name == group.name }) ?? group
            return heading.with(items: items)
        }
        result.append(contentsOf: fresh.filter { !seenGroups.contains($0.name) })
        return result
    }
}

// MARK: - The last scan, remembered

extension SafetyTag: Codable {}
extension ScanItem: Codable {}
extension ScanGroup: Codable {}

/// The last completed scan, written to disk so the next launch (or the next
/// switch of mode) shows results at once and only re-measures in the
/// background. The file lives in the app's own Application Support folder —
/// inside the container on the App Store build — so it needs no folder grant
/// and leaves nothing in the user's home.
///
/// A remembered row is only as good as the directory behind it: rows whose
/// path has vanished since are dropped on load, and the scan that follows
/// replaces everything anyway.
enum ScanCache {
    static let schema = 1

    struct Snapshot: Codable {
        var schema: Int
        let audience: String
        let date: Date
        let groups: [ScanGroup]
    }

    /// `~/Library/Application Support/DevSweep` — the container's, when sandboxed.
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("DevSweep", isDirectory: true)
    }

    static func file(for audience: Audience, in directory: URL) -> URL {
        directory.appendingPathComponent("lastScan-\(audience.rawValue).json")
    }

    static func save(_ groups: [ScanGroup], audience: Audience, date: Date = Date(), in directory: URL = directory) {
        let snapshot = Snapshot(schema: schema, audience: audience.rawValue, date: date, groups: groups)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file(for: audience, in: directory), options: .atomic)
    }

    /// The remembered rows for a mode, minus any whose directory is gone, or
    /// nil when there is nothing usable to show.
    static func load(audience: Audience, in directory: URL = directory) -> (groups: [ScanGroup], date: Date)? {
        guard let data = try? Data(contentsOf: file(for: audience, in: directory)),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.schema == schema, snapshot.audience == audience.rawValue
        else { return nil }

        let fm = FileManager.default
        var gone = Set<String>()
        for item in snapshot.groups.flatMap(\.items) {
            for row in [item] + item.children where !fm.fileExists(atPath: row.url.path) {
                gone.insert(row.id)
            }
        }
        let groups = snapshot.groups.removing(paths: gone)
        return groups.isEmpty ? nil : (groups, snapshot.date)
    }

    static func clear(audience: Audience, in directory: URL = directory) {
        try? FileManager.default.removeItem(at: file(for: audience, in: directory))
    }

    // The storage dashboard's last measurement, so Overview opens with numbers.

    /// Bumped whenever the storage categories change: a measurement filed under
    /// old category keys would show them raw.
    static let storageSchema = 3

    private struct StorageSnapshot: Codable {
        var schema: Int
        let date: Date
        let breakdown: StorageBreakdown
    }

    static func storageFile(in directory: URL) -> URL {
        directory.appendingPathComponent("lastStorage.json")
    }

    static func saveStorage(_ breakdown: StorageBreakdown, in directory: URL = directory) {
        let snapshot = StorageSnapshot(schema: storageSchema, date: Date(), breakdown: breakdown)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: storageFile(in: directory), options: .atomic)
    }

    static func loadStorage(in directory: URL = directory) -> (breakdown: StorageBreakdown, date: Date)? {
        guard let data = try? Data(contentsOf: storageFile(in: directory)),
              let snapshot = try? JSONDecoder().decode(StorageSnapshot.self, from: data),
              snapshot.schema == storageSchema
        else { return nil }
        return (snapshot.breakdown, snapshot.date)
    }
}

/// What a tab found the last time it scanned, for the Overview's cards.
struct CleanupSummary: Equatable {
    /// Everything the tab offers (Safe and Review).
    let bytes: Int64
    /// The part tagged Safe.
    let safe: Int64
    let date: Date

    init(bytes: Int64, safe: Int64, date: Date) {
        self.bytes = bytes; self.safe = safe; self.date = date
    }

    init(groups: [ScanGroup], date: Date) {
        let items = groups.flatMap(\.items).filter { $0.tag != .never }
        bytes = items.reduce(0) { $0 + $1.totalBytes }
        safe = items.filter { $0.tag == .safe }.reduce(0) { $0 + $1.totalBytes }
        self.date = date
    }
}

// MARK: - Status text

enum ScanStatus {
    /// The scan status line. Once only a few directories are left it names
    /// them — a counter frozen at "152 of 153" explains nothing.
    static func measuring(done: Int, total: Int, waiting: [String]) -> String {
        if total - done <= 3, !waiting.isEmpty {
            let names = waiting.formatted(.list(type: .and, width: .narrow))
            return String(localized: "Measuring caches… \(done) of \(total) · still measuring \(names)",
                          comment: "Scan status near the end. %1$lld directories measured of %2$lld; %3$@ is a list of the cache names still being measured.")
        }
        return String(localized: "Measuring caches… \(done) of \(total)",
                      comment: "Scan status. %1$lld directories measured so far, %2$lld in total.")
    }
}

// MARK: - The guard rail

/// Every path that DevSweep is ever asked to delete passes through here first.
/// This is deliberately paranoid and independent of the catalog: even if a rule
/// or the project scanner produced a bad path, nothing outside these bounds moves.
enum SafetyGuard {
    /// The home directory every rule and the safety boundary are measured against.
    /// Always the *real* home (`/Users/name`) — even under the sandbox, where
    /// `homeDirectoryForCurrentUser` returns the empty app container. Access to it
    /// comes from whichever granted folder covers it (which may be an ancestor like
    /// `/Users`), but the base path is always the real home — see `SandboxAccess`.
    static var home: URL {
        SandboxAccess.realHome
    }

    /// The user's real Trash. Never derive this from `homeDirectoryForCurrentUser`:
    /// under the App Sandbox that is the container, which has no .Trash at all.
    static var trash: URL {
        home.appendingPathComponent(".Trash")
    }

    /// Directories that may never be deleted themselves. Their children still can be.
    /// Every container that holds a mix of cache and non-cache belongs here: the
    /// catalog may offer what is inside, never the box itself.
    private static let protectedExact: Set<String> = [
        "",
        // macOS
        "Library",
        "Library/Caches",
        "Library/Developer",
        "Library/Developer/Xcode",
        "Library/Developer/CoreSimulator",
        "Library/Application Support",
        "Library/Logs",
        "Library/Android",
        "Library/Android/sdk",
        "Applications",
        "Documents",
        "Desktop",
        "Downloads",
        "Pictures",
        "Movies",
        "Music",
        // Shared cache roots
        ".cache",
        ".local",
        ".local/share",
        ".config",
        // Toolchain and package-manager roots
        ".android",
        ".gradle",
        ".npm",
        ".m2",
        ".ivy2",
        ".sbt",
        ".coursier",
        ".yarn",
        ".cocoapods",
        ".cargo",
        ".rustup",
        ".pub-cache",
        ".composer",
        ".nuget",
        ".gem",
        ".bundle",
        ".conan2",
        ".bun",
        ".deno",
        "go",
        "go/pkg",
        // Version managers — the box stays, the download caches inside may go
        ".nvm",
        ".pyenv",
        ".rbenv",
        ".rvm",
        ".asdf",
        ".volta",
        ".sdkman",
        ".ghcup",
        ".stack",
        "fvm",
        ".fvm",
        // Conda prefixes
        "miniconda3",
        "anaconda3",
        "miniforge3",
        "mambaforge",
        "opt",
        "opt/miniconda3",
        "opt/anaconda3",
        // Editors
        "Library/Application Support/Code",
        "Library/Application Support/Cursor",
        "Library/Application Support/Windsurf",
        // Containers and infra
        ".docker",
        ".kube",
        ".minikube",
        ".terraform.d",
        ".vagrant.d",
        // Engines and ML
        "Library/Unity",
        ".ollama",
    ]

    /// Nothing at or beneath these ever moves. Credentials, signing material,
    /// editor settings, sandboxed app data — none of it is a cache.
    private static let protectedPrefixes: [String] = [
        // Credentials and keys
        ".ssh",
        ".gnupg",
        ".aws",
        ".azure",
        ".config/gcloud",
        ".password-store",
        ".netrc",
        ".gem/credentials",     // your RubyGems API key, sat in the middle of a cache
        "Library/Keychains",
        "Library/MobileDevice",
        // Editor and IDE settings — losing these loses your setup, not a build
        "Library/Developer/Xcode/UserData",
        "Library/Developer/Xcode/Templates",
        "Library/Application Support/Code/User",
        "Library/Application Support/Cursor/User",
        "Library/Application Support/Windsurf/User",
        "Library/Application Support/JetBrains",
        // Sandboxed app data. Docker's disk image lives here — see the prune tools.
        "Library/Containers",
        "Library/Group Containers",
    ]

    /// Directory names the project scanner is allowed to propose. The scanner will
    /// not offer a directory unless its name is on this list *and* its parent
    /// carries the matching project marker — but this list is the hard ceiling,
    /// checked independently of whatever the catalog thinks.
    static let projectArtifactNames: Set<String> = [
        // Mobile / Apple
        "build", ".dart_tool", "Pods", "DerivedData", ".build", "Carthage",
        // JVM
        ".gradle", "target", "out",
        // Node / web
        "node_modules", "dist", ".next", ".nuxt", ".svelte-kit", ".angular",
        ".turbo", ".parcel-cache", ".vite",
        // Python
        ".venv", "venv", ".tox", ".pytest_cache", ".mypy_cache", ".ruff_cache",
        // .NET
        "bin", "obj",
        // PHP / Go
        "vendor",
        // Rust is "target", shared with Maven above
        // Elixir / OCaml / Haskell / Elm
        "_build", "deps", ".stack-work", "elm-stuff",
        // Native
        "cmake-build-debug", "cmake-build-release",
        // Game engines
        "Library", "Intermediate", "Binaries", "DerivedDataCache",
        // Infra
        ".terraform",
    ]

    static func isDeletable(_ url: URL) -> Bool {
        // The path as given must sit inside home and clear of everything protected.
        guard let rel = homeRelative(url.standardizedFileURL.path), !isProtected(rel) else {
            return false
        }

        // Then the same test on what the path *really* is. A symlink anywhere
        // along it — `~/project/deps` pointing at `~/.ssh`, say — would make
        // `trashItem` move the target, not the link, so the target has to pass
        // the same checks: inside home, and not protected.
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard let resolvedRel = homeRelative(resolved), !isProtected(resolvedRel) else {
            return false
        }

        return true
    }

    /// The path relative to home, or nil when it is not strictly inside home or
    /// carries a traversal component.
    private static func homeRelative(_ path: String) -> String? {
        let homePath = home.path
        guard path.hasPrefix(homePath + "/") else { return nil }
        let rel = String(path.dropFirst(homePath.count + 1))
        guard !rel.isEmpty, !rel.contains("..") else { return nil }
        return rel
    }

    /// Whether a home-relative path is, or sits beneath, a protected location.
    /// Compared case-insensitively: the boot volume is case-insensitive on
    /// nearly every Mac, so `~/library/keychains` *is* `~/Library/Keychains`.
    /// Refusing a same-named folder on a case-sensitive volume is the safe error.
    private static func isProtected(_ rel: String) -> Bool {
        let key = rel.lowercased()
        if protectedExactLowercased.contains(key) { return true }
        for prefix in protectedPrefixesLowercased
        where key == prefix || key.hasPrefix(prefix + "/") {
            return true
        }
        return false
    }

    private static let protectedExactLowercased = Set(protectedExact.map { $0.lowercased() })
    private static let protectedPrefixesLowercased = protectedPrefixes.map { $0.lowercased() }
}

// MARK: - Auto mode

/// The one decision the app makes for the user: someone who downloads a cleaner
/// onto a Mac with no developer tooling should land in System Data without ever
/// learning what the tabs mean.
enum AutoMode {
    /// After a Developer scan: switch when the user has never picked a mode
    /// themselves and the scan came back completely empty — no caches, no
    /// project artifacts, not even a protected row means no developer has ever
    /// worked on this machine. An explicit choice is never overridden.
    static func shouldSwitchToSystemData(groups: [ScanGroup],
                                         audience: Audience,
                                         userPicked: Bool) -> Bool {
        audience == .developer && !userPicked && groups.isEmpty
    }
}

// MARK: - The disk itself

/// What the boot volume looks like right now. `free` is the capacity macOS will
/// actually hand to an app that asks for it — which is not the same as
/// total-minus-used, because it counts purgeable space that the system will
/// evict under pressure. It is the number Finder shows you.
struct DiskSpace {
    let total: Int64
    let free: Int64

    var used: Int64 { max(0, total - free) }

    static func current() -> DiskSpace? {
        // A fresh URL on every read. NSURL caches resource values per object, and
        // that cache is only flushed by the main run loop — these reads happen on
        // background tasks, so a long-lived URL (SafetyGuard.home is a static let)
        // would keep reporting the free space from its very first read.
        let volume = URL(fileURLWithPath: SafetyGuard.home.path)
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]
        guard let values = try? volume.resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity
        else { return nil }

        // `forImportantUsage` is the number Finder shows (it counts purgeable
        // space), but it can lag a deletion by several seconds. The plain
        // statfs-backed capacity updates immediately, so freed space shows up in
        // whichever is larger.
        let important = values.volumeAvailableCapacityForImportantUsage ?? 0
        let available = Int64(values.volumeAvailableCapacity ?? 0)
        return DiskSpace(total: Int64(total), free: max(important, available))
    }
}

// MARK: - Formatting

enum Fmt {
    static let bytes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f
    }()

    static func size(_ n: Int64) -> String {
        n <= 0 ? "—" : bytes.string(fromByteCount: n)
    }
}
