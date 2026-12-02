import Foundation
// DevSweep's view-model test. Run by Scripts/test.sh --live after the core
// suite. It compiles ScanModel with the core and drives it the way the window
// does, against this machine's real caches: a fixture row is moved to the Trash
// while the scan is still measuring, must stay gone when the scan finishes, must
// survive a rescan as a Put Back, and must come back when put back. No row other
// than the fixture is ever moved.

var failures = 0
func check(_ ok: Bool, _ msg: String) { print((ok ? "  ok   " : "  FAIL ") + msg); if !ok { failures += 1 } }
let fm = FileManager.default
// ~/.cache is an expanded catalog rule, so a directory inside it becomes a
// child row of "Generic tool cache (~/.cache)" on the next scan.
let fixture = SafetyGuard.home.appendingPathComponent(".cache/devsweep-harness-\(ProcessInfo.processInfo.processIdentifier)")
for i in 0..<40 {
    let f = fixture.appendingPathComponent("d\(i % 4)/f\(i).bin")
    try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
    fm.createFile(atPath: f.path, contents: Data(repeating: 0x42, count: 8192))
}
@MainActor func rowPresent(_ m: ScanModel) -> ScanItem? {
    m.groups.flatMap(\.items).flatMap { [$0] + $0.children }.first { $0.url.path == fixture.path }
}
func waitUntil(_ what: String, timeout: Double, _ cond: @escaping @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await MainActor.run(body: cond) { return true }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    print("  (timed out waiting for \(what))"); return false
}

