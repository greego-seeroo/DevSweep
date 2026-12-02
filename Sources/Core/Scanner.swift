import Foundation
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Shell

/// Runs short-lived helper commands (`go env`, `docker system df`, `brew cleanup -n`). Everything
/// here is read-only or explicitly requested by the user; nothing shells out to
/// delete a file — that is `FileManager.trashItem`'s job alone.
enum Shell {
    struct Result {
        let status: Int32
        let output: String
        let timedOut: Bool
    }

    /// A login shell, because the tools we ask about (`go`, `docker`, `brew`) live
    /// wherever the user's PATH says they do. The timeout matters: a Docker CLI with
    /// no daemon behind it will sit there for a long time otherwise.
    @discardableResult
    static func run(_ command: String, timeout: TimeInterval = 20) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-lc", command]

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice

        do { try p.run() } catch { return Result(status: -1, output: "", timedOut: false) }

        // Drain the pipe on another thread. A command that writes more than the pipe
        // buffer would otherwise block forever while we sit in wait().
        let box = Box()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            box.set(String(data: data, encoding: .utf8) ?? "")
            finished.signal()
        }

        var timedOut = false
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            p.terminate()
            _ = finished.wait(timeout: .now() + 3)
        }
        p.waitUntilExit()

        return Result(status: p.terminationStatus, output: box.get(), timedOut: timedOut)
    }

    /// Is this command on the PATH at all?
    static func exists(_ tool: String) -> Bool {
        run("command -v \(tool)", timeout: 5).status == 0
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        func set(_ v: String) { lock.lock(); value = v; lock.unlock() }
        func get() -> String { lock.lock(); defer { lock.unlock() }; return value }
    }
}

// MARK: - Size parsing

enum SizeText {
    /// Pulls human-readable sizes ("1.2GB", "512 MiB", "0B") out of a tool's output.
    /// Used only to *show* what a prune would reclaim — never to decide anything, so
    /// a miss costs a missing number in a menu and nothing else.
    static func sizes(in text: String) -> [Int64] {
        let chars = Array(text)
        var out: [Int64] = []
        var i = 0

        while i < chars.count {
            guard chars[i].isNumber else { i += 1; continue }

            // The number has to start at a boundary, or "sha256" reads as 256.
            if i > 0 {
                let prev = chars[i - 1]
                if prev.isLetter || prev.isNumber || prev == "." { i += 1; continue }
            }

            var end = i
            while end < chars.count, chars[end].isNumber { end += 1 }
            if end + 1 < chars.count, chars[end] == ".", chars[end + 1].isNumber {
                end += 1
                while end < chars.count, chars[end].isNumber { end += 1 }
            }
            let number = Double(String(chars[i ..< end])) ?? 0

            var unitStart = end
            while unitStart < chars.count, chars[unitStart] == " " { unitStart += 1 }
            var unitEnd = unitStart
            while unitEnd < chars.count, chars[unitEnd].isLetter { unitEnd += 1 }

            if let scale = multiplier(String(chars[unitStart ..< unitEnd]).lowercased()) {
                out.append(Int64(number * scale))
            }
            i = max(end, unitEnd)
        }
        return out
    }

    private static func multiplier(_ unit: String) -> Double? {
        switch unit {
        case "b":          return 1
        case "k", "kb":    return 1_000
        case "kib":        return 1_024
        case "m", "mb":    return 1_000_000
        case "mib":        return 1_048_576
        case "g", "gb":    return 1_000_000_000
        case "gib":        return 1_073_741_824
        case "t", "tb":    return 1_000_000_000_000
        case "tib":        return 1_099_511_627_776
        default:           return nil
        }
    }
}

// MARK: - Prune tools

/// Space that cannot be reclaimed by moving a directory to the Trash, because the
/// tool that owns it keeps its data somewhere DevSweep will not touch (Docker's
/// disk image lives in ~/Library/Containers) or spread across places only the tool
/// knows. These run the tool's own cleanup command.
///
/// They free space immediately. Nothing goes to the Trash, and nothing comes back.
/// The UI says so, and asks before each one.
struct PruneTool: Identifiable, Hashable {
    let id: String
    let title: String
    /// What running it actually does, in the confirmation dialog.
    let detail: String
    /// Command that must succeed for this tool to be offered at all.
    let requires: String
    /// Command whose output we read a size out of. Nil means we can't preview.
    let probe: String?
    /// Add every size in the probe output rather than taking the largest.
    let sumsProbeSizes: Bool
    /// The command that reclaims the space.
    let command: String
    /// True when the operation genuinely cannot lose anything you'd want back.
    let harmless: Bool

    var reclaimable: Int64?

    static let all: [PruneTool] = [
        PruneTool(
            id: "simctl",
            title: String(localized: "Delete unavailable simulators",
                          comment: "Prune tool name (Tools menu and confirmation title): runs `xcrun simctl delete unavailable`."),
            detail: String(localized: "Removes simulator devices whose runtime is no longer installed. Those devices cannot boot, so nothing usable is lost.",
                           comment: "Confirmation text for the simulator prune tool."),
            requires: "xcrun --find simctl",
            probe: nil,
            sumsProbeSizes: false,
            command: "xcrun simctl delete unavailable",
            harmless: true
        ),
        PruneTool(
            id: "docker",
            title: String(localized: "Docker: prune unused data",
                          comment: "Prune tool name (Tools menu and confirmation title). 'Docker' is a product name."),
            detail: String(localized: "Runs `docker system prune -f`: removes stopped containers, dangling images, unused networks and the build cache. Running containers, tagged images and named volumes are left alone. Docker keeps its disk image inside ~/Library/Containers, which DevSweep will not touch, so this is the only way to get that space back.",
                           comment: "Confirmation text for the Docker prune tool. Keep the back-ticked command and the path as they are."),
            requires: "docker info",
            probe: "docker system df --format '{{.Reclaimable}}'",
            sumsProbeSizes: true,
            command: "docker system prune -f",
            harmless: false
        ),
        PruneTool(
            id: "brew",
            title: String(localized: "Homebrew: full cleanup",
                          comment: "Prune tool name (Tools menu and confirmation title). 'Homebrew' is a product name."),
            detail: String(localized: "Runs `brew cleanup`: removes outdated downloads and the old versions of formulae you have upgraded. Goes further than trashing the Homebrew cache directory, which only covers the downloads.",
                           comment: "Confirmation text for the Homebrew prune tool. 'Formulae' is Homebrew's word for packages. Keep the back-ticked command."),
            requires: "command -v brew",
            probe: "brew cleanup -n",
            sumsProbeSizes: false,
            command: "brew cleanup",
            harmless: false
        ),
        PruneTool(
            id: "nix",
            title: String(localized: "Nix: collect garbage",
                          comment: "Prune tool name (Tools menu and confirmation title). 'Nix' is a product name."),
            detail: String(localized: "Runs `nix-collect-garbage -d`: deletes store paths no longer reachable from a current generation, and drops old generations of your profiles. You cannot roll back to a deleted generation afterwards.",
                           comment: "Confirmation text for the Nix prune tool. 'Generation' and 'profile' are Nix terms. Keep the back-ticked command."),
            requires: "command -v nix-collect-garbage",
            probe: "nix-collect-garbage --dry-run 2>&1",
            sumsProbeSizes: false,
            command: "nix-collect-garbage -d",
            harmless: false
        ),
    ]
}

// MARK: - Cancellation

/// Set from the main thread to tell an in-flight scan to stop early — the user
/// switched modes and the results would land in the wrong list. The walkers
/// check it cooperatively; a cancelled scan returns fast and publishes nothing.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }

    func cancel() {
        lock.lock(); flag = true; lock.unlock()
    }
}

// MARK: - Scanner

enum Scanner {

    // MARK: - Sizing

