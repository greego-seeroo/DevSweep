import SwiftUI
import AppKit

/// DevSweep ▸ Settings (⌘,). The things you set once — which folders DevSweep
/// may read, which it should leave alone, and the language — moved here from
/// the window's header so the main window only shows what you act on.
struct SettingsView: View {
    @EnvironmentObject var model: ScanModel
    /// The language picked here, waiting for the relaunch confirmation.
    @State private var pendingLanguage: AppLanguage?

    var body: some View {
        Form {
            if model.isSandboxed {
                Section {
                    if model.grantedRoots.isEmpty {
                        Text("No folders granted yet")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.grantedRoots, id: \.path) { folder in
                        HStack {
                            Label {
                                Text(verbatim: Self.short(folder))
                            } icon: {
                                Image(systemName: "folder")
                            }
                            Spacer()
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([folder])
                            }
                            Button("Remove", role: .destructive) {
                                model.removeGrant(folder)
                            }
                        }
                    }
                    HStack {
                        if !model.homeGranted {
                            Button {
                                model.requestAccess(preferHome: true)
                            } label: {
                                Text("Add Home Folder…", comment: "Button that opens the folder picker on the home folder.")
                            }
                        }
                        Button("Add Another Folder…") { model.requestAccess() }
                    }
                } header: {
                    Text("Folders DevSweep can scan")
                } footer: {
                    if model.scanning {
                        // Changing folders mid-scan would invalidate the scan.
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Available when the current scan finishes.",
                                 comment: "Settings: why the folder buttons are disabled while a scan runs.")
                        }
                        .foregroundStyle(.secondary)
                    } else {
                        Text("Your Home folder covers every cache and file DevSweep looks for. A single folder keeps the scan narrow.",
                             comment: "Settings: explanation under the granted folders.")
                            .foregroundStyle(.secondary)
                    }
                }
                // Granting or revoking a folder mid-scan would invalidate the
                // scan in flight; wait it out.
                .disabled(model.scanning)
            }

            Section {
                if model.excluded.isEmpty {
                    Text("None. The whole Home folder is searched for build output.",
                         comment: "Settings: shown when no folder is excluded from project scanning.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.excluded, id: \.path) { folder in
                    HStack {
                        Label {
                            Text(verbatim: Self.short(folder))
                        } icon: {
                            Image(systemName: "folder.badge.minus")
                        }
                        Spacer()
                        Button {
                            model.stopExcluding(folder)
                        } label: {
                            Text("Stop Excluding", comment: "Settings button: removes a folder from the excluded list.")
                        }
                    }
                }
                Button("Exclude a folder from project scanning…") { Self.pickExclusion(model: model) }
            } header: {
                Text("Excluded folders", comment: "Settings section heading: folders the Developer scan leaves alone.")
            }

            Section {
                Picker(selection: Binding(
                    get: { AppLanguage.current },
                    set: { chosen in if chosen != AppLanguage.current { pendingLanguage = chosen } }
                )) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(verbatim: language.menuTitle).tag(language)
                    }
                } label: {
                    Text("Language", comment: "Submenu with the app's language choices; also the header button.")
                }
                .pickerStyle(.menu)
                // A relaunch mid-move would start a second copy while the
                // first is still moving files.
                .disabled(model.cleaning)
            } footer: {
                Text("DevSweep quits and reopens in the new language. Nothing is moved or deleted, and your last scan is kept.",
                     comment: "Explains what happens when the language is changed.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .alert(
            alertTitle,
            isPresented: Binding(get: { pendingLanguage != nil }, set: { if !$0 { pendingLanguage = nil } }),
            presenting: pendingLanguage
        ) { language in
            Button("Cancel", role: .cancel) { pendingLanguage = nil }
            Button {
                AppLanguage.apply(language)
                AppLanguage.relaunch()
            } label: {
                Text("Relaunch", comment: "Confirms a language change; the app quits and reopens.")
            }
        } message: { _ in
            Text("DevSweep quits and reopens in the new language. Nothing is moved or deleted, and your last scan is kept.",
                 comment: "Explains what happens when the language is changed.")
        }
    }

    private var alertTitle: Text {
        if pendingLanguage == .system {
            return Text("Follow the system language?", comment: "Alert title when the user picks 'System Language'.")
        }
        return Text("Switch language to \(pendingLanguage?.menuTitle ?? "")?",
                    comment: "Alert title when the user picks a language. %@ is the language's own name (Deutsch, 日本語…).")
    }

    /// Asks for a folder the Developer scan should leave alone.
    static func pickExclusion(model: ScanModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = SafetyGuard.home
        panel.prompt = String(localized: "Exclude", comment: "Folder picker button: exclude the chosen folder from project scanning.")
        panel.message = String(localized: "DevSweep already scans your whole home folder for build output. Pick a folder you would rather it left alone.",
                               comment: "Folder picker message for excluding a folder.")
        if panel.runModal() == .OK, let url = panel.url {
            model.exclude(url)
        }
    }

    /// A folder's path, shortened with ~ for display.
    static func short(_ url: URL) -> String {
        let home = SandboxAccess.realHome.path
        let path = url.standardizedFileURL.path
        if path == home { return String(localized: "Home folder (~)", comment: "Name of the home folder in the Folders menu. Keep the (~).") }
        return path.replacingOccurrences(of: home + "/", with: "~/")
    }
}
