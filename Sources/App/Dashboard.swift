import SwiftUI
import AppKit

/// The Overview tab: where the disk went — macOS, apps, your folders, System
/// Data — and what each cleaning tab can give back. Nothing on this screen
/// deletes anything; every action leads to the tab that can.
struct OverviewView: View {
    var body: some View {
        ScrollView {
            OverviewContent()
                .padding(24)
                .frame(maxWidth: 1100, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
    }
}

/// The dashboard's sections, outside the scroll view so they can be rendered
/// on their own (screenshots, previews).
struct OverviewContent: View {
    @EnvironmentObject var model: ScanModel
    @State private var showAllApps = false

    var body: some View {
            VStack(alignment: .leading, spacing: 28) {
                if let b = model.breakdown {
                    DiskCard(breakdown: b, disk: model.disk, measured: model.breakdownDate, measuring: model.scanning)
                    CleanupCards()
                    AppsSection(apps: b.apps, showAll: $showAllApps)
                    LibrarySection(folders: b.library)
                    SystemSection(breakdown: b)
                } else if model.scanning {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Measuring storage by category…",
                             comment: "Placeholder while the Overview measures the disk for the first time.")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "chart.pie")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text("Press Rescan to measure your disk.",
                             comment: "Overview empty state before the first measurement.")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 300)
                }
            }
    }
}

// MARK: - Colours

/// One fixed colour per storage category, the same everywhere it appears.
/// What macOS owns is grey (macOS darker, System Data lighter); what is
/// yours is in colour.
enum StorageColors {
    static let map: [String: Color] = [
        "macOS": Color(white: 0.42), "System": Color(white: 0.72), "Other Users": Color(white: 0.56),
        "Applications": .blue, "Documents": .orange, "Developer": .teal, "iCloud Drive": .cyan,
        "Photos": .pink, "Music": .red, "Movies": .purple, "Mail": .indigo, "Messages": .green,
        "iOS Files": .mint, "Trash": .brown,
    ]
    static func color(_ key: String) -> Color { map[key] ?? .gray }
}

private func percent(_ part: Int64, of whole: Int64) -> String {
    guard whole > 0 else { return "" }
    let p = Double(part) / Double(whole)
    if p < 0.01 {
        return String(localized: "<\(0.01.formatted(.percent.precision(.fractionLength(0))))",
                      comment: "Overview legend: a share below one percent. %@ is '1%' formatted for the locale.")
    }
    return p.formatted(.percent.precision(.fractionLength(0)))
}

// MARK: - The disk

private struct DiskCard: View {
    let breakdown: StorageBreakdown
    /// The disk right now. Free and used follow it between measurements;
    /// the categories are from the last measurement.
    let disk: DiskSpace?
    let measured: Date?
    let measuring: Bool

