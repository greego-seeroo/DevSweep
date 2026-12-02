import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject var model: ScanModel

    @State private var expanded: Set<String> = []
    @State private var search = ""
    /// Bumped by ⌘F to put the keyboard in the search field.
    @State private var searchFocusRequest = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// SwiftUI's own spring, or nothing when Reduce Motion is on.
    private var motion: Animation? { reduceMotion ? nil : .snappy(duration: 0.28) }
    /// The row the keyboard cursor is on (arrow keys move it, Space ticks it).
    /// Not the same as ticked: a cursor never selects anything for deletion.
    @State private var cursor: String?
    /// Groups the list has already shown in this mode; see `autoCollapse`.
    @State private var seenGroups: Set<String> = []
    /// The list itself holds keyboard focus; the cursor is a row id inside it.
    /// Moving real focus from row to row breaks as soon as the next row has
    /// not been laid out yet (the list is lazy), so it is never done.
    @FocusState private var listFocused: Bool

    /// Shown once, ever. Bumping the suffix re-shows it after a redesign —
    /// v2: the intro gained the Developer / System Data modes page.
    @AppStorage("devsweep.welcomeSeen.v2") private var welcomeSeen = false
    @State private var launched = false
    @State private var showWelcome = false

    var body: some View {
        VStack(spacing: 0) {
            modeBar
            Divider()
            // The Overview's own disk card replaces the header's numbers.
            if model.audience != .overview {
                header
                Divider()
            }
            content
            Divider()
            footer
        }
        .animation(motion, value: model.audience)
        .animation(motion, value: model.lastReport?.moved)
        // The size it *opens* at is `defaultSize` on the WindowGroup; this is
        // the floor below which the list's size column and badges would clip.
        .frame(minWidth: 900, minHeight: 620)
        .toolbar { toolbarContent }
        .onAppear {
            if !welcomeSeen { showWelcome = true }
            // Always scan on opening, even when last time's rows are already on
            // screen: they are shown so the wait is not blank, not as truth.
            if !launched { launched = true; model.rescan() }
        }
        .sheet(isPresented: $showWelcome) {
            WelcomeView(sandboxed: model.isSandboxed) {
                welcomeSeen = true
                showWelcome = false
                // Hand off straight into granting a folder on the sandbox build,
                // so the story flows into the first useful action.
                if model.isSandboxed && model.needsAccess {
                    model.requestAccess(preferHome: true)
                }
            }
            .interactiveDismissDisabled()
        }
        // Coming back from Finder or a terminal is the moment external deletions
        // become visible — catch up without making the user rescan.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshExternalChanges()
        }
        .onChange(of: model.groups.map(\.name)) { _, names in autoCollapse(names) }
        .onChange(of: model.audience) { _, _ in seenGroups = []; cursor = nil }
        .sheet(isPresented: $model.confirming) { ConfirmSheet(isPresented: $model.confirming) }
        .alert(Text("Cleanup finished", comment: "Alert title after a prune tool (Docker, Homebrew…) has run."),
               isPresented: Binding(
                   get: { model.toolsMessage != nil },
                   set: { if !$0 { model.toolsMessage = nil } })) {
            Button("OK") { model.toolsMessage = nil }
        } message: {
            // The tool's own output, or an already localized summary.
            Text(verbatim: model.toolsMessage ?? "")
        }
        .alert(
            Text(verbatim: model.pendingPrune?.title ?? ""),
            isPresented: Binding(
                get: { model.pendingPrune != nil },
                set: { if !$0 { model.pendingPrune = nil } }),
            presenting: model.pendingPrune
        ) { tool in
            Button("Cancel", role: .cancel) { model.pendingPrune = nil }
            if tool.harmless {
                Button(action: { model.runPrune(tool); model.pendingPrune = nil }) {
                    Text("Run", comment: "Confirms a prune tool that cannot lose anything (unavailable simulators).")
                }
            } else {
                Button(role: .destructive, action: { model.runPrune(tool); model.pendingPrune = nil }) {
                    Text("Free space now", comment: "Confirms a prune tool that deletes outright, bypassing the Trash.")
                }
            }
        } message: { tool in
            Text(verbatim: pruneWarning(for: tool))
        }
        .alert(
            languageAlertTitle,
            isPresented: Binding(
                get: { languageSwitch.pending != nil },
                set: { if !$0 { languageSwitch.pending = nil } }),
            presenting: languageSwitch.pending
        ) { language in
            Button("Cancel", role: .cancel) { languageSwitch.pending = nil }
            Button(action: {
                AppLanguage.apply(language)
                AppLanguage.relaunch()
            }) {
                Text("Relaunch", comment: "Confirms a language change; the app quits and reopens.")
            }
        } message: { _ in
            Text("DevSweep quits and reopens in the new language. Nothing is moved or deleted, and your last scan is kept.",
                 comment: "Explains what happens when the language is changed.")
        }
    }

    @ObservedObject private var languageSwitch = LanguageSwitch.shared

    private var languageAlertTitle: Text {
        switch languageSwitch.pending {
        case .system?, nil:
            return Text("Follow the system language?", comment: "Alert title when the user picks 'System Language'.")
        case let language?:
            return Text("Switch language to \(language.menuTitle)?",
                        comment: "Alert title when the user picks a language. %@ is the language's own name (Deutsch, 日本語…).")
        }
    }

    /// Separate localized paragraphs, joined — never one sentence built from parts.
    private func pruneWarning(for tool: PruneTool) -> String {
        var paragraphs = [tool.detail]
        if let bytes = tool.reclaimable, bytes > 0 {
            paragraphs.append(String(localized: "It reports about \(Fmt.size(bytes)) to reclaim.",
                                     comment: "Prune confirmation, extra paragraph. %@ is a size the tool itself estimated."))
        }
        if !tool.harmless {
            paragraphs.append(String(localized: "This one does not go through the Trash. The space comes back immediately and there is nothing to restore afterwards.",
                                     comment: "Prune confirmation, warning paragraph for tools that delete outright."))
        }
        return paragraphs.joined(separator: "\n\n")
    }

    /// A polyglot machine can produce twenty groups. Open the three biggest and
    /// leave the rest folded, so the first screen is readable rather than complete.
    /// Only groups seen for the first time are decided here: a group the user
    /// opened or folded keeps that state through moves and rescans, and a
    /// group holding ticked rows is never folded away.
    private func autoCollapse(_ names: [String]) {
        let current = Set(names)
        let fresh = current.subtracting(seenGroups)
        seenGroups.formUnion(fresh)
        if names.count > 8 {
            let biggest = Set(model.groups.sorted { $0.totalBytes > $1.totalBytes }.prefix(3).map(\.name))
            model.collapsed.formUnion(fresh.subtracting(biggest))
        }
        model.collapsed.formIntersection(current)
        model.collapsed.subtract(model.groups.filter { model.isSelected($0) || model.isPartiallySelected($0) }.map(\.name))
    }

    // MARK: - Header

    /// One line: what this mode found, the disk, and — only while something is
    /// running — what it is doing. The mode switch, search and Rescan are in
    /// the window toolbar; selection, cleanup tools and the safety filter are
    /// in the menu bar; folders and language are in Settings.
    private var header: some View {
        HStack(alignment: .center, spacing: 18) {
            summaryBlock
            Divider().frame(height: 36)
            DiskGauge(disk: model.disk, selected: model.selectedBytes)
            Spacer(minLength: 12)
            if model.scanning || model.cleaning {
                ProgressView().controlSize(.small)
                // A move in progress is the more urgent thing to show; the scan
                // status comes back the moment it finishes. It takes whatever
                // width is left and never pushes the numbers about.
                Text(verbatim: model.cleaningStatus ?? model.status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.trailing)
                    .frame(idealWidth: 0, maxWidth: 380, alignment: .trailing)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var summaryBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Fmt.size(model.reclaimableBytes))
                .font(.system(.largeTitle, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(motion, value: model.reclaimableBytes)
                .fixedSize()
            ForEach(summaryCaption, id: \.self) { line in
                Text(verbatim: line)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 260, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    /// What the big number means in this mode. The Safe share is on the main
    /// button already, so it is not repeated here.
    private var summaryCaption: [String] {
        switch model.audience {
        case .files:
            var lines = [String(localized: "in large and leftover files",
                                comment: "Caption under the large size in Large Files mode: the number is the user's own big files plus leftovers, not free space.")]
            if model.safeBytes > 0 {
                lines.append(String(localized: "\(Fmt.size(model.safeBytes)) of it is leftovers",
                                    comment: "Second caption in Large Files mode. %@ is the size of old installers and unfinished downloads."))
            }
            return lines
        default:
            return [String(localized: "found that could be cleaned",
                           comment: "Caption under the large size in Developer and System Data modes.")]
        }
    }

    // MARK: - Mode bar

    /// The four tabs, on their own row at the top of the window: the one choice
    /// that decides what the window shows, wide enough to read at a glance, and
    /// out of the toolbar so the toolbar's buttons never overflow at the
    /// minimum window width.
    private var modeBar: some View {
        Picker(selection: Binding(get: { model.audience }, set: { model.setAudience($0) })) {
            ForEach(Audience.allCases, id: \.self) { mode in
                Text(mode.label).tag(mode)
            }
        } label: {
            Text("Mode", comment: "VoiceOver name of the Overview / Developer / System Data / Large Files switch.")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.large)
        .fixedSize()
        // Always clickable: switching mid-scan cancels the scan in flight and
        // starts the new mode's straight after.
        .help(Text("Overview: where your disk space went. Developer: toolchains, caches and build output. System Data: app caches, logs and device backups. Large Files: big files, old installers and unfinished downloads.",
                   comment: "Tooltip on the mode switch. Each mode name must match its tab label."))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            // Always in place, so the toolbar never jumps between tabs; the
            // Overview has nothing to search.
            Group {
                NativeSearchField(
                    text: $search,
                    focusRequest: searchFocusRequest,
                    prompt: String(localized: "Search", comment: "Placeholder and VoiceOver name of the search field."),
                    onFocusChange: { model.searchFocused = $0 },
                    onMoveDown: { focusFirstRow() }
                )
                .frame(minWidth: 160, idealWidth: 200, maxWidth: 240)
                // An invisible button is the standard way to route a shortcut
                // to a focus change; the field cannot carry one itself.
                .background(
                    Button(action: { searchFocusRequest += 1 }) { EmptyView() }
                        .keyboardShortcut("f", modifiers: .command)
                        .opacity(0)
                        .accessibilityHidden(true)
                )
            }
            .disabled(model.audience == .overview)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            // Sandbox build: the folders DevSweep may read.
            if model.isSandboxed {
                Menu {
                    if model.grantedRoots.isEmpty {
                        Text("No folders granted yet")
                    } else {
                        Section("Folders DevSweep can scan") {
                            ForEach(model.grantedRoots, id: \.path) { folder in
                                Menu(SettingsView.short(folder)) {
                                    Button("Reveal in Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                                    }
                                    Button("Remove", role: .destructive) {
                                        model.removeGrant(folder)
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    if !model.homeGranted {
                        Button("Add Home Folder (finds all caches)…") {
                            model.requestAccess(preferHome: true)
                        }
                    }
                    Button("Add Another Folder…") { model.requestAccess() }
                } label: {
                    Label("Folders", systemImage: "folder")
                        .labelStyle(.titleAndIcon)
                }
                // Granting or revoking a folder mid-scan would invalidate the
                // scan in flight; wait it out.
                .disabled(model.scanning)
                .help(Text("Folders DevSweep can scan"))
            }

            Menu {
                Button("Select all safe items") { model.selectAllSafe() }
                    .disabled(model.audience == .overview || model.safeBytes == 0)
                Button("Clear selection") { model.clearSelection() }
                    .disabled(model.selected.isEmpty)
                Divider()
                Button("Expand all groups") { model.collapsed.removeAll() }
                    .disabled(model.audience == .overview)
                Button("Collapse all groups") { model.collapsed = Set(model.groups.map(\.name)) }
                    .disabled(model.audience == .overview)
                Divider()
                Picker(selection: $model.filter) {
                    Text("All", comment: "Safety filter segment: show every row.").tag(SafetyTag?.none)
                    ForEach(SafetyTag.allCases, id: \.self) { tag in
                        Text(tag.label).tag(SafetyTag?.some(tag))
                    }
                } label: {
                    Text("Safety Filter", comment: "Name of the All/Safe/Review/Protected filter (View menu).")
                }
                .disabled(model.audience == .overview)
                Toggle(isOn: $model.showProtected) {
                    Text("Show Protected Items", comment: "View menu toggle: show rows DevSweep never touches (settings, credentials, tools).")
                }
                .disabled(model.audience == .overview)
                Divider()

                // Cleanups only the owning tool can perform. Everything above
                // this line goes to the Trash; nothing below it does.
                if !model.pruneTools.isEmpty {
                    Section("Run a tool's own cleanup") {
                        ForEach(model.pruneTools) { tool in
                            Button { model.pendingPrune = tool } label: { Text(verbatim: tool.menuLabel) }
                        }
                    }
                    // A prune tool deletes outright; not while anything else moves.
                    .disabled(model.audience != .developer || model.scanning || model.cleaning)
                    Divider()
                }
                Button("Exclude a folder from project scanning…") {
                    SettingsView.pickExclusion(model: model)
                }
                Button("Open Trash") {
                    NSWorkspace.shared.open(SafetyGuard.trash)
                }
            } label: {
                Label("Tools", systemImage: "ellipsis.circle")
                    .labelStyle(.titleAndIcon)
            }
            .help(Text("Selection, filters and cleanup tools", comment: "Tooltip on the toolbar Tools menu."))

            // The language switch, as its own button so nobody has to know it
            // is anywhere else. The same list is in View ▸ Language and Settings.
            Menu {
                LanguageMenu(inline: true)
            } label: {
                Label("Language", systemImage: "globe")
                    .labelStyle(.titleAndIcon)
            }
            .help(Text("Switch the language DevSweep runs in. The app relaunches; nothing is moved or deleted.",
                       comment: "Tooltip on the Language button in the header."))
            // A relaunch mid-move would start a second copy while this one is
            // still moving files.
            .disabled(model.cleaning)

            Button {
                model.rescan()
            } label: {
                Label {
                    Text("Rescan")
                } icon: {
                    // Pulses while a scan runs: the toolbar says "busy" even
                    // when the status line is out of view.
                    Image(systemName: "arrow.clockwise")
                        .symbolEffect(.pulse, isActive: model.scanning && !reduceMotion)
                }
                .labelStyle(.titleAndIcon)
            }
            .disabled(model.scanning)
            .help(Text("Scan again (⌘R)", comment: "Tooltip on the toolbar Rescan button."))
        }
    }

    // MARK: - List

    private var query: String {
        search.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// A row matches if its own title, note or path matches — or if one of its
    /// children does, since children are what you actually tick.
    private func matches(_ item: ScanItem) -> Bool {
        guard !query.isEmpty else { return true }
        func hit(_ i: ScanItem) -> Bool {
            i.title.lowercased().contains(query)
                || i.note.lowercased().contains(query)
                || i.url.path.lowercased().contains(query)
        }
        return hit(item) || item.children.contains(where: hit)
    }

    /// The groups as shown: narrowed by the safety filter and the search, and
    /// without Protected rows unless asked for. Protected rows can never be
    /// ticked; showing them by default only made the list longer.
    private var visibleGroups: [ScanGroup] {
        model.groups.compactMap { group in
            var items = group.items
            if let filter = model.filter {
                items = items.filter { $0.tag == filter }
            } else if !model.showProtected {
                items = items.filter { $0.tag != .never }
            }
            if !query.isEmpty {
                let heading = group.title ?? Catalog.groupDisplayName(group.name)
                let groupMatches = group.name.lowercased().contains(query)
                    || heading.lowercased().contains(query)
                if !groupMatches { items = items.filter(matches) }
            }
            return items.isEmpty ? nil : group.with(items: items)
        }
    }

    /// Protected rows the list is hiding right now.
    private var hiddenProtected: Int {
        guard model.filter == nil, !model.showProtected else { return 0 }
        return model.groups.flatMap(\.items).filter { $0.tag == .never }.count
    }

    /// While searching, everything on screen is already a match — folding it away
    /// would just hide the answer.
    private func isCollapsed(_ group: ScanGroup) -> Bool {
        query.isEmpty && model.collapsed.contains(group.name)
    }

    private func toggleCollapsed(_ group: ScanGroup) {
        withAnimation(motion) {
            if model.collapsed.contains(group.name) {
                model.collapsed.remove(group.name)
            } else {
                model.collapsed.insert(group.name)
            }
        }
    }

    /// Changes whenever rows appear or go, so their arrival and departure
    /// can be animated.
    private var listSignature: [String] {
        visibleGroups.map { "\($0.name)|\($0.items.count)|\(isCollapsed($0))" }
    }

    // MARK: Keyboard cursor

    /// Every row the cursor can stand on, top to bottom, with what it is.
    private var visibleRows: [(id: String, item: ScanItem, group: ScanGroup, child: Bool)] {
        var rows: [(id: String, item: ScanItem, group: ScanGroup, child: Bool)] = []
        for group in visibleGroups where !isCollapsed(group) {
            for item in group.items {
                rows.append((item.id, item, group, false))
                if item.isContainer && expanded.contains(item.id) {
                    for child in item.children { rows.append((child.id, child, group, true)) }
                }
            }
        }
        return rows
    }

    private func focusFirstRow() {
        cursor = cursor.flatMap { id in visibleRows.contains { $0.id == id } ? id : nil } ?? visibleRows.first?.id
        listFocused = true
    }

    private func moveCursor(_ direction: MoveCommandDirection, proxy: ScrollViewProxy) {
        let rows = visibleRows
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == cursor }
        switch direction {
        case .up, .down:
            let next: Int
            if let index {
                next = direction == .down ? min(rows.count - 1, index + 1) : max(0, index - 1)
            } else {
                next = 0
            }
            cursor = rows[next].id
            proxy.scrollTo(rows[next].id)
        case .right:
            if let index, rows[index].item.isContainer {
                withAnimation(motion) { _ = expanded.insert(rows[index].id) }
            }
        case .left:
            guard let index else { return }
            let row = rows[index]
            if row.item.isContainer && expanded.contains(row.id) {
                withAnimation(motion) { _ = expanded.remove(row.id) }
            } else if row.child, let parent = row.group.items.first(where: { $0.children.contains { $0.id == row.id } }) {
                withAnimation(motion) { _ = expanded.remove(parent.id) }
                cursor = parent.id
            } else {
                // Fold the group, and keep the cursor on a row that is still
                // there: the next group's first, or the previous group's.
                let groupIDs = Set(row.group.items.map(\.id))
                let after = rows[index...].first { !groupIDs.contains($0.id) && $0.group.name != row.group.name }
                let before = rows[..<index].last { $0.group.name != row.group.name }
                withAnimation(motion) { _ = model.collapsed.insert(row.group.name) }
                cursor = (after ?? before)?.id
                if let cursor { proxy.scrollTo(cursor) }
            }
        @unknown default:
            break
        }
    }

    private func toggleFocusedRow() -> KeyPress.Result {
        guard let id = cursor, let row = visibleRows.first(where: { $0.id == id }) else { return .ignored }
        model.toggle(row.item)      // does nothing for rows that cannot be ticked
        return .handled
    }

    @ViewBuilder
    private var content: some View {
        if let report = model.lastReport, report.moved > 0 || !report.failures.isEmpty {
            ReportBanner(report: report,
                         busy: model.scanning || model.cleaning,
                         putBack: { model.undoLastClean() },
                         dismiss: { withAnimation(motion) { model.lastReport = nil } })
                .transition(.move(edge: .top).combined(with: .opacity))
        }

        // Only subfolders granted: results are partial. Nudge toward the home
        // folder, which is the one grant that surfaces every developer cache.
        if model.isSandboxed && !model.homeGranted && !model.groups.isEmpty {
            HomeGrantBanner(audience: model.audience) { model.requestAccess(preferHome: true) }
        }

        // The first scan has nothing to show yet. Without this the empty `groups`
        // would fall through to NoMatches and claim nothing matches an empty search.
        if model.needsAccess && model.groups.isEmpty && !model.scanning {
            GrantAccess(followup: false, audience: model.audience) { model.requestAccess(preferHome: true) }
        } else if model.audience == .overview {
            if model.isSandboxed && !model.homeGranted {
                // Without the home folder the dashboard would file everything
                // it cannot see under System Data.
                HomeGrantBanner(audience: model.audience) { model.requestAccess(preferHome: true) }
            }
            OverviewView()
                .transition(.opacity)
        } else if model.groups.isEmpty && model.scanning {
            Scanning(status: model.status, audience: model.audience)
        } else if model.groups.isEmpty && model.isSandboxed && !model.homeGranted && model.audience != .files {
            // Something was granted, but no caches were found because the home
            // folder — where the caches live — is not among the granted folders.
            GrantAccess(followup: true, audience: model.audience) { model.requestAccess(preferHome: true) }
        } else if model.groups.isEmpty {
            ContentUnavailableViewCompat(audience: model.audience)
        } else if visibleGroups.isEmpty && hiddenProtected == 0 {
            NoMatches(query: search, filter: model.filter, audience: model.audience)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        if let filter = model.filter, query.isEmpty {
                            TagExplainer(tag: filter, audience: model.audience)
                        }
                        ForEach(visibleGroups) { group in
                            Section {
                                if !isCollapsed(group) {
                                    ForEach(group.items) { item in
                                        VStack(spacing: 0) {
                                            ItemRow(item: item, expanded: $expanded, maxBytes: maxBytes,
                                                    cursor: $cursor, focusList: { listFocused = true })
                                            Divider().padding(.leading, 20)
                                        }
                                        // Rows fade in as a scan finds them and
                                        // slide away when they go to the Trash.
                                        .transition(.opacity.combined(with: .move(edge: .leading)))
                                    }
                                }
                            } header: {
                                GroupHeader(group: group, collapsed: isCollapsed(group)) {
                                    toggleCollapsed(group)
                                }
                            }
                        }
                        protectedToggle
                    }
                    .padding(.bottom, 12)
                    .animation(motion, value: listSignature)
                    .animation(motion, value: expanded)
                    // Arrow keys are taken here, before the scroll view can
                    // turn them into scrolling: Up/Down move the cursor,
                    // Right/Left open and fold, Space ticks.
                    // The list is one focus target; arrow keys move the cursor.
                    .focusable()
                    .focusEffectDisabled()
                    .focused($listFocused)
                    .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                        guard listFocused else { return .ignored }
                        if cursor == nil { cursor = visibleRows.first?.id; return .handled }
                        switch press.key {
                        case .upArrow: moveCursor(.up, proxy: proxy)
                        case .downArrow: moveCursor(.down, proxy: proxy)
                        case .leftArrow: moveCursor(.left, proxy: proxy)
                        default: moveCursor(.right, proxy: proxy)
                        }
                        return .handled
                    }
                    .onKeyPress(.space) { toggleFocusedRow() }
                }
            }
        }
    }

    /// Protected rows are hidden by default; this brings them back.
    @ViewBuilder
    private var protectedToggle: some View {
        if model.filter == nil {
            let hidden = hiddenProtected
            if hidden > 0 || model.showProtected {
                HStack {
                    Button {
                        withAnimation(motion) { model.showProtected.toggle() }
                    } label: {
                        if model.showProtected {
                            Text("Hide protected items", comment: "Button at the end of the list when protected rows are shown.")
                        } else {
                            Text("Show \(hidden) protected items DevSweep won't touch",
                                 comment: "Button at the end of the list. Protected rows (settings, credentials, tools) are hidden by default; %lld is how many.")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
            }
        }
    }

    private var maxBytes: Int64 {
        max(1, model.groups.flatMap(\.items).map(\.totalBytes).max() ?? 1)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 14) {
            Image(systemName: model.trashBytes > 0 ? "trash" : "arrow.uturn.backward.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            if model.trashBytes > 0 && !model.trashReadable {
                Text("DevSweep moved \(Fmt.size(model.trashBytes)) to the Trash. Your disk gets it back when you empty the Trash.",
                     comment: "Footer when macOS does not let DevSweep look inside the Trash. %@ is what DevSweep itself moved there.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Trash") {
                    NSWorkspace.shared.open(SafetyGuard.trash)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            } else if model.trashBytes > 0 {
                Text("The Trash holds \(Fmt.size(model.trashBytes)). Your disk does not get that space back until you empty it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Trash") {
                    NSWorkspace.shared.open(SafetyGuard.trash)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            } else {
                Text("Everything is moved to the Trash, never deleted outright. Nothing is gone until you empty it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            // The Overview lists nothing to tick; its cards lead to the tabs that do.
            if model.audience != .overview {
                if !model.selected.isEmpty {
                    Button(action: model.clearSelection) { Text("Clear", comment: "Footer button: clears the selection.") }
                        .buttonStyle(.bordered)
                        .fixedSize()
                }

                // One button carries the whole flow: first click selects
                // everything safe, second click asks to confirm. It has no Return
                // shortcut: Return in the search field must never tick files. The
                // keyboard path is Edit ▸ Select All Safe Items (⇧⌘A), then
                // Clean ▸ Move to Trash… (⌘⌫).
                Button {
                    if model.selected.isEmpty {
                        model.selectAllSafe()
                    } else {
                        model.requestTrash()
                    }
                } label: {
                    Text(verbatim: mainButtonTitle)
                        .contentTransition(.numericText())
                        .frame(minWidth: 240)
                }
                .animation(motion, value: mainButtonTitle)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .fixedSize()
                // Cleaning while a scan runs is fine — rows are real the moment
                // they appear. Only one move at a time, though.
                .disabled(model.cleaning || (model.selected.isEmpty && model.safeBytes == 0))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var mainButtonTitle: String {
        if !model.selected.isEmpty {
            let n = model.selectedItems.count
            return String(localized: "Move \(n) items to Trash — \(Fmt.size(model.selectedBytes))",
                          comment: "Main button. %1$lld is the number of selected items, %2$@ their total size.")
        }
        if model.safeBytes > 0 {
            if model.audience == .files {
                return String(localized: "Select old installers & broken downloads — \(Fmt.size(model.safeBytes))",
                              comment: "Main button in Large Files mode when nothing is selected. Safe rows there are older installer versions and unfinished downloads. %@ is their total size.")
            }
            return String(localized: "Select everything safe — \(Fmt.size(model.safeBytes))",
                          comment: "Main button when nothing is selected yet. %@ is the total size of the Safe items.")
        }
        return String(localized: "Nothing to clean", comment: "Main button when the scan found nothing removable; disabled.")
    }

}

// MARK: - Rows

/// The state of the boot volume. The green segment is what the current selection
/// would give back — *after* you empty the Trash, which is why the caption says
/// so. Moving a file to the Trash frees nothing on its own.
private struct DiskGauge: View {
    let disk: DiskSpace?
    let selected: Int64
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The width of the bar itself; the caption may be wider.
    private let width: CGFloat = 200

    var body: some View {
        if let disk, disk.total > 0 {
            let low = runningLow(disk)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    // Low space is said with a symbol as well as a colour.
                    if low {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Palette.warning)
                    }
                    Text(Fmt.size(disk.free))
                        .font(.body.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(low ? Palette.warning : Color.primary)
                    Text("free of \(Fmt.size(disk.total))",
                         comment: "Follows the free-space figure in the disk gauge, read as '<free size> free of <total size>'. %@ is the disk's total size.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .fixedSize()

                bar(disk)

                Text(verbatim: caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minWidth: width, alignment: .leading)
            .help(Text("\(Fmt.size(disk.used)) used, \(Fmt.size(disk.free)) free.",
                       comment: "Tooltip on the disk gauge. %1$@ used size, %2$@ free size."))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Disk space", comment: "Accessibility label of the disk gauge."))
            .accessibilityValue(Text("\(Fmt.size(disk.free)) free of \(Fmt.size(disk.total)). \(caption)",
                                     comment: "Accessibility value of the disk gauge. %1$@ free size, %2$@ total size, %3$@ the gauge caption.")
                + (low ? Text(verbatim: " ") + Text("Running low on space.", comment: "Appended to the disk gauge's VoiceOver value when under 10% of the disk is free.")
                       : Text(verbatim: "")))
        }
    }

    private func runningLow(_ disk: DiskSpace) -> Bool {
        Double(disk.free) / Double(disk.total) < 0.10
    }

    /// used ▸ [what you have ticked] ▸ free
    private func bar(_ disk: DiskSpace) -> some View {
        let total = Double(disk.total)
        let ticked = min(Double(selected), Double(disk.used))
        let plainUsed = max(0, Double(disk.used) - ticked)

        return HStack(spacing: ticked > 0 ? 2 : 0) {
            Rectangle()
                .fill(Color.primary.opacity(0.35))
                .frame(width: width * plainUsed / total)
            Rectangle()
                .fill(Palette.safe)
                .frame(width: width * ticked / total)
            Rectangle()
                .fill(Color.primary.opacity(0.08))
        }
        .frame(width: width, height: 10)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.25)))
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: selected)
    }

    private var caption: String {
        if selected > 0 {
            return String(localized: "\(Fmt.size(selected)) selected — freed once emptied",
                          comment: "Disk gauge caption. %@ is the size of the selection; it is freed only when the Trash is emptied.")
        }
        return String(localized: "\(Fmt.size(disk?.used ?? 0)) used", comment: "Disk gauge caption. %@ is the used size of the disk.")
    }
}

/// Colours that keep 4.5:1 against the window in light mode and stay vivid in
/// dark mode — the plain system green and orange are too pale on white.
enum Palette {
    static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
                .map { $0 == .darkAqua || $0 == .accessibilityHighContrastDarkAqua } == true ? dark : light
        })
    }
    static let safe = adaptive(light: NSColor(srgbRed: 0x1E / 255, green: 0x7B / 255, blue: 0x34 / 255, alpha: 1), dark: .systemGreen)
    static let warning = adaptive(light: NSColor(srgbRed: 0xA3 / 255, green: 0x52 / 255, blue: 0x00 / 255, alpha: 1), dark: .systemOrange)
}

private struct GroupHeader: View {
    @EnvironmentObject var model: ScanModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let group: ScanGroup
    let collapsed: Bool
    let toggle: () -> Void

    private var heading: String { group.title ?? Catalog.groupDisplayName(group.name) }
    /// A product's installers: the heading is a name found on disk, so it
    /// keeps its own case instead of the uppercase category style.
    private var isProduct: Bool { group.title != nil }
    private var selectable: Bool { !model.leaves(of: group).isEmpty }
    private var hasOlder: Bool { group.items.contains { $0.tag == .safe } && group.items.contains { $0.tag == .review } }

    var body: some View {
        HStack(spacing: 8) {
            // One click ticks every removable row in the group.
            if selectable {
                CheckBox(on: model.isSelected(group), partial: model.isPartiallySelected(group)) {
                    model.toggle(group)
                }
                .accessibilityLabel(Text("Select all in \(heading)", comment: "Accessibility label of a group heading's checkbox. %@ is the group name."))
                .accessibilityValue(model.isSelected(group)
                    ? Text("Selected", comment: "Checkbox state.")
                    : model.isPartiallySelected(group)
                        ? Text("Partly selected", comment: "Checkbox state.")
                        : Text("Not selected", comment: "Checkbox state."))
                .help(Text("Select every item in this group", comment: "Tooltip on a group heading's checkbox."))
            }

            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: collapsed)
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    if isProduct {
                        Image(systemName: "shippingbox.fill")
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: heading)
                                .font(.headline)
                                .foregroundStyle(.primary)
                            if let subtitle = group.subtitle {
                                Text(verbatim: subtitle)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text(verbatim: heading)
                            .textCase(.uppercase)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .tracking(0.4)
                        Text(group.items.count, format: .number)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(collapsed
                ? Text("Collapsed", comment: "Accessibility value of a folded group heading.")
                : Text("Expanded", comment: "Accessibility value of an open group heading."))
            .accessibilityHint(Text("Shows or hides the items in this group.", comment: "Accessibility hint on a group heading."))

            // A product with several builds: tick the old ones, keep the newest.
            if isProduct && hasOlder {
                Button {
                    model.selectSafe(in: group)
                } label: {
                    Text("Select all but newest", comment: "Button on a product heading in Large Files: ticks every installer of the product except the newest version.")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help(Text("Ticks every older build of this product and leaves the newest alone.", comment: "Tooltip on 'Select all but newest'."))
            }

            Text(Fmt.size(group.totalBytes))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, isProduct ? 9 : 7)
        // Solid, not a material: the heading stays pinned while rows scroll
        // under it, and they must not show through.
        .background(
            Color(nsColor: .windowBackgroundColor)
                .overlay(Color.primary.opacity(0.045))
        )
        .overlay(alignment: .bottom) { Divider() }
        // The same choices without aiming at the checkbox, and for VoiceOver.
        .contextMenu {
            if selectable {
                Button { model.toggle(group) } label: {
                    model.isSelected(group)
                        ? Text("Deselect all in this group", comment: "Group heading context menu: unticks every row of the group.")
                        : Text("Select all in this group", comment: "Group heading context menu and VoiceOver action: ticks every row of the group.")
                }
            }
            if isProduct && hasOlder {
                Button { model.selectSafe(in: group) } label: {
                    Text("Select all but newest", comment: "Button on a product heading in Large Files: ticks every installer of the product except the newest version.")
                }
            }
        }
        .accessibilityActions {
            if isProduct && hasOlder {
                Button { model.selectSafe(in: group) } label: {
                    Text("Select all but newest", comment: "Button on a product heading in Large Files: ticks every installer of the product except the newest version.")
                }
            }
        }
    }
}

/// Empty state for the two ways of narrowing the list. With no search text the
/// culprit is the tag filter, and “Nothing matches ‘’” would just look broken.
private struct NoMatches: View {
    let query: String
    let filter: SafetyTag?
    let audience: Audience

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: searching ? "magnifyingglass" : "line.3.horizontal.decrease.circle")
                .font(.system(size: 30))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            if searching {
                Text("Nothing matches “\(query)”.").font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Group {
                    if audience == .files {
                        Text("Try a file name or a folder.", comment: "No-match hint in Large Files mode.")
                    } else if audience == .everyday {
                        Text("Try an app name or a path.", comment: "No-match hint in System Data mode.")
                    } else {
                        Text("Try a tool name or a path.", comment: "No-match hint in Developer mode.")
                    }
                }
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if filter != nil {
                    Text("The Safety Filter in the Tools menu may also be hiding rows.",
                         comment: "No-match hint when a safety filter is active. 'Safety Filter' must match the menu item.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Group {
                    switch filter {
                    case .safe?:
                        Text("Nothing here is tagged Safe.", comment: "Empty state for the Safe filter. 'Safe' must match the badge.")
                    case .review?:
                        Text("Nothing here is tagged Review.", comment: "Empty state for the Review filter. 'Review' must match the badge.")
                    case .never?:
                        Text("Nothing here is tagged Protected.", comment: "Empty state for the Protected filter. 'Protected' must match the badge.")
                    case nil:
                        Text("Nothing matches the current filter.", comment: "Empty state fallback.")
                    }
                }
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                Text("Pick another tag, or All, under Tools ▸ Safety Filter.",
                     comment: "Empty-state hint when the safety filter hides everything. 'Tools' is the toolbar menu; 'Safety Filter' must match its menu item.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

private struct ItemRow: View {
    @EnvironmentObject var model: ScanModel
    let item: ScanItem
    @Binding var expanded: Set<String>
    let maxBytes: Int64
    @Binding var cursor: String?
    /// Gives the list keyboard focus, so arrows and Space work after a click.
    let focusList: () -> Void

    @State private var hovered: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isExpanded: Bool { expanded.contains(item.id) }

    var body: some View {
        VStack(spacing: 0) {
            row(for: item, indent: 0, isParent: item.isContainer)

            if item.isContainer && isExpanded {
                ForEach(item.children) { child in
                    row(for: child, indent: 30, isParent: false)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    @ViewBuilder
    private func row(for entry: ScanItem, indent: CGFloat, isParent: Bool) -> some View {
        let locked = entry.tag == .never || entry.deletableLeaves.isEmpty
        let focused = cursor == entry.id

        HStack(spacing: 10) {
            Color.clear.frame(width: indent, height: 1)

            if locked {
                Image(systemName: "lock.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
            } else {
                CheckBox(
                    on: model.isSelected(entry),
                    partial: model.isPartiallySelected(entry)
                ) { model.toggle(entry) }
                    .focusable(false)
            }

            if isParent {
                Button {
                    toggleExpanded(entry)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: isExpanded)
                        .frame(width: 12)
                        // A 12pt chevron is a fiddly target. Pad the hit area out
                        // to ~28pt and pull the layout back in, same trick as the
                        // checkbox — the row looks identical, the click doesn't miss.
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(-8)
                .focusable(false)
            } else if indent == 0 {
                Color.clear.frame(width: 12, height: 1)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(indent > 0 ? .callout : .body)
                    .foregroundStyle(locked ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                if !entry.note.isEmpty {
                    Text(entry.note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isParent && !isExpanded {
                    Text("\(entry.children.count) items", comment: "Under a collapsed container row: how many child rows it holds.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SizeBar(bytes: entry.totalBytes, maxBytes: maxBytes, tag: entry.tag)

            Text(Fmt.size(entry.totalBytes))
                .font(.body.monospacedDigit())
                .foregroundStyle(locked ? .secondary : .primary)
                .frame(width: 84, alignment: .trailing)

            TagBadge(tag: entry.tag)
                .opacity(indent > 0 ? 0 : 1)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, indent > 0 ? 5 : 9)
        .background(hovered == entry.id ? Color.primary.opacity(0.06) : .clear)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered == entry.id)
        // The keyboard cursor: an outline, never a fill — a fill would read as
        // "ticked for deletion".
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color.accentColor, lineWidth: 2)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .opacity(focused ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: focused)
        )
        .contentShape(Rectangle())
        .id(entry.id)
        .onHover { inside in hovered = inside ? entry.id : (hovered == entry.id ? nil : hovered) }
        // Clicking anywhere on the row toggles it. The checkbox and chevron are
        // buttons, so they consume their own clicks before this fires.
        .onTapGesture {
            cursor = entry.id
            focusList()
            if !locked { model.toggle(entry) }
        }
        .contextMenu {
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([entry.url])
            }
            Button("Copy path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.url.path, forType: .string)
            }
        }
        .help(entry.url.path.replacingOccurrences(of: SafetyGuard.home.path, with: "~"))
        // One VoiceOver stop per row: name, size and tag, whether it is ticked,
        // and the note as the hint. Ticking and folding are actions on it.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(entry, isParent: isParent))
        .accessibilityValue(locked
            ? (entry.tag == .never
                ? Text("Protected, cannot be selected", comment: "VoiceOver value of a Protected row.")
                : Text("Cannot be selected", comment: "VoiceOver value of a row with nothing removable."))
            : checkboxState(for: entry))
        .accessibilityHint(Text(verbatim: entry.note.isEmpty
            ? entry.url.path.replacingOccurrences(of: SafetyGuard.home.path, with: "~")
            : entry.note))
        .accessibilityAddTraits(locked ? [] : .isToggle)
        .accessibilityAction { if !locked { model.toggle(entry) } }
        .accessibilityActions {
            if isParent {
                Button { toggleExpanded(entry) } label: {
                    isExpanded
                        ? Text("Collapse", comment: "VoiceOver action on a container row: hides its child rows.")
                        : Text("Expand", comment: "VoiceOver action on a container row: shows its child rows.")
                }
            }
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([entry.url])
            }
        }
    }

    private func toggleExpanded(_ entry: ScanItem) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
            if expanded.contains(entry.id) { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
        }
    }

    private func accessibilityLabel(_ entry: ScanItem, isParent: Bool) -> Text {
        if isParent {
            return Text("\(entry.title), \(Fmt.size(entry.totalBytes)), \(entry.tag.label), \(entry.children.count) items",
                        comment: "VoiceOver label of a container row: %1$@ title, %2$@ size, %3$@ safety tag, %4$lld number of child rows.")
        }
        return Text("\(entry.title), \(Fmt.size(entry.totalBytes)), \(entry.tag.label)",
                    comment: "VoiceOver label of a row: %1$@ title, %2$@ size, %3$@ safety tag.")
    }

    private func checkboxState(for entry: ScanItem) -> Text {
        if model.isSelected(entry) {
            return Text("selected", comment: "Accessibility value of a ticked checkbox.")
        }
        if model.isPartiallySelected(entry) {
            return Text("partially selected", comment: "Accessibility value of a container whose children are partly ticked.")
        }
        return Text("not selected", comment: "Accessibility value of an unticked checkbox.")
    }
}

private struct CheckBox: View {
    let on: Bool
    let partial: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ZStack {
                // An unchecked box is drawn with a transparent fill. A shape filled
                // with a clear colour rasterises to zero alpha and is not hit-tested,
                // which would leave only the 1pt border clickable — hence the
                // contentShape below, which gives the whole square a hit area.
                RoundedRectangle(cornerRadius: 4)
                    .fill(on || partial ? Color.accentColor : Color.clear)
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(on || partial ? Color.accentColor : Color.primary.opacity(0.5),
                                  lineWidth: 1.5)
                if on {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(.white)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else if partial {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(.white)
                        .frame(width: 8, height: 2)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: on)
            .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: partial)
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
            .padding(4)             // a forgiving target without changing the drawn size
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(-4)
    }
}

private struct SizeBar: View {
    let bytes: Int64
    let maxBytes: Int64
    let tag: SafetyTag

    var body: some View {
        let ratio = min(1, max(0, Double(bytes) / Double(maxBytes)))
        ZStack(alignment: .leading) {
            Capsule().fill(Color.secondary.opacity(0.12))
            Capsule().fill(color).frame(width: max(2, 90 * ratio))
        }
        .frame(width: 90, height: 5)
        // Decorative: the size it visualises sits right beside it as text.
        .accessibilityHidden(true)
    }

    private var color: Color {
        switch tag {
        case .safe: return Palette.safe
        case .review: return Palette.warning
        case .never: return .secondary.opacity(0.5)
        }
    }
}

/// Safe / Review / Protected. The words are in the primary text colour, so
/// they read at full contrast; the icon's shape, not just its colour, tells
/// the three apart.
struct TagBadge: View {
    let tag: SafetyTag

    var body: some View {
        Label {
            Text(verbatim: tag.label)
        } icon: {
            Image(systemName: icon)
                .foregroundStyle(tint)
        }
        .labelStyle(.titleAndIcon)
        .font(.caption.weight(.semibold))
        .foregroundStyle(.primary)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(tint.opacity(0.16)))
        // A floor, not a cap, so the size column stays aligned and a longer
        // word in another language still fits.
        .fixedSize()
        .frame(minWidth: 96, alignment: .leading)
    }

    private var icon: String {
        switch tag {
        case .safe: return "checkmark.circle.fill"
        case .review: return "exclamationmark.triangle.fill"
        case .never: return "lock.fill"
        }
    }

    private var tint: Color {
        switch tag {
        case .safe: return Palette.safe
        case .review: return Palette.warning
        case .never: return .secondary
        }
    }
}

private struct TagExplainer: View {
    let tag: SafetyTag
    let audience: Audience

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            TagBadge(tag: tag)
            VStack(alignment: .leading, spacing: 2) {
                Text(tag.headline).font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text(tag.blurb(for: audience)).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

private struct ReportBanner: View {
    let report: Scanner.DeleteReport
    /// True while a scan or another move is running; Put Back waits for it.
    let busy: Bool
    let putBack: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: report.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(report.failures.isEmpty ? Palette.safe : Palette.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Moved \(report.moved) items to the Trash — \(Fmt.size(report.freed)) recoverable until you empty it.",
                     comment: "Banner after a move. %1$lld is the number of items, %2$@ their size.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if !report.failures.isEmpty {
                    Text("\(report.failures.count) could not be moved: \(report.failures.prefix(2).map { $0.url.lastPathComponent }.formatted(.list(type: .and, width: .narrow)))",
                         comment: "Banner line for failed moves. %1$lld is the number of failures, %2$@ up to two folder names.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            // The one undo: everything the report moved goes back where it was.
            if report.moved > 0 {
                Button(action: putBack) {
                    Label {
                        Text("Put Back", comment: "Banner link: the one undo — restores everything the last cleanup moved.")
                    } icon: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(busy)
                    .help(Text("Restores every item from this cleanup to where it came from.", comment: "Tooltip on Put Back."))
            }
            Button("Open Trash") {
                NSWorkspace.shared.open(SafetyGuard.trash)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel(Text("Dismiss"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(Palette.safe.opacity(0.08))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(report.failures.isEmpty
            ? Text("Cleanup finished", comment: "Alert title after a prune tool (Docker, Homebrew…) has run.")
            : Text("Cleanup finished with problems", comment: "VoiceOver name of the banner after a move where some items could not be moved."))
    }
}

/// A standing recommendation shown when only specific folders were granted. The
/// results on screen are real but partial — most developer caches live under the
/// home folder, so adding it is the single step that surfaces everything.
private struct HomeGrantBanner: View {
    let audience: Audience
    let addHome: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lightbulb.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Add your Home folder for a complete scan")
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Group {
                    switch audience {
                    case .developer:
                        Text("You've granted specific folders, so this list is partial. Most caches — Xcode, npm, Gradle, and the rest — live under your Home folder.")
                    case .overview:
                        Text("Without your Home folder, DevSweep cannot see your files and apps' data, so most of the disk shows up as System Data.",
                             comment: "Overview banner when only some folders were granted.")
                    default:
                        Text("You've granted specific folders, so this list only covers those. Your Downloads, Documents and app data live under your Home folder.",
                             comment: "Banner in System Data and Large Files modes when only some folders were granted.")
                    }
                }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(action: addHome) {
                Label("Add Home Folder", systemImage: "folder.badge.plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(Color.accentColor.opacity(0.08))
        .accessibilityElement(children: .contain)
    }
}

/// Shown while the very first scan is running, when there is not yet a single row
/// to put on screen. Later scans keep the previous list visible and rely on the
/// small spinner in the header instead.
private struct Scanning: View {
    let status: String
    let audience: Audience

    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.large)
            Text(status)
                .font(.headline)
                .contentTransition(.opacity)
                .fixedSize(horizontal: false, vertical: true)
            Group {
                if audience == .files {
                    Text("Looking through your folders for big files, old installers and unfinished downloads.",
                         comment: "First-scan text in Large Files mode.")
                } else if audience == .everyday {
                    Text("Measuring app caches, logs and device backups. This usually takes a few seconds.",
                         comment: "First-scan text in System Data mode.")
                } else {
                    Text("Measuring your caches and walking your projects. This usually takes a few seconds.")
                }
            }
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.default, value: status)
    }
}

/// Shown in the App Store (sandboxed) build before any folder has been granted.
/// A sandboxed app can only read what the user explicitly hands over, so the very
/// first thing DevSweep needs is permission to look at a folder.
private struct GrantAccess: View {
    /// false: the first-run screen, nothing granted yet.
    /// true: folders were granted but held no caches — nudge toward the home folder.
    let followup: Bool
    let audience: Audience
    let grant: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: followup ? "folder.badge.plus" : "folder.badge.questionmark")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Group {
                if followup {
                    Text("No caches in the folders you added", comment: "Empty state title when granted folders held no caches.")
                } else {
                    Text("Grant a folder to scan", comment: "First-run title in the App Store build: no folder granted yet.")
                }
            }
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Group {
                if followup && audience == .everyday {
                    Text("App caches, logs and iPhone backups live in the Library inside your **Home folder**. Add it to let DevSweep find them — you can still remove it later.",
                         comment: "Empty state in System Data mode when granted folders held no caches. Markdown bold.")
                } else if followup {
                    Text("Developer caches live under your **Home folder** (Xcode, npm, Gradle, and the rest). Add it to let DevSweep find them — you can still remove it later.",
                         comment: "Empty state text when granted folders held no caches. Markdown bold; tool names stay.")
                } else {
                    Text("DevSweep only looks where you let it. Choose your **Home folder** to cover every cache, or a single project or cache directory to keep it narrow. You can add or remove folders any time.",
                         comment: "First-run text in the App Store build. Markdown bold.")
                }
            }
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 440)
            Button(action: grant) {
                Label {
                    if followup {
                        Text("Add Home Folder…", comment: "Button that opens the folder picker on the home folder.")
                    } else {
                        Text("Choose Folder…", comment: "Button that opens the folder picker.")
                    }
                } icon: {
                    Image(systemName: "folder")
                }
                .padding(.horizontal, 6)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .padding(.top, 2)
            Text("Nothing is read or deleted until you pick a folder.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ContentUnavailableViewCompat: View {
    let audience: Audience

    var body: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "internaldrive")
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text("Nothing found to clean.").font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Group {
                if audience == .files {
                    Text("No large files, old installers or unfinished downloads in the folders DevSweep can see.",
                         comment: "Empty state in Large Files mode.")
                } else {
                    Text("Either your caches are already empty, or DevSweep could not read them.")
                }
            }
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Confirmation

private struct ConfirmSheet: View {
    @EnvironmentObject var model: ScanModel
    @Binding var isPresented: Bool

    var body: some View {
        let items = model.selectedItems
        let review = items.filter { $0.tag == .review }
        let ticked = Set(items.map(\.id))
        // Products whose newest installer is about to go too.
        let newestTicked = model.groups.filter { group in
            group.title != nil
                && group.items.contains { $0.tag == .safe }
                && group.items.contains { $0.tag == .review && ticked.contains($0.id) }
        }

        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Move \(items.count) items to the Trash?", comment: "Confirmation sheet title. %lld is the number of selected items.")
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text("\(Fmt.size(model.selectedBytes)) will be freed once you empty the Trash. Until then everything below is recoverable.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)

            if !review.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Palette.warning)
                        .accessibilityHidden(true)
                    Group {
                        if model.audience == .files {
                            Text("\(review.count) of these are tagged **Review**: your own files. Nothing re-creates them; once the Trash is emptied they are gone.",
                                 comment: "Confirmation sheet warning in Large Files mode. %lld is the number of Review items; the bold word must match the Review badge.")
                        } else {
                            Text("\(review.count) of these are tagged **Review** — they take real time or bandwidth to rebuild.",
                                 comment: "Confirmation sheet warning. %lld is the number of Review items; the bold word must match the Review badge.")
                        }
                    }
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }

            ForEach(newestTicked) { group in
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Palette.warning)
                        .accessibilityHidden(true)
                    Text("The newest \(group.title ?? "") installer is selected too.",
                         comment: "Confirm sheet warning. %@ is the product name (never translated).")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button {
                        model.keepNewest(in: group)
                    } label: {
                        Text("Keep the newest", comment: "Confirm sheet button: unticks the newest installer of a product.")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        HStack(spacing: 8) {
                            TagBadge(tag: item.tag)
                            // Lead with the name the list showed ("Spotify",
                            // "web-app › node_modules") — the raw path is the
                            // small print, not the headline, at the one moment
                            // the user is deciding whether to trust the app.
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.title)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(item.url.path.replacingOccurrences(of: SafetyGuard.home.path, with: "~"))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Text(Fmt.size(item.bytes))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 4)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text("\(item.title), \(Fmt.size(item.bytes)), \(item.tag.label)",
                                                 comment: "VoiceOver label of a row: %1$@ title, %2$@ size, %3$@ safety tag."))
                        .accessibilityHint(Text(verbatim: item.url.path.replacingOccurrences(of: SafetyGuard.home.path, with: "~")))
                    }
                }
                .padding(.vertical, 8)
            }
            .frame(minHeight: 240, idealHeight: 260, maxHeight: 420)

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button(action: {
                    isPresented = false
                    model.trashSelected()
                }) {
                    Text("Move to Trash", comment: "Confirmation sheet's confirm button. Same wording as the welcome sheet's step 3.")
                }
                .keyboardShortcut(.defaultAction)
                .disabled(items.isEmpty)
            }
            .padding(16)
        }
        .frame(minWidth: 680, idealWidth: 680)
    }
}
