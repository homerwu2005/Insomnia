import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Edit Apps: one list with one rule per app (`Config.setRule`), one way to
/// add an app, then what happens to every app not on the list.
struct AppsSheet: View {
    let manager: SessionManager

    @Environment(\.dismiss) private var dismiss
    @State private var choosingApp = false
    @State private var invalidIdentifier = false
    @State private var fullList: AppRule?
    /// Names of the apps the automatic lid-close scope would freeze right
    /// now (the freeze list excluded).
    @State private var wouldFreeze: [String] = []
    /// Cached LaunchServices lookups for the listed apps: one isInstalled,
    /// displayName and icon per app, and the name computed once for sorting.
    @State private var appRows: [AppRow] = []
    /// Cached running apps for the Add App menu.
    @State private var addCandidates: [RunningApps.Entry] = []

    private struct AppRow {
        let id: String
        let name: String
        let icon: NSImage
    }

    var body: some View {
        Form {
            if let message = manager.configSaveError {
                Text(message).foregroundStyle(.red)
            }
            Section {
                ForEach(appRows, id: \.id) { row(for: $0) }
                HStack {
                    Spacer()
                    addMenu
                }
            } header: {
                Text(L10n.tr("Apps"))
            } footer: {
                Text(
                    L10n.tr("Apps that keep running are never frozen or slowed down during a session. Listed apps this Mac doesn’t have are left out."))
            }
            Section {
                Picker(L10n.tr("All other apps").l10n, selection: manager.binding(\.freezeAllApps)) {
                    Text(L10n.tr("Keep running")).tag(false)
                    Text(L10n.tr("Freeze when lid closes")).tag(true)
                }
                if manager.config.freezeAllApps {
                    Text(otherAppsNote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: manager.binding(\.disableAppNapForAgents)) {
                    Text(L10n.tr("Turn off App Nap for apps that keep running"))
                    Text(L10n.tr("Keeps them at full speed in the background during a session."))
                }
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(L10n.tr("Done")) { dismiss() }
            }
        }
        .alert(L10n.tr("App list full"), isPresented: Binding(
            get: { fullList != nil },
            set: { if !$0 { fullList = nil } }
        ), presenting: fullList) { _ in
            Button(L10n.tr("Done"), role: .cancel) {}
        } message: { rule in
            let list = rule == .keepRunning ? L10n.tr("Keep running") : L10n.tr("Freeze when lid closes")
            Text(L10n.tr("Reduce “%@” to fewer than %@ apps before adding another. No rules were changed.", list, String(Config.maxListCount)))
        }
        .alert(L10n.tr("Invalid app identifier"), isPresented: $invalidIdentifier) {
            Button(L10n.tr("Done"), role: .cancel) {}
        } message: {
            Text(L10n.tr("The identifier must contain 1 to %@ bytes and no control characters.", String(Config.maxIdentifierLength)))
        }
        .fileImporter(isPresented: $choosingApp, allowedContentTypes: [.application]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if let id = RunningApps.bundleID(ofAppAt: url) { add(id) }
        }
        // The preview depends on the toggle, both lists and what is running.
        .onAppear {
            refreshRows()
            refreshWouldFreeze()
        }
        .onChange(of: manager.config.listedApps) { refreshRows() }
        .onChange(of: manager.config) { refreshWouldFreeze() }
        .onReceive(workspace.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            refreshRows()
            refreshWouldFreeze()
        }
        .onReceive(workspace.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            refreshRows()
            refreshWouldFreeze()
        }
    }

    private var workspace: NotificationCenter { NSWorkspace.shared.notificationCenter }

    /// At capacity include uninstalled apps so their slots can be freed.
    private func refreshRows() {
        let listed = manager.config.listedApps
        var entries: [(id: String, name: String)] = []
        let showAll = max(manager.config.agentList.count, manager.config.freezeList.count) >= Config.maxListCount
        for id in listed where showAll || RunningApps.isInstalled(id) {
            entries.append((id, RunningApps.displayName(for: id)))
        }
        entries.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        appRows = entries.map { AppRow(id: $0.id, name: $0.name, icon: RunningApps.icon(for: $0.id)) }
        addCandidates = RunningApps.candidates(excluding: listed)
    }

    private func row(for app: AppRow) -> some View {
        let id = app.id
        return LabeledContent {
            HStack {
                Picker(L10n.tr("When the lid closes").l10n, selection: rule(for: id)) {
                    Text(L10n.tr("Keep running")).tag(AppRule.keepRunning)
                    Text(L10n.tr("Freeze when lid closes")).tag(AppRule.freeze)
                }
                .labelsHidden()
                .fixedSize()
                // Apple apps and Insomnia never freeze from the list
                // (`FreezePlanner.isDenied`).
                .disabled(!freezable(id))
                Button(L10n.tr("Remove"), systemImage: "minus.circle.fill") {
                    manager.updateConfig { $0.setRule(nil, for: id) }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(L10n.tr("Remove"))
            }
        } label: {
            Label {
                Text(app.name)
            } icon: {
                Image(nsImage: app.icon)
                    .resizable()
                    .scaledToFit()
            }
        }
    }

    /// Setting a row moves the app between the agent list and the freeze
    /// list.
    private func rule(for id: String) -> Binding<AppRule> {
        Binding(
            get: { manager.config.rule(for: id) ?? .keepRunning },
            set: { rule in
                manager.updateConfig {
                    if !$0.setRule(rule, for: id) { fullList = rule }
                }
            })
    }

    private var addMenu: some View {
        Menu(L10n.tr("Add App")) {
            let apps = addCandidates
            ForEach(apps, id: \.bundleID) { app in
                Button(app.name) { add(app.bundleID) }
            }
            if !apps.isEmpty { Divider() }
            Button(L10n.tr("Choose…")) { choosingApp = true }
        }
        .fixedSize()
    }

    /// The menu leaves Apple apps out; Choose… adds them (`Config.addApp`).
    private func add(_ id: String) {
        guard Config.isValidAppIdentifier(id) else {
            invalidIdentifier = true
            return
        }
        manager.updateConfig {
            if !$0.addApp(id) { fullList = .keepRunning }
        }
    }

    /// Whether the freeze list can freeze `id` at all: Apple apps and
    /// Insomnia always keep running.
    private func freezable(_ id: String) -> Bool {
        var config = manager.config
        config.agentList = []
        return !FreezePlanner.isDenied(id, config: config)
    }

    private var otherAppsNote: String {
        let now = wouldFreeze.isEmpty ? L10n.tr("nothing else") : wouldFreeze.joined(separator: ", ")
        return L10n.tr("Apple apps and apps agents rely on, such as editors, terminals, browsers and meeting apps, keep running. Would freeze now: %@", now)
    }

    /// Same planner as the lid-close action, over the apps running now.
    /// Only the "All other apps" note needs it, so no recompute while that
    /// switch is off.
    private func refreshWouldFreeze() {
        guard manager.config.freezeAllApps else {
            wouldFreeze = []
            return
        }
        let selfID = Bundle.main.bundleIdentifier ?? Paths.bundleIdentifier
        wouldFreeze = FreezePlanner.automaticCandidates(
            config: manager.config, apps: Freezer.runningApps(), selfBundleId: selfID
        ).map(\.name)
    }
}