    /// Sizes many directories at once, walking each tree in-process with `fts(3)`
    /// — the same machinery `du` itself is built on, so it is just as fast, works
    /// under the sandbox (no subprocess), and unlike the old FileManager walk it
    /// counts what is inside app bundles, which caches full of `.app`s (Electron,
    /// Playwright, simulator runtimes) are made of.
    ///
    /// A single tree with millions of small files (a CocoaPods spec repo, a
    /// simulator) takes a minute on one thread and would hold the whole scan
    /// hostage, so every directory is first split into shards — its larger
    /// subdirectories, plus one shard for its own loose files — and all shards of
    /// all directories share one pool. The straggler then uses every core.
    ///
    /// `onProgress` fires as directories finish (throttled, except for the last
    /// few) with the sizes known so far, the count, and the indexes of the
    /// directories still being measured, so the UI can say what it is waiting on.
    static func sizes(of urls: [URL], cancel: CancelFlag? = nil,
                      onProgress: ((_ known: [String: Int64], _ done: Int, _ total: Int,
                                    _ pending: [Int]) -> Void)? = nil) -> [String: Int64] {
        guard !urls.isEmpty else { return [:] }

        // Directories with the least fan-out go first: flat ones finish in the
        // first moments and rows appear at once, while the huge trees at the
        // end of the queue get every core to themselves.
        var perOwner: [[Shard]] = []
        for (owner, url) in urls.enumerated() {
            var own: [Shard] = []
            split(url, owner: owner, into: &own)
            perOwner.append(own)
        }
        let shards = perOwner.sorted { $0.count < $1.count }.flatMap { $0 }
        let links = LinkedFiles()

        var totals = [Int64](repeating: 0, count: urls.count)
        var remaining = [Int](repeating: 0, count: urls.count)
        for shard in shards { remaining[shard.owner] += 1 }
        var known: [String: Int64] = [:]
        var done = 0
        var lastEmit = DispatchTime.now()
        let lock = NSLock()
        let total = urls.count
        // Progress is delivered outside `lock` so other shards can finish
        // meanwhile — which lets two threads deliver in swapped order. This
        // second lock serialises the callbacks and drops any that an emission
        // with a higher count has already overtaken, so the caller only ever
        // sees progress move forward.
        let deliveryLock = NSLock()
        var delivered = 0

        DispatchQueue.concurrentPerform(iterations: shards.count) { k in
            guard cancel?.isCancelled != true else { return }
            let shard = shards[k]
            let bytes = shard.ownFilesOnly ? ownBlocks(shard.url, links: links) : walkSize(shard.url, cancel: cancel, links: links)

            var emit: ([String: Int64], Int, [Int])?
            lock.lock()
            totals[shard.owner] += bytes
            remaining[shard.owner] -= 1
            if remaining[shard.owner] == 0 {
                known[urls[shard.owner].path] = totals[shard.owner]
                done += 1
                if onProgress != nil, done < total {
                    // Throttle while rows are pouring in; once only a few are
                    // left, report every finish so the UI can name the stragglers.
                    let now = DispatchTime.now()
                    if total - done <= 3 || now.uptimeNanoseconds - lastEmit.uptimeNanoseconds > 250_000_000 {
                        lastEmit = now
                        emit = (known, done, remaining.indices.filter { remaining[$0] > 0 })
                    }
                }
            }
            lock.unlock()
            if let emit, cancel?.isCancelled != true {
                deliveryLock.lock()
                defer { deliveryLock.unlock() }
                if emit.1 > delivered {
                    delivered = emit.1
                    onProgress?(emit.0, emit.1, total, emit.2)
                }
            }
        }

        // A cancelled run hands back only what finished; the caller discards it.
        if cancel?.isCancelled == true { return known }
        var result: [String: Int64] = [:]
        for (i, url) in urls.enumerated() { result[url.path] = totals[i] }
        return result
    }

    /// Single-threaded walk of one directory — the pre-sharding behaviour, kept
    /// for the tests to compare against and for `trashSize`.
    static func sizeUnsharded(_ url: URL, cancel: CancelFlag? = nil) -> Int64 {
        walkSize(url, cancel: cancel)
    }

