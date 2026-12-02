import Foundation
import SwiftUI

@MainActor
final class ScanModel: ObservableObject {
    @Published var groups: [ScanGroup] = []
    /// A scan is measuring. The list keeps working while it runs: rows can be
    /// ticked and moved to the Trash the moment they appear.
    @Published var scanning = false
    /// Something is being moved — to the Trash, back out of it, or by a prune
    /// tool. One such job at a time; scans run alongside.
    @Published var cleaning = false
    @Published var status = String(localized: "Ready.", comment: "Initial status line before any scan.")
    @Published var cleaningStatus: String?
    /// When the rows on screen were measured. Set from the remembered scan at
    /// launch, then from each completed scan.
    @Published var lastScanDate: Date?
    /// Sandbox build only: true when no folder has been granted yet, so the UI
    /// shows the "grant access" screen instead of an empty result.
    @Published var needsAccess = false
    @Published var selected: Set<String> = []      // keyed by absolute path
    @Published var lastReport: Scanner.DeleteReport?
    @Published var toolsMessage: String?

    /// Cleanups that a tool has to do for itself. Probed after each scan.
    @Published var pruneTools: [PruneTool] = []

    /// The boot volume, and whatever is still sitting in the Trash unemptied.
    @Published var disk: DiskSpace? = DiskSpace.current()
    @Published var trashBytes: Int64 = 0
    /// False when macOS refuses to let DevSweep look inside the Trash. Then
    /// `trashBytes` is only what DevSweep itself moved there.
    @Published var trashReadable = true

    /// Bytes DevSweep has moved to the Trash and not seen emptied since —
    /// the best figure available when the Trash cannot be read.
    private var movedToTrash: Int64 {
        get { Int64(UserDefaults.standard.integer(forKey: "devsweep.movedToTrash")) }
        set { UserDefaults.standard.set(Int(max(0, newValue)), forKey: "devsweep.movedToTrash") }
    }
    /// ~/.Trash's directory size right after DevSweep's last move.
    private var trashSizeAfterMove: Int64 {
        get { Int64(UserDefaults.standard.integer(forKey: "devsweep.trashSizeAfterMove")) }
        set { UserDefaults.standard.set(Int(newValue), forKey: "devsweep.trashSizeAfterMove") }
    }

    /// Turns a Trash measurement into what the window shows. A refused read
    /// falls back to what DevSweep moved there, forgotten once the Trash
    /// directory shrinks back to its emptied size.
    func applyTrash(measured: Int64?) {
        if let measured {
            trashReadable = true
            trashBytes = measured
            if measured == 0 { movedToTrash = 0 }
            return
        }
        trashReadable = false
        if let dir = Scanner.trashDirectorySize(),
           dir <= Scanner.emptyTrashDirectorySize, dir < trashSizeAfterMove {
            movedToTrash = 0
        }
        trashBytes = movedToTrash
    }

    /// Where the used disk space went, by category and app. Measured by the
    /// Overview; the last measurement is remembered across launches.
    @Published var breakdown: StorageBreakdown?
    @Published var breakdownDate: Date?

    /// What each cleaning tab found the last time it scanned — the Overview's
    /// cards. Missing for a tab that has never scanned.
    @Published var summaries: [Audience: CleanupSummary] = [:]

    // MARK: List state shared with the menu bar

    /// Groups folded away in the list. Keyed by group name.
    @Published var collapsed: Set<String> = []
    /// View ▸ Safety Filter: show only rows with this tag.
    @Published var filter: SafetyTag? = nil
    /// The Move to Trash confirmation is on screen.
    @Published var confirming = false
    /// A prune tool waiting for its confirmation alert.
    @Published var pendingPrune: PruneTool?
    /// The search field has keyboard focus — ⌘⌫ then edits text, not files.
    @Published var searchFocused = false
    /// Protected rows are hidden unless asked for; they can never be ticked.
    @Published var showProtected = UserDefaults.standard.bool(forKey: "devsweep.showProtected") {
        didSet { UserDefaults.standard.set(showProtected, forKey: "devsweep.showProtected") }
    }