    private var total: Int64 { disk?.total ?? breakdown.total }
    private var free: Int64 { disk?.free ?? breakdown.free }
    private var used: Int64 { max(0, total - free) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(Fmt.size(free)) available",
                         comment: "Overview headline. %@ is the free space on the disk.")
                        .font(.largeTitle.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(.snappy, value: free)
                    Text("\(Fmt.size(used)) used of \(Fmt.size(total))",
                         comment: "Storage breakdown summary. %1$@ used size, %2$@ disk size.")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    if measuring {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Measuring…", comment: "Overview: shown while the disk is being re-measured.")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                    // The age stays visible while re-measuring: the bars below
                    // are still the previous measurement until it finishes.
                    if let measured {
                        Text("Measured \(measured, format: .relative(presentation: .named))",
                             comment: "Overview: when the disk was last measured. %@ is a relative time such as '5 minutes ago'.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            StorageBar(breakdown: breakdown)
                .frame(height: 24)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 20, alignment: .leading)],
                      alignment: .leading, spacing: 10) {
                ForEach(breakdown.slices) { slice in
                    LegendRow(color: StorageColors.color(slice.key), title: slice.title,
                              bytes: slice.bytes, share: percent(slice.bytes, of: breakdown.total),
                              help: slice.explanation)
                }
                LegendRow(color: Color.secondary.opacity(0.3),
                          title: String(localized: "Available", comment: "Overview legend: free disk space."),
                          bytes: free, share: percent(free, of: total),
                          help: "", outlined: true)
            }

            // Without Full Disk Access macOS hides some folders from every app.
            // Say which, rather than let their space pass for System Data.
            if !breakdown.unmeasured.isEmpty {
                Label {
                    Text("Not measured: \(breakdown.unmeasured.map { StorageSlice(key: $0, bytes: 0).title }.formatted(.list(type: .and))). macOS lets only apps with Full Disk Access look inside these, so their space is counted in System Data.",
                         comment: "Overview note. %@ is a list of storage categories (Photos, Mail, Messages…) that could not be measured.")
                } icon: {
                    Image(systemName: "lock")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if breakdown.purgeable > 100_000_000 {
                Label {
                    Text("Available space includes \(Fmt.size(breakdown.purgeable)) that macOS frees by itself when it needs room.",
                         comment: "Overview note about purgeable space. %@ is its size.")
                } icon: {
                    Image(systemName: "info.circle")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.secondary.opacity(0.2)))
    }
}

private struct StorageBar: View {
    let breakdown: StorageBreakdown
    /// The bar grows in from the left when it first appears.
    @State private var grown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let total = max(1, Double(breakdown.total))
            HStack(spacing: 1.5) {
                ForEach(breakdown.slices) { slice in
                    Rectangle()
                        .fill(StorageColors.color(slice.key))
                        .frame(width: max(3, geo.size.width * Double(slice.bytes) / total * (grown ? 1 : 0)))
                        .help(Text(verbatim: "\(slice.title) — \(Fmt.size(slice.bytes))"))
                }
                Spacer(minLength: 0)
            }
            .frame(width: geo.size.width, alignment: .leading)
            .background(Color.secondary.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.7)) { grown = true }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.4), value: breakdown.slices)
        // The legend below carries every number; the bar is the picture of it.
        .accessibilityElement()
        .accessibilityLabel(Text("Disk usage chart", comment: "Accessibility label of the Overview's storage bar."))
        .accessibilityValue(Text(verbatim: breakdown.slices
            .map { "\($0.title) \(Fmt.size($0.bytes))" }.formatted(.list(type: .and))))
    }
}

private struct LegendRow: View {
    let color: Color
    let title: String
    let bytes: Int64
    let share: String
    let help: String
    var outlined = false

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3)
                .fill(color)
                .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(outlined ? 0.6 : 0)))
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .lineLimit(2)
            Spacer(minLength: 6)
            Text(Fmt.size(bytes))
                .monospacedDigit()
            Text(verbatim: share)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 36, alignment: .trailing)
        }
        .font(.body)
        .help(help.isEmpty ? Text(verbatim: title) : Text(verbatim: help))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - What can be cleaned

private struct CleanupCards: View {
    @EnvironmentObject var model: ScanModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: String(localized: "What you can clean", comment: "Overview section heading above the cards for each cleaning tab."))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 14)], spacing: 14) {
                ForEach([Audience.developer, .everyday, .files], id: \.self) { mode in
                    CleanupCard(mode: mode, summary: model.summaries[mode]) { model.setAudience(mode) }
                }
                TrashCard(bytes: model.trashBytes, readable: model.trashReadable)
            }
        }
    }
}

private struct CleanupCard: View {
    let mode: Audience
    let summary: CleanupSummary?
    let open: () -> Void

