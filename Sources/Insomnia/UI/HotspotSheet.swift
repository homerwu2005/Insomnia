import CoreLocation
import SwiftUI

/// If Wi-Fi drops: the iPhone hotspot to join and the tmux panes to nudge.
/// The name field suggests networks this Mac has joined and still takes any
/// name typed. The password is loaded once each time the sheet opens, so
/// an edit never outlives the sheet it was made in.
struct HotspotSheet: View {
    let manager: SessionManager
    let secrets: any HotspotSecretStore
    let locationPermission: LocationPermission

    @Environment(\.dismiss) private var dismiss
    /// The password field, saving, what was saved, and the notice under
    /// the field.
    @State private var hotspot = HotspotPasswordField()
    /// Networks this Mac has joined, offered as hotspot names.
    @State private var knownNetworks: [String] = []
    @State private var newTmuxTarget = ""

    var body: some View {
        Form {
            hotspotSection
            tmuxSection
        }
        .formStyle(.grouped)
        // No fixed height: macOS fits a sheet to its rows up to a height it
        // takes from the Settings window, and the form scrolls the rest. A
        // long tmux list then keeps Done on screen and scrolls to Add.
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(L10n.tr("Done")) { dismiss() }
                    // A save that fails after the sheet closes would put its
                    // notice in a sheet no one sees.
                    .disabled(hotspot.saving)
            }
        }
        .interactiveDismissDisabled(hotspot.saving)
        .task {
            knownNetworks = CoreWLANHotspotJoiner.rememberedNetworks()
            await loadPassword()
        }
        // Names appear once Location access is allowed.
        .onChange(of: locationPermission.authorizationStatus) {
            knownNetworks = CoreWLANHotspotJoiner.rememberedNetworks()
        }
        // The failover may find the saved password unreadable while the
        // sheet is open, and an SSID edit makes the notice about another
        // hotspot's item: the notice follows both.
        .onChange(of: manager.services?.status.hotspotPasswordReport) { recheckPassword() }
        .onChange(of: HotspotSSID.normalized(manager.config.hotspotSSID)) { recheckPassword() }
    }

    private var hotspotSection: some View {
        Section {
            TextField(
                "Hotspot name".l10n, text: manager.binding(\.hotspotSSID),
                prompt: Text(L10n.tr("Choose or type a name"))
            )
            .textInputSuggestions {
                ForEach(suggestions, id: \.self) { name in
                    Label(name, systemImage: "wifi")
                        .textInputCompletion(name)
                }
            }
            LabeledContent(L10n.tr("Password")) {
                HStack {
                    SecureField(
                        "Password".l10n,
                        text: Binding(get: { hotspot.password }, set: { hotspot.edit($0) }),
                        prompt: Text(L10n.tr("Required"))
                    )
                    .labelsHidden()
                    .onSubmit(savePassword)
                    Button(
                        hotspot.buttonTitle(ssid: manager.config.hotspotSSID),
                        action: savePassword)
                        .disabled(hotspot.password.isEmpty || hotspot.saving)
                }
            }
            if let notice = hotspot.notice {
                Text(notice).font(.caption).foregroundStyle(.orange)
            }
            LabeledContent {
                locationAccess
            } label: {
                Text(L10n.tr("Location access"))
                // macOS has no when-in-use grant for Mac apps: the grant is
                // recorded as Location Services access for Insomnia.
                Text(
                    L10n.tr("macOS needs it to show Wi-Fi network names. Insomnia never reads your location."))
            }
        } header: {
            Text(L10n.tr("iPhone hotspot"))
        } footer: {
            Text(
                L10n.tr("If Wi-Fi drops during a session, Insomnia joins this hotspot. The password stays in your login keychain; after a reinstall, enter it again."))
        }
    }

    private var suggestions: [String] {
        HotspotSSID.suggestions(for: manager.config.hotspotSSID, among: knownNetworks)
    }

    /// The Location status, or the one button that changes it.
    @ViewBuilder
    private var locationAccess: some View {
        switch locationPermission.authorizationStatus {
        case .notDetermined:
            Button(L10n.tr("Allow…")) { locationPermission.requestWhenInUse() }
        case .denied:
            Button(L10n.tr("Open Location Services")) { locationPermission.openLocationServicesSettings() }
        default:
            Text(locationPermission.statusDescription).foregroundStyle(.secondary)
        }
    }

    private var tmuxSection: some View {
        Section {
            DisclosureGroup(L10n.tr("Type \"continue\" into tmux after an outage").l10n) {
                Stepper(value: nudgeSeconds, in: 10...900, step: 10) {
                    LabeledContent(
                        L10n.tr("After").l10n, value: L10n.tr("%@ s offline", String(Int(manager.config.nudgeThreshold))))
                }
                Text(
                    L10n.tr("Only panes marked with this command are nudged. Mark a pane you don’t type in."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(TmuxNudge.markCommand())
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                Toggle(isOn: manager.binding(\.tmuxNudgePressesEnter)) {
                    Text(L10n.tr("Press Enter after continue"))
                    Text(L10n.tr("Enter also submits anything already typed in that pane."))
                }
                ForEach(manager.config.tmuxTargets, id: \.self) { target in
                    LabeledContent {
                        Button(L10n.tr("Remove"), systemImage: "minus.circle.fill") {
                            manager.updateConfig { $0.tmuxTargets.removeAll { $0 == target } }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help(L10n.tr("Remove"))
                    } label: {
                        Text(target).font(.system(.body, design: .monospaced))
                    }
                }
                HStack {
                    TextField(L10n.tr("Pane").l10n, text: $newTmuxTarget, prompt: Text(L10n.tr("session:window.pane")))
                        .labelsHidden()
                        .onSubmit(addTmuxTarget)
                    Button(L10n.tr("Add"), action: addTmuxTarget)
                        .disabled(newTmuxTarget.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private var nudgeSeconds: Binding<Int> {
        Binding(
            get: { Int(manager.config.nudgeThreshold) },
            set: { seconds in manager.updateConfig { $0.nudgeThreshold = TimeInterval(seconds) } })
    }

    private func addTmuxTarget() {
        let target = newTmuxTarget.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return }
        manager.updateConfig { config in
            if !config.tmuxTargets.contains(target) { config.tmuxTargets.append(target) }
        }
        newTmuxTarget = ""
    }

    // MARK: Password

    /// Fills the field when the sheet opens (`loadForField`).
    private func loadPassword() async {
        let request = hotspot.startLoad(ssid: manager.config.hotspotSSID)
        await HotspotPasswordField.loadForField(request, secrets: secrets) {
            hotspot.finishRead(
                $0, ssid: manager.config.hotspotSSID, password: $1.password, notice: $1.notice)
        }
    }

    /// Reads the notice again for the hotspot configured now, without a
    /// prompt and without touching the field.
    private func recheckPassword() {
        recheckPassword(hotspot.startRead(ssid: manager.config.hotspotSSID))
    }

    private func recheckPassword(_ request: HotspotPasswordField.Read) {
        Task {
            await HotspotPasswordField.readForField(
                request,
                first: { await recheckedNotice() },
                again: { await recheckedNotice() },
                finish: {
                    hotspot.finishRead(
                        $0, ssid: manager.config.hotspotSSID, password: $1.password,
                        notice: $1.notice)
                }
            )
        }
    }

    private func recheckedNotice() async -> (password: String, notice: String?) {
        let notice = await HotspotPasswordField.hotspotNotice(
            reported: manager.services?.status.hotspotPasswordReport,
            ssid: manager.config.hotspotSSID,
            reread: secrets.peek
        )
        return ("", notice)
    }

    /// Saves, or clears for an empty field. The button shows "Saving…"
    /// until the keychain answers; one save at a time.
    private func savePassword() {
        guard hotspot.startSave() else { return }
        if !HotspotSSID.normalized(manager.config.hotspotSSID).isEmpty {
            locationPermission.requestWhenInUse()
        }
        let password = hotspot.password
        Task {
            let outcome = await HotspotPasswordField.storePassword(password, in: secrets)
            let recheck = hotspot.finishSave(outcome, ssid: manager.config.hotspotSSID)
            // The failover's report first, so the recheck reads it as the
            // save left it.
            HotspotPasswordField.passwordStored(
                outcome, configuredSSID: manager.config.hotspotSSID, services: manager.services)
            if let recheck { recheckPassword(recheck) }
        }
    }
}