    /// Opens the confirmation for the current selection, when there is one.
    func requestTrash() {
        guard !selected.isEmpty, !cleaning else { return }
        confirming = true
    }

    /// Speaks a sentence to VoiceOver users; silent otherwise.
    func announce(_ text: String) {
        #if canImport(AppKit)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        #endif
    }

    /// Folders the project walker is told to stay out of. Empty by default: the
    /// walk covers your whole home directory and takes about a second, so there is
    /// nothing to configure unless you actively want somewhere left alone.
    @Published var excluded: [URL] = []

    /// Which catalog the scan runs against: developer tooling, or the everyday
    /// caches (apps, logs, device backups) any Mac accumulates.
    @Published private(set) var audience: Audience = .overview

    private let excludedKey = "excludedFolders"
    private let audienceKey = "audience"

    /// The model behind the window, for the app delegate: it must not let the
    /// process quit while this model is half way through moving things.
    static weak var current: ScanModel?

    init() {
        ScanModel.current = self
        // Re-open any folders the user granted in a previous session. No-op outside
        // the sandbox, where the whole home directory is reachable already.
        SandboxAccess.loadGrants()
        needsAccess = !SandboxAccess.hasAccess

        let paths = UserDefaults.standard.stringArray(forKey: excludedKey) ?? []
        excluded = paths.map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        if let raw = UserDefaults.standard.string(forKey: audienceKey),
           let saved = Audience(rawValue: raw) {
            audience = saved
            // A stored mode is a choice made in some session; never second-guess it.
            userPickedAudience = true
        }

        // Last time's results, so the window has rows the moment it opens. The
        // scan that follows refreshes them in place.
        if SandboxAccess.hasAccess { showRemembered(for: audience) }
        if let storage = ScanCache.loadStorage() {
            breakdown = storage.breakdown
            breakdownDate = storage.date
        }
        refreshSummaries()

        watchTrash()
    }

    /// Re-reads what every cleaning tab found last time, for the Overview.
    func refreshSummaries() {
        var found: [Audience: CleanupSummary] = [:]
        for mode in Audience.allCases where mode != .overview {
            if mode == audience, let date = lastScanDate {
                found[mode] = CleanupSummary(groups: groups, date: date)
            } else if let remembered = ScanCache.load(audience: mode) {
                found[mode] = CleanupSummary(groups: remembered.groups, date: remembered.date)
            }
        }
        summaries = found
    }

    /// Puts the remembered rows for a mode on screen, if there are any.
    private func showRemembered(for audience: Audience) {
        guard let remembered = ScanCache.load(audience: audience) else { return }
        groups = remembered.groups
        lastScanDate = remembered.date
    }

    /// True once the user has ever tapped the mode tabs themselves. Auto-mode
    /// only acts while this is false.
    private var userPickedAudience = false

    /// Switches between the Developer and System Data catalogs and rescans.
    /// Always available, even mid-scan: the scan in flight is cancelled (its
    /// results would land in the wrong list) and the new mode's scan starts as
    /// soon as it winds down — `rescan` queues itself behind a running scan.
    func setAudience(_ new: Audience) {
        guard new != audience else { return }
        audience = new
        userPickedAudience = true
        UserDefaults.standard.set(new.rawValue, forKey: audienceKey)
        selected.removeAll()
        filter = nil
        // The old mode's rows must not linger while the new mode loads — clear
        // now, then show what the new mode found last time, if anything, so
        // the switch is instant and the scan refreshes rows in place.
        groups = []
        lastScanDate = nil
        showRemembered(for: new)
        if scanning {
            scanCancel?.cancel()
            status = String(localized: "Loading \(new.label)…", comment: "Status while switching mode. %@ is the mode name (Developer / System Data).")
        }
        rescan()
    }

    // MARK: - Sandbox folder grants

    /// Folders the user has granted access to (sandbox build only).
    var grantedRoots: [URL] { SandboxAccess.roots }

    /// True in the App Store (sandboxed) build. Drives the folder-grant UI.
    var isSandboxed: Bool { SandboxAccess.isSandboxed }

