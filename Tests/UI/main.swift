import SwiftUI
import AppKit
import ApplicationServices

// DevSweep's UI test. Run by `Scripts/test.sh --ui`.
//
// The real ContentView, with its real ScanModel, in a real NSWindow — offscreen,
// so it needs no screen-recording or automation permission. It is driven the
// way a person drives it: the toolbar's mode switch is clicked, text is typed
// into the search field, arrow keys and Space are sent as key events, buttons
// are pressed through the accessibility tree (exactly what VoiceOver presses).
// Each state is snapshotted to PNG (light and dark, normal and minimum width)
// so a person can look at what the checks saw.
//
// Fixtures: a folder of fake installers in $HOME, removed at the end. Nothing
// is ever moved to the Trash: the confirm sheet is opened and cancelled.

var failures = 0
var passes = 0
func check(_ ok: Bool, _ what: String) {
    if ok { passes += 1; print("  ok   \(what)") } else { failures += 1; print("  FAIL \(what)") }
}
func section(_ name: String) { print("\n— \(name) —") }

let fm = FileManager.default
let snapshots = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DEVSWEEP_UI_SNAPSHOTS"]
    ?? NSTemporaryDirectory() + "devsweep-ui-\(ProcessInfo.processInfo.processIdentifier)")
try? fm.createDirectory(at: snapshots, withIntermediateDirectories: true)

// Two products of installers, so Large Files has product groups to work with.
let fixture = SafetyGuard.home.appendingPathComponent("devsweep-ui-\(ProcessInfo.processInfo.processIdentifier)")
for name in ["Widget-1.0.0.pkg", "Widget-1.1.0.pkg", "Widget-1.2.0.dmg", "Gadget-3.0.pkg", "Gadget-3.1.pkg"] {
    try? fm.createDirectory(at: fixture, withIntermediateDirectories: true)
    fm.createFile(atPath: fixture.appendingPathComponent(name).path, contents: Data(repeating: 0x44, count: 6_000_000))
}
func cleanup() { try? fm.removeItem(at: fixture) }

// A clean first run: no welcome sheet, the Overview first.
let defaults = UserDefaults.standard
defaults.set(true, forKey: "devsweep.welcomeSeen.v2")
defaults.set(true, forKey: "devsweep.didSizeFirstWindow.v1")
defaults.set("overview", forKey: "audience")
defaults.set(false, forKey: "devsweep.showProtected")

// MARK: - Helpers

@MainActor func wait(_ what: String, timeout: Double = 120, _ cond: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    print("  (timed out waiting for \(what))")
    return false
}

@MainActor func settle(_ seconds: Double = 0.6) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

@MainActor func snapshot(_ window: NSWindow, _ name: String) {
    guard let frame = window.contentView?.superview else { return }
    frame.layoutSubtreeIfNeeded()
    guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
    frame.cacheDisplay(in: frame.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: snapshots.appendingPathComponent("\(name).png"))
}

/// Every view in the window, title bar and toolbar included.
@MainActor func allViews(_ root: NSView) -> [NSView] {
    [root] + root.subviews.flatMap(allViews)
}

struct AXNode {
    let element: AnyObject
    let role: String
    let label: String
    let value: String
    /// What VoiceOver would speak first: the label, or the value of a text.
    var spoken: String { label.isEmpty ? value : label }
}

/// SwiftUI builds its accessibility tree only once an assistive client has
/// asked for it. Asking for the app's windows through the system AX API is
/// what VoiceOver does first; afterwards the in-process tree is complete.
/// Needs the process to be trusted for accessibility (Terminal usually is).
@MainActor func wakeAccessibility() -> Bool {
    let app = AXUIElementCreateApplication(getpid())
    var value: CFTypeRef?
    _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
    return AXIsProcessTrusted()
}