    /// One unit of walking: a subtree, or just a directory's own loose files.
    /// Files with more than one hard link, already counted in this measurement.
    /// `du` counts each inode once however many names it has; so does DevSweep,
    /// across every shard of every directory in one `sizes` call.
    private final class LinkedFiles: @unchecked Sendable {
        private var seen = Set<[UInt64]>()
        private let lock = NSLock()
        /// True the first time this file is met.
        func first(_ st: stat) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return seen.insert([UInt64(UInt32(bitPattern: st.st_dev)), UInt64(st.st_ino)]).inserted
        }
    }

    private struct Shard {
        let url: URL
        let owner: Int
        let ownFilesOnly: Bool
    }

    /// Breaks a directory into shards: its subdirectories, a few levels down,
    /// until the per-directory budget is spent, plus one shard per level for
    /// the loose files. A repo laid out as `Specs/0/1/...` fans out to dozens
    /// of walks; a flat directory stays one. Subdirectories on another volume
    /// are left out, as `FTS_XDEV` would leave them out.
    private static func split(_ url: URL, owner: Int, into shards: inout [Shard],
                              depth: Int = 0, device: dev_t? = nil, budget: Int = 96) {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            shards.append(Shard(url: url, owner: owner, ownFilesOnly: false))
            return
        }
        let device = device ?? st.st_dev

        // The budget is per directory being measured, so a tree late in the
        // catalog gets the same fan-out as one at the front.
        var subdirs: [URL] = []
        if depth < 3, shards.filter({ $0.owner == owner }).count < budget,
           let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) {
            for name in names {
                let child = url.appendingPathComponent(name)
                var cst = stat()
                guard lstat(child.path, &cst) == 0, (cst.st_mode & S_IFMT) == S_IFDIR,
                      cst.st_dev == device else { continue }
                subdirs.append(child)
            }
        }

        guard subdirs.count >= 2 else {
            shards.append(Shard(url: url, owner: owner, ownFilesOnly: false))
            return
        }
        shards.append(Shard(url: url, owner: owner, ownFilesOnly: true))
        for sub in subdirs {
            split(sub, owner: owner, into: &shards, depth: depth + 1, device: device, budget: budget)
        }
    }

    /// The blocks a directory occupies itself plus those of its loose files —
    /// everything a full walk would count at this level, minus the
    /// subdirectories that are shards of their own. Symlinks are skipped, as
    /// `walkSize` skips them.
    private static func ownBlocks(_ url: URL, links: LinkedFiles) -> Int64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return 0 }
        var total = Int64(st.st_blocks) * 512
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return total }
        for name in names {
            var cst = stat()
            guard lstat(url.appendingPathComponent(name).path, &cst) == 0 else { continue }
            switch cst.st_mode & S_IFMT {
            case S_IFDIR, S_IFLNK: continue
            default:
                if cst.st_nlink > 1 && !links.first(cst) { continue }
                total += Int64(cst.st_blocks) * 512
            }
        }
        return total
    }

    /// On-disk size of a file or directory, measured the way `du -x` does:
    /// allocated blocks, never following symlinks, never crossing volumes.
    private static func walkSize(_ url: URL, cancel: CancelFlag? = nil, links: LinkedFiles = LinkedFiles()) -> Int64 {
        let path = strdup(url.path)
        defer { free(path) }
        var argv: [UnsafeMutablePointer<CChar>?] = [path, nil]

        // FTS_PHYSICAL: don't follow symlinks. FTS_XDEV: stay on one volume, or a
        // symlinked-in mount could balloon a cache's reported size.
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil)
        else { return 0 }
        defer { fts_close(fts) }

        var total: Int64 = 0
        var seen = 0
        while let entry = fts_read(fts) {
            // A single huge tree (node_modules…) can take seconds; poll the flag
            // every so often, not per entry.
            seen += 1
            if seen & 0x3FF == 0, cancel?.isCancelled == true { break }

            switch Int32(entry.pointee.fts_info) {
            // Files, and each directory once (post-order); directories occupy
            // blocks too, which keeps the numbers matching what `du` reported.
            // Unreadable entries just contribute nothing.
            case FTS_F, FTS_DEFAULT, FTS_DP:
                if let st = entry.pointee.fts_statp {
                    // A hard-linked file counts once, under whichever name
                    // is met first.
                    if Int32(entry.pointee.fts_info) != FTS_DP && st.pointee.st_nlink > 1
                        && !links.first(st.pointee) { break }
                    total += Int64(st.pointee.st_blocks) * 512
                }
            default:
                break
            }
        }
        return total
    }

    /// How much is sitting in the Trash. Moving something there does not free a
    /// single byte, so the UI has to be able to say what is still waiting.
    /// The Trash's size, or nil when macOS will not let DevSweep look inside.
    /// Listing ~/.Trash is privacy-protected: without Full Disk Access every
    /// app, sandboxed or not, gets "Operation not permitted" — and a walk that
    /// cannot read would report 0, which reads as "the Trash is empty".
    static func trashSize() -> Int64? {
        let trash = SafetyGuard.trash
        guard FileManager.default.fileExists(atPath: trash.path) else { return 0 }
        guard (try? FileManager.default.contentsOfDirectory(atPath: trash.path)) != nil else { return nil }
        return sizes(of: [trash])[trash.path] ?? 0
    }

    /// The size of the ~/.Trash directory entry itself, which stat may read
    /// even when listing is refused. On APFS it grows with every entry: 64
    /// bytes empty, 96 with only Finder's .DS_Store, more with anything else.
    static func trashDirectorySize() -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: SafetyGuard.trash.path))?[.size] as? Int64
    }

    /// The directory entry looks like an emptied Trash.
    static let emptyTrashDirectorySize: Int64 = 96

    // MARK: - Catalog scan

    /// Scans the catalog for the given audience. `onProgress` (optional) is
    /// called from a background thread as directories finish measuring, with the
    /// groups assembled from everything measured so far plus done/total counts —
    /// the UI can show rows filling in instead of a blank wait.
    /// `onProgress` receives the rows measured so far, the count, and the titles
    /// of the rules still being measured — the ones the scan is waiting on.
    static func scanCatalog(audience: Audience = .developer,
                            cancel: CancelFlag? = nil,
                            onProgress: (([ScanGroup], Int, Int, [String]) -> Void)? = nil) -> [ScanGroup] {
        let fm = FileManager.default
        let rules = Catalog.activeRules(for: audience)

        // A rule that lives inside another rule's directory (~/.cache/pip inside
        // ~/.cache) must not also appear as one of that rule's children, or its
        // bytes would be counted twice and it would be offered from two places.
        let explicit = Set(rules.map { SafetyGuard.home.appendingPathComponent($0.relPath).standardizedFileURL.path })

        struct Pending {
            let rule: Rule
            let url: URL
            /// Immediate children to list as rows, display names resolved up
            /// front — one LaunchServices lookup per child, not per re-assembly.
            let children: [(url: URL, title: String, note: String)]
        }

        var pending: [Pending] = []
        var toMeasure: [URL] = []

        for rule in rules {
            let url = SafetyGuard.home.appendingPathComponent(rule.relPath)
            var children: [URL] = []

            if rule.expand {
                let contents = (try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                children = contents
                    // Directories only. Loose files inside a cache root are not
                    // worth a row of their own, and some of them are not caches at
                    // all — ~/.gem/credentials is your RubyGems API key.
                    .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
                    // A rule that lives inside this one is offered under its own
                    // heading; listing it here too would double-count its bytes.
                    .filter { !explicit.contains($0.standardizedFileURL.path) }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
            }

            if children.isEmpty {
                toMeasure.append(url)
            } else {
                toMeasure.append(contentsOf: children)
            }
            pending.append(Pending(rule: rule, url: url, children: children.map {
                let named = friendlyChild($0)
                return ($0, named.title, named.note)
            }))
        }

        func assemble(_ measured: [String: Int64]) -> [ScanGroup] {
            var byGroup: [String: [ScanItem]] = [:]
            for p in pending {
                let childItems: [ScanItem] = p.children.map { child in
                    ScanItem(
                        title: child.title,          // a folder or app name, never translated
                        note: child.note,
                        url: child.url,
                        tag: p.rule.tag,
                        bytes: measured[child.url.path] ?? 0
                    )
                }
                .filter { $0.bytes > 0 }
                .sorted { $0.bytes > $1.bytes }

                let item = ScanItem(
                    title: String(localized: p.rule.title),
                    note: String(localized: p.rule.note),
                    url: p.url,
                    tag: p.rule.tag,
                    bytes: childItems.isEmpty ? (measured[p.url.path] ?? 0) : 0,
                    children: childItems
                )

                // Empty non-protected entries are just noise.
                if item.totalBytes == 0 && item.tag != .never { continue }
                byGroup[p.rule.group, default: []].append(item)
            }

            return Catalog.groupOrder.compactMap { name in
                guard var items = byGroup[name], !items.isEmpty else { return nil }
                items.sort { lhs, rhs in
                    if lhs.tag != rhs.tag { return lhs.tag < rhs.tag }
                    return lhs.totalBytes > rhs.totalBytes
                }
                return ScanGroup(name: name, items: items)
            }
        }

        guard !toMeasure.isEmpty else { return assemble([:]) }

        // Which rule each measured directory belongs to, so a stalled scan can
        // say "still measuring CocoaPods spec repos" rather than show a frozen
        // counter.
        var ruleTitle: [String] = []
        for p in pending {
            let title = String(localized: p.rule.title)
            if p.children.isEmpty { ruleTitle.append(title) }
            else { ruleTitle.append(contentsOf: p.children.map { _ in title }) }
        }

        // Measure concurrently, handing the caller a fresh assembly every so
        // often. Rows appear as their directories finish instead of after all.
        let measured = sizes(of: toMeasure, cancel: cancel, onProgress: onProgress == nil ? nil : { known, done, total, waiting in
            var titles: [String] = []
            for i in waiting where !titles.contains(ruleTitle[i]) { titles.append(ruleTitle[i]) }
            onProgress?(assemble(known), done, total, titles)
        })
        return assemble(measured)
    }

    /// "com.spotify.client" means nothing to most people. When a cache folder is
    /// named by bundle identifier and that app is installed, show the app's name
    /// and keep the identifier as the row's note. Internal so the test suite can
    /// pin its behaviour — the confirm sheet leads with what this returns.
    static func friendlyChild(_ url: URL) -> (title: String, note: String) {
        let raw = url.lastPathComponent
        #if canImport(AppKit)
        if raw.contains("."), !raw.hasPrefix("."),
           let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: raw) {
            let name = app.deletingPathExtension().lastPathComponent
            if !name.isEmpty, name.lowercased() != raw.lowercased() {
                return (name, raw)
            }
        }
        #endif
        return (raw, "")
    }

    // MARK: - Project artifact scan

    /// Directories the walker will never descend into, whatever the depth budget
    /// says. Without this, pointing the scanner at your home folder would send it
    /// through all of ~/Library.
    private static let neverDescend: Set<String> = [
        "Library", "Applications", "Pictures", "Movies", "Music", ".Trash",
    ]

    /// Walks your repositories looking for regenerable build output. A directory
    /// only counts if its parent carries the matching project marker, so a source
    /// folder that happens to be called `build` — or a Unity project's `Library` —
    /// is judged on evidence, not on its name.
    ///
    /// Called with the granted folders as roots (`$HOME`, normally): skipping
    /// `~/Library` and friends, stopping at depth 7 and at 800 hits keeps the walk
    /// to a few seconds, which is cheaper than asking the user where their code
    /// lives. `excluding` holds the paths they have asked it to skip.
    static func scanProjects(roots: [URL], excluding: Set<String> = [], maxDepth: Int = 7,
                             cancel: CancelFlag? = nil) -> ScanGroup? {
        let fm = FileManager.default
        let byName = Dictionary(grouping: Catalog.projectArtifacts, by: \.name)

        var hits: [(url: URL, artifact: ProjectArtifact)] = []

        func walk(_ dir: URL, depth: Int) {
            guard cancel?.isCancelled != true else { return }
            guard depth <= maxDepth, hits.count < 800 else { return }
            guard let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else { return }

            for entry in entries {
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
                guard !excluding.contains(entry.standardizedFileURL.path) else { continue }

                let name = entry.lastPathComponent

                // The guard's allowlist is checked first and independently of the
                // catalog: a name the guard doesn't know is never even considered.
                if SafetyGuard.projectArtifactNames.contains(name),
                   let candidates = byName[name],
                   let artifact = candidates.first(where: { Catalog.markerPresent($0, in: dir) }) {
                    if SafetyGuard.isDeletable(entry) { hits.append((entry, artifact)) }
                    continue // never descend into what we're offering to delete
                }

                if neverDescend.contains(name) { continue }
                // Skip other dot-directories and anything obviously not a project.
                if name.hasPrefix(".") { continue }
                walk(entry, depth: depth + 1)
            }
        }

        for root in roots { walk(root, depth: 1) }
        guard !hits.isEmpty, cancel?.isCancelled != true else { return nil }

        let measured = sizes(of: hits.map(\.url), cancel: cancel)
        let items = hits.map { hit -> ScanItem in
            let parent = hit.url.deletingLastPathComponent()
            let where_ = parent.path.replacingOccurrences(of: SafetyGuard.home.path, with: "~")
            // Two folder names joined by a separator — nothing to translate.
            let title = "\(parent.lastPathComponent) › \(hit.url.lastPathComponent)"
            return ScanItem(
                title: title,
                note: String(localized: "\(String(localized: hit.artifact.note))  ·  \(where_)",
                             comment: "Row subtitle for a project artifact. %1$@ is the explanation of what the folder is, %2$@ is the project's path. Keep the separator."),
                url: hit.url,
                tag: hit.artifact.tag,
                bytes: measured[hit.url.path] ?? 0
            )
        }
        .filter { $0.bytes > 0 }
        .sorted { lhs, rhs in
            if lhs.tag != rhs.tag { return lhs.tag < rhs.tag }
            return lhs.bytes > rhs.bytes
        }

        guard !items.isEmpty else { return nil }
        return ScanGroup(name: "Project artifacts", items: items)
    }

    // MARK: - Deletion

    struct DeleteReport {
        var freed: Int64 = 0
        var moved: Int = 0
        /// Where each item was, and where it landed in the Trash — enough to
        /// drop exactly those rows without a rescan, and to put them all back.
        var moves: [(original: URL, trashed: URL)] = []
        var failures: [(url: URL, reason: String)] = []
        /// Bytes of each moved item, by original path — so a partial Put Back
        /// knows how much actually left the Trash.
        var bytes: [String: Int64] = [:]

        /// The original locations of everything that went to the Trash.
        var movedURLs: [URL] { moves.map(\.original) }
    }

    /// Moves items to the Trash. Nothing here calls `removeItem`.
    static func trash(_ items: [ScanItem]) -> DeleteReport {
        var report = DeleteReport()
        let fm = FileManager.default

        for item in items {
            // Re-check at the moment of deletion, not just at selection time.
            guard SafetyGuard.isDeletable(item.url) else {
                report.failures.append((item.url, String(localized: "blocked by safety guard",
                                                         comment: "Reason an item was not moved: the independent safety check refused the path.")))
                continue
            }
            guard fm.fileExists(atPath: item.url.path) else { continue }

            do {
                var landed: NSURL?
                try fm.trashItem(at: item.url, resultingItemURL: &landed)
                report.freed += item.bytes
                report.moved += 1
                // If the system won't say where it landed (it always does), the
                // row is still removed; only Put Back skips that item.
                report.moves.append((item.url, (landed as URL?) ?? item.url))
                report.bytes[item.url.path] = item.bytes
            } catch {
                report.failures.append((item.url, error.localizedDescription))
            }
        }
        return report
    }

    /// Puts everything a report sent to the Trash back where it came from — the
    /// one undo DevSweep offers. Each destination is re-checked: it must be
    /// inside $HOME and must not exist again (a cache the tool already rebuilt
    /// is never overwritten). Anything that can't go back is skipped, not forced.
    static func restore(_ report: DeleteReport) -> (restored: Int, skipped: Int, restoredBytes: Int64) {
        let fm = FileManager.default
        var restored = 0
        var skipped = 0
        var restoredBytes: Int64 = 0

        for move in report.moves {
            let dest = move.original.standardizedFileURL
            guard dest.path.hasPrefix(SafetyGuard.home.path + "/"),
                  fm.fileExists(atPath: move.trashed.path),
                  !fm.fileExists(atPath: dest.path)
            else { skipped += 1; continue }

            do {
                try fm.moveItem(at: move.trashed, to: dest)
                restored += 1
                restoredBytes += report.bytes[move.original.path] ?? 0
            } catch {
                skipped += 1
            }
        }
        return (restored, skipped, restoredBytes)
    }

    // MARK: - Prune tools

    /// Which prune tools are installed here, and how much each says it could free.
    /// Probes run in parallel and are all bounded: `docker info` with no daemon
    /// running must not hold up a scan.
    static func availablePruneTools() -> [PruneTool] {
        let tools = PruneTool.all
        var out = [PruneTool?](repeating: nil, count: tools.count)
        let lock = NSLock()

        DispatchQueue.concurrentPerform(iterations: tools.count) { i in
            var tool = tools[i]
            guard Shell.run(tool.requires, timeout: 10).status == 0 else { return }

            if let probe = tool.probe {
                let result = Shell.run(probe, timeout: 20)
                if result.status == 0, !result.timedOut {
                    let sizes = SizeText.sizes(in: result.output)
                    if !sizes.isEmpty {
                        tool.reclaimable = tool.sumsProbeSizes ? sizes.reduce(0, +) : (sizes.max() ?? 0)
                    }
                }
            }

            lock.lock()
            out[i] = tool
            lock.unlock()
        }

        return out.compactMap { $0 }
    }

    /// Runs a tool's own cleanup command. This does **not** go through the Trash —
    /// the UI confirms that with the user first.
    static func runPrune(_ tool: PruneTool) -> String {
        let result = Shell.run(tool.command, timeout: 300)
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)

        if result.timedOut {
            return text.isEmpty
                ? String(localized: "\(tool.title) timed out.",
                         comment: "Result alert after a prune tool ran too long. %@ is the tool name.")
                : String(localized: "Timed out.\n\n\(text)",
                         comment: "Result alert after a prune tool ran too long. %@ is the tool's own output, shown as is.")
        }
        if result.status != 0 {
            return text.isEmpty
                ? String(localized: "\(tool.title) failed (exit \(result.status)).",
                         comment: "Result alert when a prune tool failed. %1$@ is the tool name, %2$d its exit code.")
                : text
        }
        return text.isEmpty ? String(localized: "Nothing to clean up.", comment: "Result alert when a prune tool found nothing to remove.") : text
    }
}