    /// Whether the home folder itself is granted — the cache catalog needs it.
    /// When false, only project artifacts inside granted subfolders are found.
    var homeGranted: Bool { SandboxAccess.homeRoot != nil }

    #if canImport(AppKit)
    /// Asks the user to grant a folder, then rescans if they did. `preferHome`
    /// opens the picker so the whole home folder is easy to select in one click.
    func requestAccess(preferHome: Bool = false) {
        if SandboxAccess.requestAccess(preferHome: preferHome) != nil { rescan() }
    }
    #endif

    /// Revokes a granted folder and refreshes — or returns to the grant screen if
    /// that was the last one.
    func removeGrant(_ url: URL) {
        SandboxAccess.removeGrant(url)
        if SandboxAccess.hasAccess {
            rescan()
        } else {
            groups = []
            selected.removeAll()
            needsAccess = true
            status = Self.grantStatus
        }
    }

    private static var grantStatus: String {
        String(localized: "Grant DevSweep a folder to scan.", comment: "Status line in the App Store build before any folder has been granted.")
    }

    // MARK: - Derived

    /// Every leaf row currently ticked, resolved back to real items.
    var selectedItems: [ScanItem] {
        allLeaves.filter { selected.contains($0.id) }
    }

    var selectedBytes: Int64 {
        selectedItems.reduce(0) { $0 + $1.bytes }
    }

    var reclaimableBytes: Int64 {
        groups.flatMap(\.items).filter { $0.tag != .never }.reduce(0) { $0 + $1.totalBytes }
    }

    var safeBytes: Int64 {
        groups.flatMap(\.items).filter { $0.tag == .safe }.reduce(0) { $0 + $1.totalBytes }
    }

    private var allLeaves: [ScanItem] {
        groups.flatMap(\.items).flatMap(\.deletableLeaves)
    }

    // MARK: - Selection

    func isSelected(_ item: ScanItem) -> Bool {
        if item.isContainer {
            let leaves = item.deletableLeaves
            return !leaves.isEmpty && leaves.allSatisfy { selected.contains($0.id) }
        }
        return selected.contains(item.id)
    }

    func isPartiallySelected(_ item: ScanItem) -> Bool {
        guard item.isContainer else { return false }
        let leaves = item.deletableLeaves
        let hit = leaves.filter { selected.contains($0.id) }.count
        return hit > 0 && hit < leaves.count
    }

    func toggle(_ item: ScanItem) {
        let leaves = item.deletableLeaves
        guard !leaves.isEmpty else { return }
        if isSelected(item) {
            leaves.forEach { selected.remove($0.id) }
        } else {
            leaves.forEach { selected.insert($0.id) }
        }
    }

    func selectAllSafe() {
        for group in groups {
            for item in group.items where item.tag == .safe {
                item.deletableLeaves.forEach { selected.insert($0.id) }
            }
        }
        // Unfold every group that now holds ticked rows, so nothing about to
        // be moved is out of sight.
        collapsed.subtract(groups.filter { isSelected($0) || isPartiallySelected($0) }.map(\.name))
        announce(String(localized: "Selected \(selectedItems.count) items — \(Fmt.size(selectedBytes))",
                        comment: "VoiceOver announcement after Select everything safe. %1$lld items, %2$@ size."))
    }

    func clearSelection() { selected.removeAll() }

    // MARK: Whole groups

    /// The rows a group's checkbox acts on.
    func leaves(of group: ScanGroup) -> [ScanItem] {
        group.items.flatMap(\.deletableLeaves)
    }

    /// True when every removable row of the group is ticked.
    func isSelected(_ group: ScanGroup) -> Bool {
        let ids = leaves(of: group).map(\.id)
        return !ids.isEmpty && ids.allSatisfy(selected.contains)
    }

    /// True when some, but not all, of the group's rows are ticked.
    func isPartiallySelected(_ group: ScanGroup) -> Bool {
        let ids = leaves(of: group).map(\.id)
        return ids.contains(where: selected.contains) && !ids.allSatisfy(selected.contains)
    }