Task { @MainActor in
    let t0 = Date()
    let model = ScanModel()
    // Fresh installs open on the Overview; this test starts in Developer.
    model.setAudience(.developer)
    _ = await waitUntil("mode switch scan", timeout: 120) { !model.scanning }
    model.rescan()
    check(model.scanning, "scan starts")

    _ = await waitUntil("fixture row to stream in", timeout: 60) { rowPresent(model) != nil }
    let row = rowPresent(model)
    print(String(format: "  info row streamed in at %.1fs, scanning=%@", Date().timeIntervalSince(t0), model.scanning ? "true" : "false"))
    check(row != nil, "fixture row appears while the scan is still running")
    check(model.scanning, "the scan is still running when the row appears")
    guard let row else { exit(1) }

    model.toggle(row)
    check(model.selected.contains(fixture.path), "the row can be ticked mid-scan")
    model.trashSelected()
    check(model.cleaning && model.scanning, "a move runs while the scan continues")
    check(model.cleaningStatus?.hasPrefix("Moving 1 item") == true, "the move has its own status line")
    _ = await waitUntil("move to finish", timeout: 120) { !model.cleaning }
    check(!fm.fileExists(atPath: fixture.path), "the directory went to the Trash mid-scan")
    check(rowPresent(model) == nil, "the row left the list at once")
    check(model.lastReport?.moved == 1, "Put Back is offered for it")
    let stillScanning = model.scanning
    print("  info scan still running after the move: \(stillScanning)")

    _ = await waitUntil("scan to finish", timeout: 180) { !model.scanning }
    print(String(format: "  info scan finished at %.1fs: %@", Date().timeIntervalSince(t0), model.status))
    check(rowPresent(model) == nil, "the trashed row does not come back when the scan finishes")
    check(model.lastReport?.moved == 1, "Put Back survives the scan finishing")
    check(!model.selected.contains(fixture.path), "nothing stale remains selected")

    // The finished scan is remembered: a model created now starts with rows
    // before it has scanned anything, and its first scan says so.
    check(model.lastScanDate.map { abs($0.timeIntervalSinceNow) < 60 } == true, "the scan's time is recorded")
    check(ScanCache.load(audience: .developer) != nil, "the finished scan is written to disk")
    let fresh = ScanModel()
    check(!fresh.groups.isEmpty && !fresh.scanning, "a new model opens with last time's rows before scanning")
    check(fresh.groups.flatMap(\.items).count == model.groups.flatMap(\.items).count, "with the same rows")
    check(rowPresent(fresh) == nil, "and without the row that was trashed")
    check(ScanModel.openingStatus(remembered: fresh.lastScanDate).hasPrefix("Refreshing results from"),
          "its first scan announces a refresh, not a blank measure")

    model.rescan()
    _ = await waitUntil("rescan to finish", timeout: 180) { !model.scanning }
    check(model.lastReport?.moved == 1, "Put Back survives a rescan")

    model.undoLastClean()
    check(model.cleaning, "Put Back runs")
    _ = await waitUntil("put back to finish", timeout: 120) { !model.cleaning }
    check(fm.fileExists(atPath: fixture.appendingPathComponent("d0/f0.bin").path), "Put Back restored the directory with its contents")
    _ = await waitUntil("post-undo rescan to finish", timeout: 180) { !model.scanning }
    check(rowPresent(model) != nil, "the row is offered again after Put Back")

    // Large Files mode: two builds of one installer side by side. The older
    // one must be offered as Safe, the newer one kept, and the breakdown shown.
    let lfDir = SafetyGuard.home.appendingPathComponent("devsweep-harness-lf-\(ProcessInfo.processInfo.processIdentifier)")
    try? fm.createDirectory(at: lfDir, withIntermediateDirectories: true)
    for v in ["1.0.0", "1.1.0"] {
        fm.createFile(atPath: lfDir.appendingPathComponent("Thing-\(v).pkg").path,
                      contents: Data(repeating: 0x43, count: 6_000_000))
    }
    let oldPkg = lfDir.appendingPathComponent("Thing-1.0.0.pkg").path
    let newPkg = lfDir.appendingPathComponent("Thing-1.1.0.pkg").path
    @MainActor func lfRow(_ path: String) -> (group: String, item: ScanItem)? {
        for g in model.groups { if let i = g.items.first(where: { $0.url.path == path }) { return (g.name, i) } }
        return nil
    }
    model.setAudience(.files)
    check(model.audience == .files && model.groups.allSatisfy { FileKind(rawValue: $0.name) != nil || $0.name.hasPrefix("installer:") },
          "switching to Large Files shows no developer rows")
    _ = await waitUntil("Large Files scan to finish", timeout: 240) { !model.scanning }
    print(String(format: "  info Large Files scan finished: %@", model.status))
    check(lfRow(oldPkg)?.group == "installer:thing" && lfRow(oldPkg)?.item.tag == .safe, "the older installer is a Safe row under its product")
    check(lfRow(newPkg)?.group == "installer:thing" && lfRow(newPkg)?.item.tag == .review, "the newest installer sits under the same product, not pre-selected")
    if let product = model.groups.first(where: { $0.name == "installer:thing" }) {
        model.toggle(product)
        check(model.isSelected(product) && model.selected.contains(newPkg), "one click on the product ticks every file of it")
        model.toggle(product)
        check(!model.selected.contains(oldPkg) && !model.selected.contains(newPkg), "a second click unticks them all")
        model.selectSafe(in: product)
        check(model.selected.contains(oldPkg) && !model.selected.contains(newPkg) && model.isPartiallySelected(product),
              "selecting the old builds keeps the newest")
        model.clearSelection()
    } else { check(false, "the product group exists") }
    check(model.status.hasPrefix("Found ") && model.status.contains("leftover"), "the status counts the files found")
    model.selectAllSafe()
    check(model.selected.contains(oldPkg) && !model.selected.contains(newPkg), "Select everything safe picks the old build, not the new one")
    model.clearSelection()
    if let row = lfRow(oldPkg)?.item {
        model.toggle(row)
        model.trashSelected()
        _ = await waitUntil("Large Files move to finish", timeout: 60) { !model.cleaning }
        check(!fm.fileExists(atPath: oldPkg) && lfRow(oldPkg) == nil, "the old build went to the Trash and left the list")
        model.undoLastClean()
        _ = await waitUntil("Large Files put back", timeout: 60) { !model.cleaning }
        check(fm.fileExists(atPath: oldPkg), "Put Back restores it")
        _ = await waitUntil("rescan after put back", timeout: 240) { !model.scanning }
    }
    try? fm.removeItem(at: lfDir)

    // The Overview: measures the disk and summarises the other tabs.
    model.setAudience(.overview)
    check(model.groups.isEmpty, "the Overview lists nothing to delete")
    _ = await waitUntil("Overview to measure", timeout: 240) { !model.scanning }
    if let b = model.breakdown {
        check(!b.slices.isEmpty && b.used > 0 && !b.apps.isEmpty, "the Overview measures categories and apps")
        check(model.breakdownDate.map { abs($0.timeIntervalSinceNow) < 120 } == true, "and records when")
    } else { check(false, "the Overview measures the disk") }
    check(model.summaries[.developer] != nil && model.summaries[.files] != nil, "the Overview knows what the Developer and Large Files tabs found")
    check(ScanCache.loadStorage() != nil, "the measurement is remembered for the next launch")
    model.setAudience(.developer)
    _ = await waitUntil("developer rescan", timeout: 240) { !model.scanning }

    try? fm.removeItem(at: fixture)
    print("\nview model: \(failures == 0 ? "all ok" : "\(failures) failed")")
    exit(failures == 0 ? 0 : 1)
}
// Nothing above may run past this: the fixture must not outlive the test.
Task {
    try? await Task.sleep(nanoseconds: 900_000_000_000)
    try? fm.removeItem(at: fixture)
    try? fm.removeItem(at: SafetyGuard.home.appendingPathComponent("devsweep-harness-lf-\(ProcessInfo.processInfo.processIdentifier)"))
    print("view model: timed out"); exit(1)
}
RunLoop.main.run()