    /// When the tab last scanned — its numbers may be old.
    private func foundDate(_ date: Date) -> some View {
        Text("Found \(date, format: .relative(presentation: .named))",
             comment: "Overview card: when the tab last scanned. %@ is a relative time such as 'yesterday'.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var blurb: String {
        switch mode {
        case .developer:
            return String(localized: "Build output and caches from Xcode, Android, Node, Python and other tools.", comment: "Overview card text for the Developer tab.")
        case .everyday:
            return String(localized: "App caches, logs and old iPhone and iPad backups.", comment: "Overview card text for the System Data tab.")
        case .files:
            return String(localized: "Big files, old installers and unfinished downloads in your folders.", comment: "Overview card text for the Large Files tab.")
        case .overview:
            return ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(mode.label).font(.headline)
            } icon: {
                Image(systemName: mode.icon).foregroundStyle(Color.accentColor)
            }
            if let summary, mode == .files, summary.safe > 0 {
                // Large Files: lead with the leftovers, not the user's own files.
                // With none, the card shows the plain total like the others.
                Text(Fmt.size(summary.safe))
                    .font(.title.weight(.semibold))
                    .monospacedDigit()
                Text("in old installers and unfinished downloads",
                     comment: "Overview Large Files card: caption under the size of the Safe items.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if summary.bytes > summary.safe {
                    Text("\(Fmt.size(summary.bytes - summary.safe)) more in your own large files",
                         comment: "Overview Large Files card: the user's own big files, tagged Review. %@ is a size.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                foundDate(summary.date)
            } else if let summary {
                Text(Fmt.size(summary.bytes))
                    .font(.title.weight(.semibold))
                    .monospacedDigit()
                if summary.safe > 0 {
                    Text("\(Fmt.size(summary.safe)) of it is safe to remove",
                         comment: "Overview card: the Safe part of what a tab found. %@ is a size.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                foundDate(summary.date)
            } else {
                Text("Not scanned yet", comment: "Overview card when a tab has never scanned.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: blurb)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: open) {
                Text(summary == nil
                     ? String(localized: "Scan", comment: "Overview card button: opens a tab that has never scanned, which starts its scan.")
                     : String(localized: "Review and clean", comment: "Overview card button: opens the tab to tick and remove items."))
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .accessibilityHint(Text("Opens the \(mode.label) tab.", comment: "Accessibility hint on an Overview card's button. %@ is the tab name."))
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.2)))
        .accessibilityElement(children: .contain)
    }
}

private struct TrashCard: View {
    let bytes: Int64
    /// False when macOS keeps the Trash's contents private from DevSweep.
    let readable: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("Trash", comment: "Overview card title for the Trash.").font(.headline)
            } icon: {
                Image(systemName: "trash").foregroundStyle(Color.accentColor)
            }
            if bytes > 0 {
                Text(Fmt.size(bytes))
                    .font(.title.weight(.semibold))
                    .monospacedDigit()
            } else {
                Text(readable
                     ? String(localized: "Empty", comment: "Overview Trash card: the Trash holds nothing.")
                     : String(localized: "Not visible", comment: "Overview Trash card when macOS does not let DevSweep look inside the Trash."))
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            Group {
                if !readable && bytes > 0 {
                    Text("Moved there by DevSweep. macOS keeps the Trash private, so anything else in it is not counted.",
                         comment: "Overview Trash card when the Trash cannot be read but DevSweep knows what it moved there.")
                } else if !readable {
                    Text("macOS keeps the Trash private from apps. Open it to see what is there.",
                         comment: "Overview Trash card when the Trash cannot be read and DevSweep moved nothing there.")
                } else if bytes > 0 {
                    Text("Still on your disk until you empty the Trash.", comment: "Overview Trash card when it holds something.")
                } else {
                    Text("Nothing waiting to be freed.", comment: "Overview Trash card when it is empty.")
                }
            }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                NSWorkspace.shared.open(SafetyGuard.trash)
            } label: {
                Text("Open Trash").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.2)))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Apps and Library

private struct SectionTitle: View {
    let text: String
    var detail: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: text).font(.title2.weight(.semibold))
            Spacer()
            if let detail {
                Text(verbatim: detail).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A name, an optional icon, a bar against the biggest entry, and the size.
private struct UsageRow: View {
    let icon: NSImage?
    let name: String
    let bytes: Int64
    let maxBytes: Int64
    let url: URL
    @State private var grown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "folder.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
            }
            Text(verbatim: name)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 140, alignment: .leading)
            GeometryReader { geo in
                Capsule()
                    .fill(Color.accentColor.opacity(0.75))
                    .frame(width: max(4, geo.size.width * Double(bytes) / Double(max(1, maxBytes)) * (grown ? 1 : 0)), height: 8)
                    .frame(maxHeight: .infinity, alignment: .center)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.6)) { grown = true }
            }
            .frame(height: 28)
            .accessibilityHidden(true)
            Text(Fmt.size(bytes))
                .monospacedDigit()
                .frame(minWidth: 80, alignment: .trailing)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Image(systemName: "magnifyingglass.circle")
                    .font(.title3)
            }
            .buttonStyle(.borderless)
            .help(Text("Show in Finder", comment: "Tooltip on the Overview's reveal button."))
            .accessibilityLabel(Text("Show \(name) in Finder", comment: "Accessibility label of the Overview's reveal button. %@ is an app or folder name."))
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct AppsSection: View {
    let apps: [AppUsage]
    @Binding var showAll: Bool

    private let collapsedCount = 8

    var body: some View {
        if !apps.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: String(localized: "Apps", comment: "Overview section heading: installed apps by size."),
                             detail: Fmt.size(apps.reduce(0) { $0 + $1.bytes }))
                Text("The size of each app itself. To remove an app, drag it from Applications to the Trash; its caches show up in the System Data tab.",
                     comment: "Overview: explanation under the Apps heading.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                let shown = showAll ? apps : Array(apps.prefix(collapsedCount))
                let biggest = apps.first?.bytes ?? 1
                VStack(spacing: 0) {
                    ForEach(shown) { app in
                        UsageRow(icon: NSWorkspace.shared.icon(forFile: app.url.path), name: app.name,
                                 bytes: app.bytes, maxBytes: biggest, url: app.url)
                        Divider()
                    }
                }
                if apps.count > collapsedCount {
                    Button {
                        showAll.toggle()
                    } label: {
                        Text(showAll
                             ? String(localized: "Show fewer apps", comment: "Overview: collapses the app list.")
                             : String(localized: "Show all \(apps.count) apps", comment: "Overview: expands the app list. %lld is how many apps there are."))
                    }
                    .buttonStyle(.link)
                }
            }
        }
    }
}