    /// Ticks every removable row of a group, or unticks them all when every
    /// one is already ticked. "Delete all of ZotulaAgent" is this, then the
    /// main button.
    func toggle(_ group: ScanGroup) {
        let ids = leaves(of: group).map(\.id)
        if !ids.isEmpty && ids.allSatisfy(selected.contains) {
            selected.subtract(ids)
        } else {
            selected.formUnion(ids)
        }
    }

    /// Unticks a product's newest build, leaving every other choice as it was
    /// — the confirm sheet's "Keep the newest".
    func keepNewest(in group: ScanGroup) {
        for item in group.items where item.tag == .review {
            selected.subtract(item.deletableLeaves.map(\.id))
        }
    }

    /// Ticks the group's Safe rows and unticks the rest — for a product,
    /// every build but the newest, even if the newest was ticked before.
    func selectSafe(in group: ScanGroup) {
        for item in group.items {
            let ids = item.deletableLeaves.map(\.id)
            if item.tag == .safe { selected.formUnion(ids) } else { selected.subtract(ids) }
        }
    }

    // MARK: - Scanning

    /// A rescan asked for while one is already running (folder excluded, grant
    /// removed mid-scan) must not be silently dropped — it runs right after.
    private var rescanQueued = false
    /// Paths moved to the Trash while a scan was in flight. The scan measured
    /// them before they moved, so its results must leave them out.
    private var removedDuringScan: Set<String> = []


    /// Cancels the scan currently in flight. A fresh flag is made per scan.
    private var scanCancel: CancelFlag?