// MARK: - Large files

/// What a big loose file is, by extension. The raw value is the stable English
/// group key (see `Catalog.groupDisplayName`). `partial` and `olderVersions`
/// are not extensions but verdicts — they take precedence over the kind.
enum FileKind: String, CaseIterable {
    case partial = "Unfinished downloads"
    case olderVersions = "Older versions"
    case installers = "Installers & disk images"
    case archives = "Archives"
    case videos = "Videos"
    case audio = "Audio"
    case photos = "Photos & images"
    case documents = "Documents"
    case machines = "Virtual machines"
    case models = "AI models"
    case other = "Other large files"

    /// Browsers' half-finished downloads. Safari's `.download` is a folder.
    static let partialExtensions: Set<String> = ["crdownload", "part", "partial", "download", "opdownload"]

    static func of(_ url: URL) -> FileKind {
        switch url.pathExtension.lowercased() {
        case let e where partialExtensions.contains(e): return .partial
        case "pkg", "mpkg", "dmg", "iso", "xip", "ipa", "apk", "aab", "msi", "exe": return .installers
        case "zip", "gz", "tgz", "xz", "bz2", "7z", "rar", "tar", "zst", "lz4": return .archives
        case "mov", "mp4", "m4v", "mkv", "avi", "webm", "mts", "wmv": return .videos
        case "wav", "aif", "aiff", "flac", "mp3", "m4a", "caf": return .audio
        case "psd", "psb", "tif", "tiff", "raw", "cr2", "cr3", "nef", "arw", "dng", "heic", "jpg", "jpeg", "png", "sketch", "fig": return .photos
        case "pdf", "key", "pages", "numbers", "ppt", "pptx", "doc", "docx", "xls", "xlsx", "csv": return .documents
        case "vmdk", "vdi", "qcow2", "vhd", "vhdx", "hdd", "img", "ova", "utm": return .machines
        case "gguf", "safetensors", "onnx", "ckpt", "pt", "pth", "mlmodel", "tflite", "h5": return .models
        default: return .other
        }
    }
}

extension Scanner {
    /// The same cut-off macOS uses for its own Large Files list, roughly.
    static let largeFileThreshold: Int64 = 50_000_000
    /// Installers are leftovers wherever they sit, and archives in Downloads or
    /// on the Desktop usually are too, so those count from a much lower size.
    static let leftoverThreshold: Int64 = 5_000_000

    /// Folders a large-file walk never enters: build output and dependency
    /// trees are the Developer mode's business, and their files are not the
    /// user's own.
    private static let largeFileSkips: Set<String> = [
        "node_modules", "Pods", "DerivedData", ".build", "Carthage",
        // SDK download caches (Flutter's bin/cache and the like).
        "cache", "Cache", "caches", "Caches",
    ]

    /// Whether the walk stays out of a folder. Bare git repositories
    /// (`cache.git`) are pack files nobody should delete by hand.
    static func skipsLargeFileFolder(_ name: String) -> Bool {
        largeFileSkips.contains(name) || name.hasSuffix(".git")
    }