/// The window's accessibility tree, flattened — what VoiceOver walks. SwiftUI's
/// nodes answer the NSAccessibility selectors without declaring the protocol,
/// so they are asked dynamically.
@MainActor func axNodes(_ root: AnyObject, depth: Int = 0) -> [AXNode] {
    guard depth < 60 else { return [] }
    func ask<T>(_ sel: Selector, _ call: () -> T?) -> T? { root.responds(to: sel) ? call() : nil }
    let role = ask(#selector(NSAccessibilityProtocol.accessibilityRole)) { root.accessibilityRole?() ?? nil }?.rawValue ?? ""
    let label = ask(#selector(NSAccessibilityProtocol.accessibilityLabel)) { root.accessibilityLabel?() ?? nil }
        ?? ask(#selector(NSAccessibilityProtocol.accessibilityTitle)) { root.accessibilityTitle?() ?? nil } ?? ""
    let value = ask(#selector(NSAccessibilityProtocol.accessibilityValue)) {
        root.perform(#selector(NSAccessibilityProtocol.accessibilityValue))?.takeUnretainedValue()
    } as? String ?? ""
    let kids = ask(#selector(NSAccessibilityProtocol.accessibilityChildren)) { root.accessibilityChildren?() ?? nil } ?? []
    return [AXNode(element: root, role: role, label: label, value: value)]
        + kids.flatMap { axNodes($0 as AnyObject, depth: depth + 1) }
}

@MainActor func find(_ window: NSWindow, role: NSAccessibility.Role? = nil, label: (String) -> Bool) -> AXNode? {
    axNodes(window).first { (role == nil || $0.role == role!.rawValue) && (label($0.label) || label($0.value)) }
}

@MainActor func press(_ node: AXNode?) -> Bool {
    guard let element = node?.element,
          element.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress)) else { return false }
    return element.accessibilityPerformPress?() ?? false
}

@MainActor func key(_ window: NSWindow, _ characters: String, code: UInt16) {
    for type in [NSEvent.EventType.keyDown, .keyUp] {
        if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        characters: characters, charactersIgnoringModifiers: characters,
                                        isARepeat: false, keyCode: code) {
            window.sendEvent(event)
        }
    }
}

// MARK: - The run

@MainActor func run() async {
    let model = ScanModel()
    let controller = NSHostingController(rootView: ContentView().environmentObject(model))
    controller.sceneBridgingOptions = [.toolbars]
    let window = NSWindow(contentViewController: controller)
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
    window.title = "DevSweep"
    window.appearance = NSAppearance(named: .aqua)
    window.setContentSize(NSSize(width: 1180, height: 800))
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    await settle(1.0)
    let axReady = wakeAccessibility()
    await settle(0.8)
    if !axReady {
        print("  note: this process is not trusted for accessibility; the VoiceOver checks will fail. Grant the terminal Accessibility in System Settings ▸ Privacy & Security.")
    }

    section("Window and toolbar")
    check(window.toolbar != nil, "the window has a toolbar")
    let views = allViews(window.contentView!.superview!)
    let segmented = views.compactMap { $0 as? NSSegmentedControl }.first { $0.segmentCount == Audience.allCases.count }
    check(segmented != nil, "the mode switch is a segmented control with \(Audience.allCases.count) segments")
    let search = views.compactMap { $0 as? FocusReportingSearchField }.first
    check(search != nil, "the search field is a native NSSearchField")
    for name in ["Tools", "Language", "Rescan"] {
        check(find(window) { $0 == name } != nil, "the \(name) control is in the window")
    }
    if model.isSandboxed {
        check(find(window) { $0 == "Folders" } != nil, "the Folders control is in the window")
    }
    if let toolbar = window.toolbar {
        let hidden = toolbar.items.filter { item in !(toolbar.visibleItems ?? []).contains(item) }
        check(hidden.isEmpty, "nothing in the toolbar is pushed into the overflow menu at 1180pt (\(hidden.map(\.itemIdentifier.rawValue)))")
    }

    section("Overview")
    check(model.audience == .overview, "a fresh start opens on the Overview")
    check(search?.isEnabled == false, "search is disabled on the Overview (nothing to search)")
    _ = await wait("the Overview to measure", timeout: 180) { model.breakdown != nil && !model.scanning }
    await settle(1.0)
    check(model.breakdown.map { !$0.slices.isEmpty } == true, "the Overview measured the disk")
    check(find(window) { $0.hasSuffix("available") } != nil, "the free-space headline is readable by VoiceOver")
    check(find(window) { $0 == "What you can clean" } != nil, "the cleanup cards are shown")
    check(find(window) { $0.contains("could be freed") } == nil, "no empty 'could be freed' header on the Overview")
    print("  info categories macOS kept private here: \(model.breakdown?.unmeasured ?? [])")
    if let b = model.breakdown, !b.unmeasured.isEmpty {
        check(find(window) { $0.hasPrefix("Not measured:") } != nil, "the Overview names what macOS kept private (\(b.unmeasured.joined(separator: ", ")))")
    }
    if let b = model.breakdown {
        let sum = b.slices.reduce(0) { $0 + $1.bytes }
        check(abs(sum - b.used) <= b.used / 50, "the categories add up to the used space")
    }
    snapshot(window, "01-overview-light")
    window.appearance = NSAppearance(named: .darkAqua)
    await settle()
    snapshot(window, "02-overview-dark")
    window.appearance = NSAppearance(named: .aqua)

    section("Switching mode from the toolbar")
    if let segmented, let index = Audience.allCases.firstIndex(of: .files) {
        segmented.selectedSegment = index
        _ = segmented.sendAction(segmented.action, to: segmented.target)
    }
    _ = await wait("the mode switch") { model.audience == .files }
    check(model.audience == .files, "clicking Large Files in the toolbar switches mode")
    _ = await wait("the Large Files scan", timeout: 120) { !model.scanning && !model.groups.isEmpty }
    await settle(1.0)
    check(search?.isEnabled == true, "search is enabled in a list mode")
    check(model.groups.contains { $0.name == "installer:widget" }, "the fixture installers form a Widget product")
    check(find(window) { $0.hasPrefix("Widget") && !$0.contains("-") } != nil, "the Widget product heading is on screen")
    snapshot(window, "03-largefiles-light")

    section("Product selection")
    let before = model.selected
    check(press(find(window) { $0 == "Select all in Widget" }), "the Widget heading's checkbox can be pressed")
    await settle(0.3)
    let widgetIDs = Set(model.groups.first { $0.name == "installer:widget" }?.items.map(\.id) ?? [])
    check(widgetIDs.isSubset(of: model.selected) && widgetIDs.count == 3, "one press ticks all three Widget files")
    check(press(find(window) { $0 == "Select all but newest" }), "Select all but newest can be pressed")
    await settle(0.3)
    let newest = fixture.appendingPathComponent("Widget-1.2.0.dmg").path
    check(!model.selected.contains(newest) && model.selected.contains(fixture.appendingPathComponent("Widget-1.0.0.pkg").path),
          "it keeps the newest Widget and ticks the old ones")
    model.clearSelection()
    check(model.selected.isEmpty || model.selected == before.subtracting(widgetIDs), "Clear selection empties it")

    section("Search field")
    if let search {
        window.makeFirstResponder(search)
        await settle(0.2)
        check(model.searchFocused, "focusing the search field is reported (⌘⌫ then edits text)")
        (search.currentEditor() as? NSTextView)?.insertText("Gadget", replacementRange: NSRange(location: NSNotFound, length: 0))
        await settle(0.5)
        check(search.stringValue == "Gadget", "typing reaches the field")
        check(find(window) { $0.hasPrefix("Gadget-3") } != nil, "the matching product stays visible")
        check(find(window) { $0.hasPrefix("Widget-") } == nil, "a product that does not match is hidden")
        snapshot(window, "04-search")
        (search.currentEditor() as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        await settle(0.4)
        check(search.stringValue.isEmpty, "Escape clears the search")
        check(find(window) { $0.hasPrefix("Widget-") } != nil, "clearing the search brings everything back")

        section("Keyboard")
        window.makeFirstResponder(search)
        await settle(0.2)
        (search.currentEditor() as? NSTextView)?.doCommand(by: #selector(NSResponder.moveDown(_:)))
        await settle(0.4)
        check(!model.searchFocused, "Down arrow leaves the search field")
        let firstGroup = model.groups.first { !$0.items.isEmpty && $0.items.first?.tag != .never }
        let firstRow = firstGroup?.items.first
        key(window, " ", code: 49)
        await settle(0.3)
        check(firstRow.map { model.selected.contains($0.id) || model.isSelected($0) } == true,
              "Space ticks the row the cursor is on")
        key(window, String(Character(UnicodeScalar(NSDownArrowFunctionKey)!)), code: 125)
        await settle(0.3)
        key(window, " ", code: 49)
        await settle(0.3)
        check(model.selected.count >= 2, "Down arrow moves the cursor; Space ticks the next row")
        model.clearSelection()

        // QA found the cursor stuck after one screenful (lazy rows could not
        // take focus). At the minimum window height only a few rows show;
        // walk well past them.
        window.setContentSize(NSSize(width: 1180, height: 620))
        await settle(0.5)
        let down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        let rowsInList = model.groups.reduce(0) { $0 + $1.items.count }
        let steps = min(rowsInList - 1, 14)
        for _ in 0..<steps { key(window, down, code: 125); await settle(0.08) }
        key(window, " ", code: 49)
        await settle(0.4)
        let ticked = model.selectedItems.first
        let order = model.groups.flatMap(\.items)
        let position = ticked.flatMap { t in order.firstIndex { $0.id == t.id || $0.children.contains { $0.id == t.id } } } ?? -1
        check(position >= steps, "the cursor keeps moving past the first screenful (ticked row \(position + 1) after \(steps + 1) steps)")
        snapshot(window, "04b-keyboard-deep")
        model.clearSelection()

        // Left on a top-level row folds its group and keeps the cursor in the list.
        key(window, String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)), code: 123)
        await settle(0.4)
        key(window, " ", code: 49)
        await settle(0.3)
        check(!model.selected.isEmpty, "after Left folds a group, the cursor is still on a row Space can tick")
        model.clearSelection()
        model.collapsed.removeAll()
        window.setContentSize(NSSize(width: 1180, height: 800))
        await settle(0.3)
    }

    section("Keep the newest")
    // Tick only Widget's newest build: the sheet must warn, and "Keep the
    // newest" must untick it without ticking the older builds.
    if let widget = model.groups.first(where: { $0.name == "installer:widget" }),
       let newestRow = widget.items.first(where: { $0.tag == .review }) {
        model.toggle(newestRow)
        model.requestTrash()
        _ = await wait("the sheet", timeout: 5) { window.attachedSheet != nil }
        if let sheet = window.attachedSheet {
            await settle(0.5)
            check(find(sheet) { $0.contains("newest") && $0.contains("Widget") } != nil, "the sheet warns that the newest Widget is selected")
            check(press(find(sheet, role: .button) { $0 == "Keep the newest" }), "Keep the newest can be pressed")
            await settle(0.4)
            check(model.selected.isEmpty, "Keep the newest unticks it and ticks nothing else")
            _ = press(find(sheet, role: .button) { $0 == "Cancel" })
            _ = await wait("the sheet to close", timeout: 5) { window.attachedSheet == nil }
        } else {
            check(false, "the sheet opens for a lone newest build")
        }
        model.clearSelection()
    }

    section("Confirmation sheet")
    model.selectAllSafe()
    await settle(0.3)
    check(!model.selected.isEmpty, "Select all safe ticks the old installers")
    model.requestTrash()
    _ = await wait("the sheet", timeout: 5) { window.attachedSheet != nil }
    check(window.attachedSheet != nil, "Move to Trash asks first")
    if let sheet = window.attachedSheet {
        await settle(0.5)
        snapshot(sheet, "05-confirm-sheet")
        check(find(sheet) { $0.hasPrefix("Move") && $0.hasSuffix("to the Trash?") } != nil, "the sheet says what it will do")
        check(press(find(sheet, role: .button) { $0 == "Cancel" }), "Cancel can be pressed")
        _ = await wait("the sheet to close", timeout: 5) { window.attachedSheet == nil }
        check(window.attachedSheet == nil, "Cancel closes the sheet")
        check(fm.fileExists(atPath: fixture.appendingPathComponent("Widget-1.0.0.pkg").path), "cancelling moved nothing")
    }
    model.clearSelection()

    section("Accessibility")
    let nodes = axNodes(window)
    let controls = nodes.filter { [NSAccessibility.Role.button.rawValue, NSAccessibility.Role.checkBox.rawValue,
                                   NSAccessibility.Role.popUpButton.rawValue, NSAccessibility.Role.menuButton.rawValue].contains($0.role) }
    // The window's own close/zoom/minimise widgets are AppKit's, not ours.
    // and so are the scroll bars' parts.
    let unnamed = controls.filter {
        let type = String(describing: Swift.type(of: $0.element))
        return $0.spoken.trimmingCharacters(in: .whitespaces).isEmpty && !type.hasPrefix("_NSTheme") && !type.contains("Scroller")
    }
    check(unnamed.isEmpty, "every control has a name VoiceOver can read (\(unnamed.count) unnamed of \(controls.count))")
    for node in unnamed { print("    unnamed: \(node.role) \(type(of: node.element))") }
    let rowLabels = nodes.filter { $0.label.hasPrefix("Widget-") }
    check(rowLabels.allSatisfy { $0.label.contains(",") }, "each file row reads as one sentence: name, size, tag")
    check(nodes.contains { $0.label.hasPrefix("Widget, 3 installers") && $0.role == NSAccessibility.Role.button.rawValue
                            && ["Expanded", "Collapsed"].contains($0.value) },
          "a product heading reads its name and count, and says whether it is open")

    section("Developer and System Data")
    for mode in [Audience.developer, .everyday] {
        model.setAudience(mode)
        _ = await wait("the \(mode.rawValue) scan", timeout: 180) { !model.scanning }
        await settle(1.0)
        check(model.audience == mode, "\(mode.label) mode loads")
        check(find(window) { $0 == "Tools" } != nil && find(window) { $0 == "Language" } != nil,
              "Tools and Language stay in the window in \(mode.label)")
        snapshot(window, mode == .developer ? "06-developer" : "07-systemdata")
    }

    section("Minimum window size")
    window.setContentSize(NSSize(width: 900, height: 620))
    await settle(0.8)
    snapshot(window, "08-developer-900pt")
    if let toolbar = window.toolbar {
        let visible = toolbar.visibleItems ?? []
        let hidden = toolbar.items.filter { !visible.contains($0) }
        check(hidden.isEmpty, "no toolbar button overflows at the minimum width (\(hidden.count) of \(toolbar.items.count) hidden)")
        check(find(window) { $0 == "Tools" } != nil, "Tools is still reachable at the minimum width")
    }
    window.appearance = NSAppearance(named: .darkAqua)
    model.setAudience(.files)
    _ = await wait("Large Files again", timeout: 120) { !model.scanning }
    await settle(1.0)
    snapshot(window, "09-largefiles-dark-900pt")

    model.setAudience(.overview)
    _ = await wait("back to the Overview", timeout: 180) { !model.scanning }
    cleanup()
    print("\nsnapshots: \(snapshots.path)")
    print("\nUI: \(passes) passed, \(failures) failed")
    exit(failures == 0 ? 0 : 1)
}

NSApplication.shared.setActivationPolicy(.accessory)
Task { @MainActor in await run() }
// A hung run must not leave the fixture behind.
DispatchQueue.main.asyncAfter(deadline: .now() + 900) { cleanup(); print("UI: timed out"); exit(1) }
NSApplication.shared.run()