    func rescan() {
        guard !scanning else { rescanQueued = true; return }

        // Sandbox build: nothing is reachable until the user grants a folder.
        guard SandboxAccess.hasAccess else {
            needsAccess = true
            status = Self.grantStatus
            return
        }
        needsAccess = false
        // The watcher could not be armed at launch if the Trash was out of reach
        // then (sandbox, before the first grant). Now that something is granted,
        // try again — a no-op once it is watching.
        watchTrash()

        scanning = true
        status = Self.openingStatus(remembered: groups.isEmpty ? nil : lastScanDate)
        removedDuringScan = []
        let skip = Set(excluded.map(\.standardizedFileURL.path))
        let audience = self.audience
        // A first scan streams into the empty list; a rescan keeps the old list
        // on screen and swaps rows in as the new scan finishes them.
        let firstScan = groups.isEmpty
        // Outside the sandbox the whole home is walked; inside, the granted roots
        // normalised so an ancestor grant still starts at the home folder.
        let projectRoots = SandboxAccess.projectRoots
        // The cache catalog is home-relative, so it can only run when the home
        // folder itself was granted. A subfolder grant still gets a project scan.
        let runCatalog = !SandboxAccess.isSandboxed || SandboxAccess.homeRoot != nil

        let cancel = CancelFlag()
        scanCancel = cancel

        Task.detached(priority: .userInitiated) {
            var result: [ScanGroup]
            if audience == .overview {
                // The dashboard lists nothing to delete; it measures below.
                result = []
            } else if audience == .files {
                // Big loose files in the granted folders, not a catalog.
                await MainActor.run {
                    self.status = String(localized: "Looking for large files…", comment: "Status while the granted folders are walked for big files in Large Files mode.")
                }
                result = Scanner.scanLargeFiles(roots: projectRoots, cancel: cancel)
            } else {
            result = runCatalog
                ? Scanner.scanCatalog(audience: audience, cancel: cancel, onProgress: { partial, done, total, waiting in
                    Task { @MainActor in
                        guard self.scanning, !cancel.isCancelled else { return }
                        self.status = ScanStatus.measuring(done: done, total: total, waiting: waiting)
                        // Rows trashed while this scan ran were measured before
                        // they moved; never let a partial bring them back.
                        let fresh = partial.removing(paths: self.removedDuringScan)
                        self.groups = firstScan ? fresh : self.groups.merging(fresh)
                    }
                })
                : []
            }

            // A cancelled scan publishes nothing and skips straight to winding
            // down — its numbers belong to a mode the user has already left.
            if !cancel.isCancelled {
                let space = DiskSpace.current()
                let trash = Scanner.trashSize()
                await MainActor.run {
                    self.disk = space
                    self.applyTrash(measured: trash)
                    self.lastTrashMtime = Self.trashMtime()
                    if audience == .developer {
                        self.status = String(localized: "Scanning your projects…", comment: "Status while the project folders are walked for build output.")
                    }
                }
            }

            // The Overview measures where the disk went.
            if audience == .overview, !cancel.isCancelled {
                await MainActor.run {
                    self.status = String(localized: "Measuring storage by category…", comment: "Status while the Overview measures storage by category and app.")
                }
                let fallback = await MainActor.run { self.trashReadable ? 0 : self.trashBytes }
                let breakdown = Scanner.storageBreakdown(disk: DiskSpace.current(), trashFallback: fallback, cancel: cancel)
                if let breakdown, !cancel.isCancelled { ScanCache.saveStorage(breakdown) }
                await MainActor.run {
                    if !cancel.isCancelled, let breakdown {
                        self.breakdown = breakdown
                        self.breakdownDate = Date()
                    }
                }
            }

            // Project build output is developer clutter; the System Data catalog
            // stays out of people's repositories entirely.
            if audience == .developer, !cancel.isCancelled,
               let projects = Scanner.scanProjects(roots: projectRoots, excluding: skip, cancel: cancel) {
                result.append(projects)
            }

            let scanned = result
            await MainActor.run {
                if !cancel.isCancelled {
                    let scanned = scanned.removing(paths: self.removedDuringScan)
                    let stillValid = Set(scanned.flatMap(\.items).flatMap(\.deletableLeaves).map(\.id))
                    self.selected.formIntersection(stillValid)
                    self.groups = scanned
                    if audience == .overview {
                        self.status = String(localized: "Storage measured.", comment: "Status after the Overview has measured the disk.")
                    } else if audience == .files {
                        let n = scanned.reduce(0) { $0 + $1.items.count }
                        self.status = String(localized: "Found \(n) large or leftover files.", comment: "Status after a Large Files scan. %lld is the number of files found: big files, old installers, unfinished downloads.")
                    } else {
                        self.status = String(localized: "Scanned \(scanned.count) categories.", comment: "Status after a scan. %lld is the number of groups found.")
                    }
                    self.lastScanDate = Date()
                    if audience != .overview { ScanCache.save(scanned, audience: audience) }
                    self.refreshSummaries()

                    // A Developer scan that found literally nothing, on a machine
                    // whose user never touched the tabs, means this isn't a
                    // developer's Mac — show them the mode made for them. Only
                    // when the catalog actually ran; a grant-less sandbox scan
                    // proves nothing.
                    if runCatalog, AutoMode.shouldSwitchToSystemData(
                        groups: scanned, audience: audience, userPicked: self.userPickedAudience) {
                        self.audience = .everyday
                        self.status = String(localized: "No developer caches here — showing System Data.", comment: "Status when the app switches to System Data mode by itself. 'System Data' must match the mode name.")
                        self.rescanQueued = true
                    }
                }
                self.scanning = false
                if !cancel.isCancelled { self.announce(self.status) }
                if self.rescanQueued {
                    self.rescanQueued = false
                    self.rescan()
                }
            }

            // Probing Docker and Homebrew means running their CLIs, which is slow
            // and can hang — and is blocked entirely under the sandbox. Skip it there.
            guard !SandboxAccess.isSandboxed, audience == .developer, !cancel.isCancelled else { return }
            let tools = Scanner.availablePruneTools()
            await MainActor.run {
                if !cancel.isCancelled { self.pruneTools = tools }
            }
        }
    }

    // MARK: - Actions