    /// A file name split around its version number: `ZotulaAgent-0.15.2-dev.pkg`
    /// gives stem `zotulaagent-#-dev.pkg` and version 0.15.2. The version is the
    /// last run of dot-separated numbers with at least one dot, so plain
    /// counters (`IMG_1234`) do not count; neither does the time of day in a
    /// dated name ("Screen Recording 2026-12-02 at 17.52.01"). With
    /// `allowSingle` (installers), a lone trailing number after a separator
    /// also counts: `Xcode_16.xip` is version 16. Nil when there is none.
    private static let versionPattern = try! NSRegularExpression(
        pattern: #"(?<![0-9.])v?(\d+(?:\.\d+)+)(?![0-9])"#)
    private static let singleVersionPattern = try! NSRegularExpression(
        pattern: #"[-_ ]v?(\d+)$"#)
    private static let datePattern = try! NSRegularExpression(pattern: #"\d{4}-\d{2}-\d{2}"#)
    private static let prereleasePattern = try! NSRegularExpression(
        pattern: #"^[-_ .]?(alpha|beta|rc|preview|pre)(?![a-z])"#, options: [.caseInsensitive])

    static func versionKey(_ name: String, allowSingle: Bool = false) -> (stem: String, version: FileVersion)? {
        let ns = name as NSString
        let whole = NSRange(location: 0, length: ns.length)
        var match = versionPattern.matches(in: name, range: whole).last
        if let m = match {
            let parts = ns.substring(with: m.range(at: 1)).split(separator: ".").compactMap { Int($0) }
            // h.mm.ss beside a yyyy-mm-dd date is a timestamp, not a version.
            if parts.count == 3, parts[0] <= 23, parts[1] <= 59, parts[2] <= 59,
               datePattern.firstMatch(in: name, range: whole) != nil {
                match = nil
            }
        }
        if match == nil && allowSingle {
            let base = (name as NSString).deletingPathExtension
            let baseNS = base as NSString
            match = singleVersionPattern.firstMatch(in: base, range: NSRange(location: 0, length: baseNS.length))
            // The range indexes the base name, which is a prefix of the name.
        }
        guard let m = match else { return nil }
        let label = ns.substring(with: m.range(at: 1))
        let numbers = label.split(separator: ".").compactMap { Int($0) }
        guard !numbers.isEmpty else { return nil }
        let after = ns.substring(from: m.range.location + m.range.length)
        let pre = prereleasePattern.firstMatch(in: after, range: NSRange(location: 0, length: (after as NSString).length)) != nil
        let stem = ns.replacingCharacters(in: m.range, with: "#").lowercased()
        return (stem, FileVersion(numbers: numbers, prerelease: pre, label: label))
    }

    /// For files that are the same thing in several versions side by side,
    /// the paths of every version but the newest, each mapped to the newest
    /// one's file name.
    static func olderVersions(of urls: [URL]) -> [String: String] {
        var families: [String: [(url: URL, version: FileVersion)]] = [:]
        for url in urls {
            guard let key = versionKey(url.lastPathComponent) else { continue }
            // App-1.2.dmg and App-1.3.pkg are the same product in two wrappers.
            var stem = key.stem
            if FileKind.of(url) == .installers {
                stem = (stem as NSString).deletingPathExtension + ".<installer>"
            }
            let family = url.deletingLastPathComponent().path + "/" + stem
            families[family, default: []].append((url, key.version))
        }
        var older: [String: String] = [:]
        for members in families.values where members.count > 1 {
            let sorted = members.sorted { $0.version < $1.version }
            let newest = sorted.last!
            for member in sorted.dropLast() where member.version < newest.version {
                older[member.url.path] = newest.url.lastPathComponent
            }
        }
        return older
    }

    /// The product an installer belongs to, from its file name: the text before
    /// the first version number, with separators trimmed and a Finder copy
    /// suffix (" (1)") dropped. `ZotulaAgent-0.15.2-dev.pkg` → `ZotulaAgent`,
    /// `node-v20.1.0-darwin-arm64.pkg` → `node`, `Docker (1).dmg` → `Docker`,
    /// `Xcode_16.xip` → `Xcode`. A name with nothing before its version keeps
    /// its whole base name.
    static func productName(_ fileName: String) -> String {
        var base = (fileName as NSString).deletingPathExtension
        base = base.replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
        let ns = base as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let m = versionPattern.firstMatch(in: base, range: whole)
            ?? singleVersionPattern.firstMatch(in: base, range: whole)
        if let m {
            let before = ns.substring(to: m.range.location)
                .trimmingCharacters(in: CharacterSet(charactersIn: " -_.").union(.whitespaces))
            if !before.isEmpty { return before }
        }
        return base.trimmingCharacters(in: .whitespaces)
    }

    /// Names too generic to say which product they are: two `Setup.dmg` from
    /// different vendors must not become one product.
    private static let genericProducts: Set<String> = [
        "install", "installer", "setup", "update", "updater", "download", "app", "app-release", "app-debug",
    ]

    /// The family an installer belongs to. A versioned, specific name is one
    /// product wherever it sits (every ZotulaAgent build in every folder);
    /// unversioned and generic names only group with copies in the same folder.
    static func productFamily(_ url: URL) -> String {
        let name = url.lastPathComponent
        let product = productName(name).lowercased()
        if versionKey(name, allowSingle: true) != nil && !genericProducts.contains(product) {
            return product
        }
        return url.deletingLastPathComponent().path.lowercased() + "/" + product
    }

    // MARK: Product rows — shared by the scan and by in-place edits of the list

    /// "24 installers · newest 0.15.2".
    static func productSubtitle(count: Int, newest: String) -> String {
        String(localized: "\(count) installers  ·  newest \(newest)",
               comment: "Line under a product heading in Large Files mode. %1$lld is how many installer files (.pkg/.dmg) of the product were found, %2$@ the newest version number or file name. Keep the separator.")
    }

    enum ProductRole { case newest, older, unknown }

    static func productNote(_ role: ProductRole, newest: String, place: String) -> String {
        switch role {
        case .newest:
            return String(localized: "Newest version — not selected unless you tick it.  ·  \(place)",
                          comment: "Row subtitle for the newest installer of a product in Large Files mode. %@ is the folder and last-opened text. Keep the separator.")
        case .older:
            return String(localized: "Older than \(newest).  ·  \(place)",
                          comment: "Row subtitle for an older installer of a product. %1$@ is the newest version number (or file name), %2$@ the folder and last-opened text. Keep the separator.")
        case .unknown:
            return String(localized: "Version unknown — not selected unless you tick it.  ·  \(place)",
                          comment: "Row subtitle for an installer of a product whose file name carries no version number. %@ is the folder and last-opened text. Keep the separator.")
        }
    }

    /// Orders a product's files newest first and tags them: the newest
    /// version (every wrapper of it) and any file without a version are
    /// Review; older builds are Safe. `place` gives each file's folder text;
    /// `date` breaks ties when no file has a version.
    static func arrangeProduct(_ files: [(url: URL, bytes: Int64, place: String, date: Date?)]) -> (items: [ScanItem], newest: String) {
        let versioned = files.map { (file: $0, version: versionKey($0.url.lastPathComponent, allowSingle: true)?.version) }
        let top = versioned.compactMap(\.version).max()
        let latest = files.max { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        func role(_ m: (file: (url: URL, bytes: Int64, place: String, date: Date?), version: FileVersion?)) -> ProductRole {
            guard let top else { return m.file.url == latest?.url ? .newest : .older }
            guard let v = m.version else { return .unknown }
            return v == top ? .newest : .older
        }
        let newestLabel = top?.label
            ?? latest?.url.lastPathComponent ?? ""
        let ordered = versioned.sorted { a, b in
            switch (a.version, b.version) {
            case let (x?, y?) where x != y: return y < x
            case (_?, nil): return true
            case (nil, _?): return false
            default: return (a.file.date ?? .distantPast) > (b.file.date ?? .distantPast)
            }
        }
        let items = ordered.map { m -> ScanItem in
            let r = role(m)
            return ScanItem(
                title: m.file.url.lastPathComponent,   // a file name, never translated
                note: productNote(r, newest: newestLabel, place: m.file.place),
                url: m.file.url,
                // An old build beside a newer one is a leftover; the newest,
                // and anything whose version is unknown, may be the one you need.
                tag: r == .older ? .safe : .review,
                bytes: m.file.bytes
            )
        }
        return (items, newestLabel)
    }

    /// A product heading after some of its rows went away (trashed, or gone
    /// from disk): recount, re-pick the newest among what is left, retag.
    /// The rows' folder text is kept from their notes.
    static func refreshProduct(_ group: ScanGroup) -> ScanGroup {
        guard group.name.hasPrefix("installer:"), !group.items.isEmpty else { return group }
        let separator = "  ·  "
        let files = group.items.map { item -> (url: URL, bytes: Int64, place: String, date: Date?) in
            let place = item.note.range(of: separator).map { String(item.note[$0.upperBound...]) } ?? item.note
            // Without dates, an unversioned family keeps the newest it had.
            return (item.url, item.bytes, place, item.tag == .review ? .distantFuture : nil)
        }
        let arranged = arrangeProduct(files)
        return ScanGroup(name: group.name, items: arranged.items, title: group.title,
                         subtitle: productSubtitle(count: arranged.items.count, newest: arranged.newest))
    }

    /// Walks the granted roots for files worth a look, in parallel by top-level
    /// entry:
    ///  - any file of at least `minBytes` (50 MB);
    ///  - installers and disk images from 5 MB, wherever they are;
    ///  - archives from 5 MB in Downloads and on the Desktop;
    ///  - unfinished browser downloads of any size.
    /// Skips hidden files and folders (tool territory, scanned by the other
    /// modes), `~/Library` (System Data mode) wherever the walk meets it, the
    /// Trash, dependency trees and the inside of packages (an .app is one
    /// thing, not files).
    ///
    /// Installers are grouped by product, one heading each; other files that
    /// sit beside a newer version of themselves go in "Older versions". At most
    /// `limit` rows, biggest first — but a product is never cut in half.
    static func scanLargeFiles(roots: [URL], minBytes: Int64 = largeFileThreshold,
                               leftoverBytes: Int64 = leftoverThreshold, limit: Int = 600,
                               cancel: CancelFlag? = nil) -> [ScanGroup] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey,
            .contentAccessDateKey, .contentModificationDateKey, .creationDateKey,
        ]
        let keySet = Set(keys)
        let home = SafetyGuard.home.standardizedFileURL.path
        let library = home + "/Library"
        let looseFolders = [home + "/Downloads/", home + "/Desktop/"]
        func inLibrary(_ url: URL) -> Bool {
            let p = url.standardizedFileURL.path
            return p == library || p.hasPrefix(library + "/")
        }

        // Units of parallel work: every top-level entry of every root.
        var units: [URL] = []
        for root in roots {
            let entries = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: keys,
                                                       options: [.skipsHiddenFiles])) ?? []
            for entry in entries where !inLibrary(entry) {
                units.append(entry)
            }
        }

        struct Hit { let url: URL; let bytes: Int64; let used: Date?; let created: Date?; let kind: FileKind }
        var hits: [Hit] = []
        let lock = NSLock()

        func consider(_ url: URL, _ v: URLResourceValues) -> Hit? {
            guard v.isSymbolicLink != true else { return nil }
            let kind = FileKind.of(url)
            let used = v.contentAccessDate ?? v.contentModificationDate
            let created = v.creationDate ?? v.contentModificationDate
            if kind == .partial {
                // Safari's .download is a folder; measure what is inside.
                let bytes = v.isDirectory == true
                    ? sizeUnsharded(url, cancel: cancel)
                    : Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0)
                return bytes > 0 ? Hit(url: url, bytes: bytes, used: used, created: created, kind: kind) : nil
            }
            guard v.isRegularFile == true else { return nil }
            let bytes = Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0)
            let path = url.standardizedFileURL.path
            let floor: Int64
            switch kind {
            case .installers: floor = leftoverBytes
            case .archives where looseFolders.contains(where: path.hasPrefix): floor = leftoverBytes
            default: floor = minBytes
            }
            guard bytes >= floor else { return nil }
            return Hit(url: url, bytes: bytes, used: used, created: created, kind: kind)
        }