private struct LibrarySection: View {
    let folders: [FolderUsage]

    var body: some View {
        if !folders.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: String(localized: "Inside your Library", comment: "Overview section heading: the biggest folders in ~/Library."),
                             detail: Fmt.size(folders.reduce(0) { $0 + $1.bytes }))
                Text("Where apps keep settings, caches and data. Remove apps you no longer use rather than these folders; the System Data and Developer tabs find what is safe to clear.",
                     comment: "Overview: explanation under the Library heading.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                let biggest = folders.first?.bytes ?? 1
                VStack(spacing: 0) {
                    ForEach(folders.prefix(8)) { folder in
                        UsageRow(icon: nil, name: folder.name, bytes: folder.bytes, maxBytes: biggest, url: folder.url)
                        Divider()
                    }
                }
            }
        }
    }
}

private struct SystemSection: View {
    let breakdown: StorageBreakdown

    var body: some View {
        let keys = ["macOS", "System"].filter { breakdown.bytes($0) > 0 }
        if !keys.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(text: String(localized: "macOS and System Data", comment: "Overview section heading: the space the system uses."))
                ForEach(keys, id: \.self) { key in
                    let slice = StorageSlice(key: key, bytes: breakdown.bytes(key))
                    HStack(alignment: .top, spacing: 12) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(StorageColors.color(key))
                            .frame(width: 12, height: 12)
                            .padding(.top, 4)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(verbatim: slice.title).font(.headline)
                                Spacer()
                                Text(Fmt.size(slice.bytes)).font(.headline).monospacedDigit()
                            }
                            Text(verbatim: slice.explanation)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