    /// Moves the selection to the Trash. Allowed while a scan is running: the
    /// guard re-checks every path at the moment it moves, and a directory that
    /// is being measured as it goes simply yields a partial size the scan then
    /// discards (see `removedDuringScan`).
    func trashSelected() {
        let items = selectedItems
        guard !items.isEmpty, !cleaning else { return }
        cleaning = true
        cleaningStatus = String(localized: "Moving \(items.count) items to the Trash…", comment: "Status while items move. %lld is the number of items.")

        Task.detached(priority: .userInitiated) {
            let report = Scanner.trash(items)
            // Re-read the numbers the deletion changed. Everything else is known:
            // the rows that moved are simply removed, no full rescan needed.
            let space = DiskSpace.current()
            let trash = Scanner.trashSize()
            await MainActor.run {
                let moved = Set(report.movedURLs.map(\.path))
                // A move that moved nothing must not replace the record Put
                // Back needs for the previous cleanup.
                if report.moved > 0 || self.lastReport == nil { self.lastReport = report }
                self.remove(paths: moved)
                if self.scanning { self.removedDuringScan.formUnion(moved) }
                self.disk = space
                if report.freed > 0 {
                    self.movedToTrash += report.freed
                    self.trashSizeAfterMove = Scanner.trashDirectorySize() ?? 0
                }
                self.applyTrash(measured: trash)
                self.lastTrashMtime = Self.trashMtime()
                self.cleaning = false
                self.cleaningStatus = nil
                let done = report.moved > 0
                    ? String(localized: "Moved \(report.moved) items to the Trash.", comment: "Status after a move. %lld is the number of items.")
                    : String(localized: "Nothing was moved: \(report.failures.count) items could not go to the Trash.",
                             comment: "Status when a move failed for every item. %lld is the number of items.")
                if !self.scanning || report.moved == 0 { self.status = done }
                self.announce(done)
            }
        }
    }

    /// Puts everything from the last "Move to Trash" back where it was — the one
    /// undo DevSweep offers. Rescans afterwards so the rows reappear.
    func undoLastClean() {
        guard let report = lastReport, !report.moves.isEmpty, !scanning, !cleaning else { return }
        lastReport = nil
        cleaning = true
        cleaningStatus = String(localized: "Putting \(report.moved) items back…", comment: "Status while Put Back restores items from the Trash. %lld is the number of items.")

        Task.detached(priority: .userInitiated) {
            let result = Scanner.restore(report)
            await MainActor.run {
                // What went back is no longer in the Trash; the directory's new
                // size is the baseline for noticing it being emptied.
                self.movedToTrash -= result.restoredBytes
                self.trashSizeAfterMove = Scanner.trashDirectorySize() ?? self.trashSizeAfterMove
                self.cleaning = false
                self.cleaningStatus = nil
                let putBack = String(localized: "Put back \(result.restored) items.", comment: "Status after Put Back. %lld is the number of items restored.")
                self.status = result.skipped == 0
                    ? putBack
                    : putBack + " " + String(localized: "\(result.skipped) could not go back.", comment: "Appended to the Put Back status when some items could not be restored. %lld is that number.")
                self.announce(self.status)
                self.rescan()
            }
        }
    }

    /// Drops rows from the list and clears any selection that pointed at them.
    private func remove(paths: Set<String>) {
        guard !paths.isEmpty else { return }
        groups = groups.removing(paths: paths)
        let stillValid = Set(groups.flatMap(\.items).flatMap(\.deletableLeaves).map(\.id))
        selected.formIntersection(stillValid)
        // Keep the remembered scan honest about what is gone — but not while
        // a first scan is still streaming in (its final result is saved when
        // it ends), and without making old rows look freshly scanned.
        if !scanning { ScanCache.save(groups, audience: audience, date: lastScanDate ?? Date()) }
        refreshSummaries()
    }