        DispatchQueue.concurrentPerform(iterations: units.count) { i in
            guard cancel?.isCancelled != true else { return }
            let unit = units[i]
            var found: [Hit] = []
            guard let v = try? unit.resourceValues(forKeys: keySet) else { return }
            if v.isDirectory == true && FileKind.of(unit) != .partial {
                if v.isPackage == true || v.isSymbolicLink == true
                    || skipsLargeFileFolder(unit.lastPathComponent) { return }
                guard let walker = fm.enumerator(at: unit, includingPropertiesForKeys: keys,
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                 errorHandler: { _, _ in true }) else { return }
                var n = 0
                for case let url as URL in walker {
                    n += 1
                    if n % 2000 == 0, cancel?.isCancelled == true { return }
                    guard let values = try? url.resourceValues(forKeys: keySet) else { continue }
                    if values.isDirectory == true, FileKind.of(url) != .partial {
                        // A granted root above home (or a link-free path back
                        // into it) must not walk System Data's ~/Library.
                        if skipsLargeFileFolder(url.lastPathComponent) || inLibrary(url) { walker.skipDescendants() }
                        continue
                    }
                    if let hit = consider(url, values) { found.append(hit) }
                }
            } else if let hit = consider(unit, v) {
                found.append(hit)
            }
            guard !found.isEmpty else { return }
            lock.lock(); hits.append(contentsOf: found); lock.unlock()
        }
        guard cancel?.isCancelled != true else { return [] }

        let all = hits
            .filter { SafetyGuard.isDeletable($0.url) }
            .sorted { $0.bytes > $1.bytes }

        // Installers grouped by product. Families are built from everything
        // found, before the row limit, so a cut never leaves an older build
        // looking like the newest.
        var families: [String: [Hit]] = [:]
        for hit in all where hit.kind == .installers {
            families[productFamily(hit.url), default: []].append(hit)
        }
        families = families.filter { $0.value.count > 1 }
        var familyOf: [String: String] = [:]
        for (key, members) in families { for m in members { familyOf[m.url.path] = key } }

        // The row limit, biggest first, taking a product whole or not at all.
        var keptPaths = Set<String>()
        var kept: [Hit] = []
        for hit in all where !keptPaths.contains(hit.url.path) {
            if kept.count >= limit { break }
            let batch = familyOf[hit.url.path].map { families[$0] ?? [hit] } ?? [hit]
            for m in batch where keptPaths.insert(m.url.path).inserted { kept.append(m) }
        }
        let inFamily = Set(kept.map(\.url.path).filter { familyOf[$0] != nil })

        // Other files beside a newer version of themselves.
        let older = olderVersions(of: kept.filter { $0.kind != .partial && $0.kind != .installers }.map(\.url))

        func place(_ hit: Hit) -> String {
            let folder = hit.url.deletingLastPathComponent().path
                .replacingOccurrences(of: SafetyGuard.home.path, with: "~")
            guard let used = hit.used else { return folder }
            let when = used.formatted(date: .abbreviated, time: .shortened)
            return String(localized: "\(folder)  ·  Last opened \(when)",
                          comment: "Row subtitle in Large Files mode. %1$@ is the folder the file is in, %2$@ the date it was last opened. Keep the separator.")
        }

        var productGroups: [ScanGroup] = []
        for (key, members) in families where members.contains(where: { keptPaths.contains($0.url.path) }) {
            // The newest unversioned copy is the most recent download, not the
            // one opened last.
            let arranged = arrangeProduct(members.map { ($0.url, $0.bytes, place($0), $0.created) })
            productGroups.append(ScanGroup(
                name: "installer:\(key)",
                items: arranged.items,
                title: productName(members[0].url.lastPathComponent),   // a product name, never translated
                subtitle: productSubtitle(count: arranged.items.count, newest: arranged.newest)
            ))
        }
        productGroups.sort { $0.totalBytes > $1.totalBytes }

        var byKind: [FileKind: [ScanItem]] = [:]
        for hit in kept where !inFamily.contains(hit.url.path) {
            var kind = hit.kind
            var tag = SafetyTag.review       // your own file: nothing rebuilds it
            var note = place(hit)
            if kind == .partial {
                tag = .safe
                note = String(localized: "A download that never finished. It cannot be opened; download it again if you still want it.  ·  \(note)",
                              comment: "Row subtitle for an unfinished browser download (.crdownload, .part…). %@ is the folder and last-opened text. Keep the separator.")
            } else if let newest = older[hit.url.path] {
                kind = .olderVersions
                note = String(localized: "A newer version, \(newest), is in the same folder.  ·  \(note)",
                              comment: "Row subtitle for an older copy of a file. %1$@ is the newer file's name, %2$@ the folder and last-opened text. Keep the separator.")
            }

            byKind[kind, default: []].append(ScanItem(
                title: hit.url.lastPathComponent,   // a file name, never translated
                note: note,
                url: hit.url,
                tag: tag,
                bytes: hit.bytes
            ))
        }
        func kindGroup(_ kind: FileKind) -> ScanGroup? {
            guard let items = byKind[kind], !items.isEmpty else { return nil }
            return ScanGroup(name: kind.rawValue, items: items)
        }
        // Unfinished downloads first (pure junk), then one heading per product,
        // then everything else by kind.
        return [kindGroup(.partial)].compactMap { $0 }
            + productGroups
            + FileKind.allCases.filter { $0 != .partial }.compactMap(kindGroup)
    }
}

/// A version number read from a file name. Compares the way people read
/// versions: 1.10 after 1.9, 1.2 the same as 1.2.0, a beta before its release.
struct FileVersion: Comparable, Hashable {
    let numbers: [Int]
    let prerelease: Bool
    /// As written in the name ("24.04"), for display.
    let label: String

    /// Trailing zeros carry no meaning: 1.2 == 1.2.0.
    private var significant: [Int] {
        var n = numbers
        while n.count > 1 && n.last == 0 { n.removeLast() }
        return n
    }

    static func == (a: FileVersion, b: FileVersion) -> Bool {
        a.significant == b.significant && a.prerelease == b.prerelease
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(significant)
        hasher.combine(prerelease)
    }

    static func < (a: FileVersion, b: FileVersion) -> Bool {
        let x = a.significant, y = b.significant
        if x != y { return x.lexicographicallyPrecedes(y) }
        return a.prerelease && !b.prerelease
    }
}

// MARK: - Storage breakdown

/// One slice of the disk: a stable key and what it holds.
struct StorageSlice: Identifiable, Hashable, Codable {
    var id: String { key }
    let key: String
    let bytes: Int64

    /// Slice keys — the categories macOS Settings ▸ General ▸ Storage uses, in
    /// its order when sizes tie.
    static let keys = ["macOS", "System", "Applications", "Documents", "Developer", "iCloud Drive",
                       "Photos", "Music", "Movies", "Mail", "Messages", "iOS Files", "Trash", "Other Users"]

    var title: String {
        switch key {
        case "macOS": return String(localized: "macOS", comment: "Storage slice: the operating system itself — system volume, boot files, recovery, pending updates. Product name.")
        case "System": return String(localized: "System Data", comment: "Storage slice: what the disk reports used outside the measured folders — system caches and logs, other users, local Time Machine snapshots, files apps keep private. Use the exact term macOS Storage settings uses for 'System Data'.")
        case "Applications": return String(localized: "Applications", comment: "Storage breakdown slice: apps in /Applications and ~/Applications.")
        case "Documents": return String(localized: "Documents", comment: "Storage slice, as in macOS Storage settings: your own files anywhere in the home folder — Documents, Desktop, Downloads, projects and hidden tool folders.")
        case "Developer": return String(localized: "Developer", comment: "Storage slice, as in macOS Storage settings: Xcode's data — simulators, device support files, archives, DerivedData.")
        case "iCloud Drive": return String(localized: "iCloud Drive", comment: "Storage slice: iCloud Drive files kept on this Mac. Product name, use Apple's term.")
        case "Photos": return String(localized: "Photos", comment: "Storage slice: the Pictures folder and the Photos library. Use the term macOS Storage settings uses.")
        case "Music": return String(localized: "Music", comment: "Storage breakdown slice: the Music folder.")
        case "Movies": return String(localized: "Movies & TV", comment: "Storage slice: the Movies folder, including the TV app's library.")
        case "Mail": return String(localized: "Mail", comment: "Storage slice: Mail's messages and attachments. Use the term macOS Storage settings uses.")
        case "Messages": return String(localized: "Messages", comment: "Storage slice: Messages history and attachments. Use the term macOS Storage settings uses.")
        case "iOS Files": return String(localized: "iOS Files", comment: "Storage slice: iPhone and iPad backups and software updates kept by Finder. Use the term macOS Storage settings uses.")
        case "Trash": return String(localized: "Trash", comment: "Storage breakdown slice: files waiting in the Trash.")
        case "Other Users": return String(localized: "Other Users & Shared", comment: "Storage slice: the Shared folder and other user accounts. Use the term macOS Storage settings uses.")
        default: return key
        }
    }

    /// One sentence on what the slice holds and whether DevSweep can help.
    var explanation: String {
        switch key {
        case "macOS": return String(localized: "The operating system: the sealed system volume, boot files, Recovery and downloaded updates. Managed by macOS; nothing here can be removed by hand.", comment: "Explanation of the macOS storage slice.")
        case "System": return String(localized: "Caches, logs and data apps keep in your Library (the Android SDK too), swap files, local Time Machine snapshots and anything DevSweep is not allowed to read. The System Data tab finds what can be cleaned.", comment: "Explanation of the System Data storage slice. 'System Data' must match the mode tab name.")
        case "Documents": return String(localized: "Everything else in your Home folder: Documents, Desktop, Downloads, your projects and hidden tool folders such as .gradle. The Large Files tab finds big files and old installers; the Developer tab finds tool caches.", comment: "Explanation of the Documents storage slice, which follows macOS Storage settings. 'Large Files' and 'Developer' must match the tab names.")
        case "Developer": return String(localized: "Xcode's data: simulators, device support files, archives and build output. The Developer tab finds what can go.", comment: "Explanation of the Developer storage slice. 'Developer' must match the tab name.")
        case "iOS Files": return String(localized: "Backups of iPhones and iPads made by Finder. The System Data tab lists old ones.", comment: "Explanation of the iOS Files storage slice.")
        default: return ""
        }
    }
}

/// An app and the space its bundle takes.
struct AppUsage: Identifiable, Hashable, Codable {
    var id: String { url.path }
    let name: String
    let url: URL
    let bytes: Int64
}

/// A folder inside ~/Library and its size.
struct FolderUsage: Identifiable, Hashable, Codable {
    var id: String { url.path }
    let name: String
    let url: URL
    let bytes: Int64
}

/// Where the disk went: what the Overview dashboard shows.
struct StorageBreakdown: Codable, Equatable {
    /// Biggest first; slices under 1 MB left out.
    let slices: [StorageSlice]
    let used: Int64
    let total: Int64
    /// Space macOS will free by itself when it needs it (caches it can evict).
    var purgeable: Int64 = 0
    /// Every app found, biggest first.
    var apps: [AppUsage] = []
    /// Folders inside ~/Library, biggest first.
    var library: [FolderUsage] = []
    /// Categories macOS would not let DevSweep measure (Photos, Mail…
    /// without Full Disk Access). Their space is inside System Data.
    var unmeasured: [String] = []

    var free: Int64 { max(0, total - used) }
    func bytes(_ key: String) -> Int64 { slices.first { $0.key == key }?.bytes ?? 0 }
}

/// The APFS volumes macOS keeps beside your data. Each reports its own usage.
enum Volumes {
    /// Bytes used on the volume mounted exactly at `path`, or nil when nothing
    /// is mounted there (statfs would otherwise answer for the parent volume).
    static func used(at path: String) -> Int64? {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        let mount = withUnsafePointer(to: &s.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard mount == path else { return nil }
        // statfs reports the whole APFS container for every volume in it; the
        // volume's own usage comes from getattrlist, as `df` does.
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_SPACEUSED)
        var buffer = [UInt8](repeating: 0, count: 64)
        let status = buffer.withUnsafeMutableBytes { getattrlist(path, &list, $0.baseAddress, $0.count, 0) }
        guard status == 0 else { return nil }
        // Layout: u_int32 length, then the off_t, packed on a 4-byte boundary.
        return buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
    }

    /// Space used by volumes mounted from the boot disk's APFS container other
    /// than the ones DevSweep reads by name (a volume the user added in Disk
    /// Utility, say). Snapshots and second mounts of a volume are skipped.
    static func otherVolumesInBootContainer() -> Int64 {
        var root = statfs()
        guard statfs("/", &root) == 0 else { return 0 }
        let rootDevice = withUnsafePointer(to: &root.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) { String(cString: $0) }
        }
        // /dev/disk3s3s1 → container 3. A volume is diskNsM; diskNsMsK is a snapshot.
        func parse(_ device: String) -> (container: Int, volume: Int, snapshot: Bool)? {
            let name = device.split(separator: "/").last.map(String.init) ?? device
            guard let m = try? NSRegularExpression(pattern: #"^disk(\d+)s(\d+)(s\d+)?$"#)
                .firstMatch(in: name, range: NSRange(location: 0, length: (name as NSString).length)),
                  let c = Int((name as NSString).substring(with: m.range(at: 1))),
                  let v = Int((name as NSString).substring(with: m.range(at: 2))) else { return nil }
            return (c, v, m.range(at: 3).location != NSNotFound)
        }
        guard let container = parse(rootDevice)?.container else { return 0 }
        let known: Set<String> = ["/", "/System/Volumes/Data", "/System/Volumes/Preboot",
                                  "/System/Volumes/Update", "/System/Volumes/VM"]
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return 0 }
        var seenDevices = Set<String>()
        var total: Int64 = 0
        for i in 0..<Int(count) {
            var m = mounts[i]
            let from = withUnsafePointer(to: &m.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) { String(cString: $0) }
            }
            let on = withUnsafePointer(to: &m.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            guard let p = parse(from), p.container == container, !p.snapshot,
                  !known.contains(on), !on.hasPrefix("/System/Volumes/Update/"),
                  seenDevices.insert("\(p.container)s\(p.volume)").inserted,
                  let used = used(at: on) else { continue }
            total += used
        }
        return total
    }

    /// Used space of the whole APFS container the boot volume lives in.
    static func containerUsed() -> Int64? {
        var s = statfs()
        guard statfs("/", &s) == 0 else { return nil }
        let total = Int64(s.f_blocks) * Int64(s.f_bsize)
        let free = Int64(s.f_bavail) * Int64(s.f_bsize)
        return total > free ? total - free : nil
    }
}