    /// What the status line says as a scan starts: a plain "Measuring" on an
    /// empty list, or how old the rows already on screen are.
    nonisolated static func openingStatus(remembered: Date?) -> String {
        guard let remembered else {
            return String(localized: "Measuring caches…", comment: "Status at the start of a scan when the list is empty.")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        let age = formatter.localizedString(for: remembered, relativeTo: Date())
        return String(localized: "Refreshing results from \(age)…", comment: "Status at the start of a rescan. %@ is a relative time such as '2 hours ago'.")
    }

    /// Cheap catch-up when the user comes back from Finder or a terminal: rows
    /// whose directories no longer exist disappear, and the disk and Trash
    /// numbers are re-read. A stat per row, not a rescan — safe to run on every
    /// app activation, which is exactly when external deletions become visible.
    /// Runs even with an empty list: the disk gauge and Trash footer still need
    /// fresh numbers after everything was cleaned.
    func refreshExternalChanges() {
        guard !scanning, !cleaning, !refreshing else { return }
        refreshing = true
        let candidates = groups.flatMap(\.items).flatMap { [$0] + $0.children }.map(\.url.path)
        // Re-walking a full Trash on every activation is thousands of stats.
        // Its directory's mtime changes whenever anything is added or removed,
        // so an unchanged mtime means the last measurement still holds.
        let knownMtime = lastTrashMtime
        let knownBytes = trashBytes
        let knownReadable = trashReadable

        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let gone = Set(candidates.filter { !fm.fileExists(atPath: $0) })
            let space = DiskSpace.current()
            let mtime = Self.trashMtime()
            let trash: Int64? = (mtime != nil && mtime == knownMtime && knownReadable) ? knownBytes : Scanner.trashSize()
            await MainActor.run {
                self.remove(paths: gone)
                self.disk = space
                self.applyTrash(measured: trash)
                self.lastTrashMtime = mtime
                self.refreshing = false
                self.scheduleDiskRecheck()
            }
        }
    }

    private var refreshing = false
    private var lastTrashMtime: Date?

    private nonisolated static func trashMtime() -> Date? {
        let path = SafetyGuard.trash.path
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    // MARK: - Trash watching

    private var trashWatch: DispatchSourceFileSystemObject?
    private var trashDebounce: DispatchWorkItem?
    private var diskRecheckPending = false

    /// Watches ~/.Trash so emptying the bin updates the gauge and footer at once,
    /// even while DevSweep stays frontmost — app activation alone would miss it.
    /// Fails silently where the Trash is unreachable (sandbox without a grant);
    /// `rescan` calls it again once a folder has been granted.
    private func watchTrash() {
        guard trashWatch == nil else { return }
        let path = SafetyGuard.trash.path
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.trashChanged() }
        source.setCancelHandler { close(fd) }
        source.resume()
        trashWatch = source
    }

    /// Emptying the Trash fires one event per removed item; coalesce the burst.
    private func trashChanged() {
        trashDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshExternalChanges() }
        trashDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// Finder's free-space number (`forImportantUsage`) can trail a big deletion
    /// by a few seconds. One follow-up read catches the settled value.
    private func scheduleDiskRecheck() {
        guard !diskRecheckPending else { return }
        diskRecheckPending = true
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let space = DiskSpace.current()
            await MainActor.run {
                if let space { self.disk = space }
                self.diskRecheckPending = false
            }
        }
    }

    func exclude(_ url: URL) {
        let std = url.standardizedFileURL
        guard !excluded.contains(where: { $0.standardizedFileURL == std }) else { return }
        excluded.append(std)
        persistExclusions()
        rescan()
    }

    func stopExcluding(_ url: URL) {
        excluded.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        persistExclusions()
        rescan()
    }

    private func persistExclusions() {
        UserDefaults.standard.set(excluded.map(\.path), forKey: excludedKey)
    }

    /// Runs a tool's own cleanup. Unlike everything else in DevSweep this frees the
    /// space immediately — `ContentView` confirms that with the user beforehand.
    func runPrune(_ tool: PruneTool) {
        guard !scanning, !cleaning else { return }
        cleaning = true
        cleaningStatus = String(localized: "Running \(tool.title)…", comment: "Status while a prune tool runs. %@ is the tool name.")

        Task.detached(priority: .userInitiated) {
            let message = Scanner.runPrune(tool)
            await MainActor.run {
                self.toolsMessage = message
                self.cleaning = false
                self.cleaningStatus = nil
                self.rescan()
            }
        }
    }
}