extension Scanner {
    /// Where the used space on the boot volume went, in the categories of
    /// Settings ▸ General ▸ Storage.
    ///
    /// - macOS is read from the APFS volumes themselves (system, Preboot,
    ///   Update, and the unmounted rest of the container, which is Recovery).
    /// - The home folder is measured entry by entry and filed the way Settings
    ///   files it: every other folder and file in it (hidden tool folders too)
    ///   under Documents, ~/Library/Developer under Developer, Mail, Messages,
    ///   iCloud Drive and device backups under their own names, the rest of
    ///   ~/Library under System Data.
    /// - Every app in /Applications and ~/Applications is measured.
    /// - System Data also takes the swap volume and whatever the data volume
    ///   reports used beyond everything measured.
    ///
    /// `trashFallback` is what DevSweep moved to the Trash, used when macOS
    /// refuses to let the Trash be measured.
    static func storageBreakdown(disk: DiskSpace?, trashFallback: Int64 = 0,
                                 cancel: CancelFlag? = nil) -> StorageBreakdown? {
        guard let disk else { return nil }
        let fm = FileManager.default
        let home = SafetyGuard.home

        var urls: [URL] = []
        var sliceOf: [String: String] = [:]
        var libraryFolders: [URL] = []
        var applicationSupport: [URL] = []
        var appBundles: [URL] = []

        func isLink(_ url: URL) -> Bool {
            (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
        }
        // A volume mounted inside the home folder is not boot-disk usage.
        var homeStat = stat()
        let homeDevice: dev_t? = lstat(home.path, &homeStat) == 0 ? homeStat.st_dev : nil
        func onBootVolume(_ url: URL) -> Bool {
            var st = stat()
            guard let homeDevice, lstat(url.path, &st) == 0 else { return true }
            return st.st_dev == homeDevice
        }
        func add(_ url: URL, _ key: String) {
            guard !isLink(url), onBootVolume(url) else { return }   // a link would count its target twice
            urls.append(url)
            sliceOf[url.path] = key
        }

        // Folders macOS keeps private without Full Disk Access: they exist,
        // but cannot be listed, so they would measure as nothing.
        var unmeasured: [String] = []
        func noteIfPrivate(_ path: String, _ key: String) {
            guard fm.fileExists(atPath: path), (try? fm.contentsOfDirectory(atPath: path)) == nil,
                  !unmeasured.contains(key) else { return }
            unmeasured.append(key)
        }
        func list(_ folder: URL, hidden: Bool = true) -> [URL] {
            (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                         options: hidden ? [] : [.skipsHiddenFiles])) ?? []
        }
        func addApps(in folder: URL, depth: Int = 0) {
            for entry in list(folder, hidden: false) {
                if entry.pathExtension == "app" {
                    if !isLink(entry) { appBundles.append(entry) }
                    add(entry, "Applications")
                } else if depth == 0, (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    // /Applications/Utilities, vendor folders: one level down.
                    addApps(in: entry, depth: 1)
                } else {
                    add(entry, "Applications")
                }
            }
        }

        let lib = home.appendingPathComponent("Library").path
        noteIfPrivate(lib + "/Mail", "Mail")
        noteIfPrivate(lib + "/Messages", "Messages")
        noteIfPrivate(lib + "/Mobile Documents", "iCloud Drive")
        noteIfPrivate(lib + "/Application Support/MobileSync", "iOS Files")
        noteIfPrivate(home.appendingPathComponent("Music/Music").path, "Music")
        noteIfPrivate(home.appendingPathComponent("Movies/TV").path, "Movies")
        for photos in list(home.appendingPathComponent("Pictures")) where photos.pathExtension == "photoslibrary" {
            noteIfPrivate(photos.path, "Photos")
        }
        if trashFallback == 0 { noteIfPrivate(home.appendingPathComponent(".Trash").path, "Trash") }

        let libraryKey: [String: String] = [
            // Settings' Developer is Xcode's data only; the Android SDK and
            // other app data in ~/Library count as System Data there.
            "Developer": "Developer",
            "Mail": "Mail", "Messages": "Messages", "Mobile Documents": "iCloud Drive",
        ]
        for entry in list(home) {
            let name = entry.lastPathComponent
            switch name {
            case ".Trash": add(entry, "Trash")
            case "Library":
                for sub in list(entry) where !isLink(sub) {
                    libraryFolders.append(sub)
                    if sub.lastPathComponent == "Application Support" {
                        // Device backups live one level down; the rest is app data.
                        for item in list(sub) where !isLink(item) {
                            applicationSupport.append(item)
                            add(item, item.lastPathComponent == "MobileSync" ? "iOS Files" : "System")
                        }
                    } else {
                        add(sub, libraryKey[sub.lastPathComponent] ?? "System")
                    }
                }
            case "Applications": addApps(in: entry)
            case "Pictures": add(entry, "Photos")
            case "Music": add(entry, "Music")
            case "Movies": add(entry, "Movies")
            // Settings counts everything else in the home folder — hidden tool
            // folders included — as Documents.
            default: add(entry, "Documents")
            }
        }
        let apps = URL(fileURLWithPath: "/Applications")
        if fm.isReadableFile(atPath: apps.path) { addApps(in: apps) }
        let shared = URL(fileURLWithPath: "/Users/Shared")
        if fm.isReadableFile(atPath: shared.path) { add(shared, "Other Users") }

        let measured = sizes(of: urls, cancel: cancel)
        guard cancel?.isCancelled != true else { return nil }

        var totals: [String: Int64] = [:]
        for (path, bytes) in measured { totals[sliceOf[path] ?? "System", default: 0] += bytes }
        // A Trash macOS would not let us measure still holds what we put there.
        if totals["Trash", default: 0] == 0 && trashFallback > 0 { totals["Trash"] = trashFallback }
        let counted = totals.values.reduce(0, +)

        // The volumes macOS keeps for itself. Each is optional: under the
        // sandbox, or on an unusual layout, whatever cannot be read simply
        // stays inside System Data.
        let system = Volumes.used(at: "/")
        let preboot = Volumes.used(at: "/System/Volumes/Preboot")
        let update = Volumes.used(at: "/System/Volumes/Update")
        let vm = Volumes.used(at: "/System/Volumes/VM")
        let data = Volumes.used(at: "/System/Volumes/Data")
        var macOS = (system ?? 0) + (preboot ?? 0) + (update ?? 0)
        if let container = Volumes.containerUsed(), let system, let data {
            // What the container holds beyond its mounted volumes is Recovery —
            // after taking out any other volume mounted from the same container.
            let mounted = system + data + (preboot ?? 0) + (update ?? 0) + (vm ?? 0) + Volumes.otherVolumesInBootContainer()
            if container > mounted { macOS += container - mounted }
        }
        if macOS > 0 { totals["macOS"] = macOS }

        // System Data is the rest of what the disk reports used — the number
        // Finder shows, which leaves out purgeable space: swap, the rest of
        // ~/Library, folders macOS kept private, snapshots, other volumes.
        // So the slices always add up to exactly the used space.
        _ = counted
        let others = totals.filter { $0.key != "System" }.values.reduce(0, +)
        totals["System"] = max(totals["System", default: 0], disk.used - others)

        let order = Dictionary(uniqueKeysWithValues: StorageSlice.keys.enumerated().map { ($1, $0) })
        let slices = totals
            // A folder of a few kilobytes is noise in a chart of gigabytes.
            .filter { $0.value >= 1_000_000 }
            .map { StorageSlice(key: $0.key, bytes: $0.value) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : (order[$0.key] ?? 99) < (order[$1.key] ?? 99) }

        let appList = appBundles
            .map { AppUsage(name: fm.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: ""),
                            url: $0, bytes: measured[$0.path] ?? 0) }
            .filter { $0.bytes > 0 }
            .sorted { $0.bytes > $1.bytes }
        // Application Support was measured in parts; add them back up.
        let supportTotal = applicationSupport.reduce(0) { $0 + (measured[$1.path] ?? 0) }
        let libraryList = libraryFolders
            .map { folder -> FolderUsage in
                let bytes = folder.lastPathComponent == "Application Support" ? supportTotal : (measured[folder.path] ?? 0)
                return FolderUsage(name: fm.displayName(atPath: folder.path), url: folder, bytes: bytes)
            }
            .filter { $0.bytes >= 1_000_000 }
            .sorted { $0.bytes > $1.bytes }

        // Purgeable: what Finder counts as available beyond the plain free space.
        var purgeable: Int64 = 0
        if let v = try? URL(fileURLWithPath: home.path).resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]),
           let important = v.volumeAvailableCapacityForImportantUsage,
           let plain = v.volumeAvailableCapacity {
            purgeable = max(0, important - Int64(plain))
        }

        let used = max(disk.used, slices.reduce(0) { $0 + $1.bytes })
        return StorageBreakdown(slices: slices, used: used, total: disk.total,
                                purgeable: purgeable, apps: appList, library: libraryList,
                                unmeasured: unmeasured.filter { totals[$0, default: 0] < 1_000_000 })
    }
}

extension PruneTool {
    /// The menu item for a prune tool: its name, and what it says it can free.
    var menuLabel: String {
        guard let bytes = reclaimable, bytes > 0 else {
            return String(localized: "\(title)…", comment: "Tools menu item. %@ is a prune tool name; the ellipsis means a confirmation follows.")
        }
        return String(localized: "\(title)… — \(Fmt.size(bytes))",
                      comment: "Tools menu item. %1$@ is a prune tool name, %2$@ the size it says it can free.")
    }
}
