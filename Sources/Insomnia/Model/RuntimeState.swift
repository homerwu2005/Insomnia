import Foundation

/// What makes a pid "the process Insomnia froze": its kernel start time to
/// the microsecond and the boot session it started in. A reused pid, or the
/// same pid after a reboot, cannot match all three.
///
/// backstop.sh can only read whole seconds from `ps -o lstart`, so for an
/// entry that records `startedAtMicros` it asks the app binary in its own
/// bundle, or the installed app's for a checkout's copy of the script
/// (`Insomnia --resume-frozen`, see `ResumeFrozenCommand`), to compare all
/// three and signal; the shell never signals such an entry itself. An entry
/// written without microseconds (an older build) has only a one-second
/// identity: the shell can clear it when the pid is gone or does not match,
/// but never signals on that alone, and the app leaves it for the user.
struct ProcessIdentity: Codable, Equatable, Hashable, Sendable {
    /// Seconds since the epoch, the same value `ps -o lstart` prints.
    let startedAt: Int64
    let startedAtMicros: Int32
    /// `kern.bootsessionuuid`, stable for one boot.
    let bootSession: String

    init(startedAt: Int64, startedAtMicros: Int32, bootSession: String) {
        self.startedAt = startedAt
        self.startedAtMicros = startedAtMicros
        self.bootSession = bootSession
    }
}

/// One journaled SIGSTOP. `LidActions.freeze` writes the entry without
/// identity before the signal and adds the identity only after the kernel
/// confirmed that Insomnia's own SIGSTOP stopped the process. `identity` is
/// nil for such a provisional entry (the app died or the write failed
/// before the confirmation) and for entries written by an older build as
/// `frozenPids`, which recorded the pid alone. An entry without identity is
/// never signaled, because nothing proves the stopped process is ours.
struct FrozenProcess: Codable, Equatable, Hashable, Sendable {
    let pid: Int32
    let identity: ProcessIdentity?

    init(pid: Int32, identity: ProcessIdentity?) {
        self.pid = pid
        self.identity = identity
    }

    // Flat keys so backstop.sh can read them with plutil.
    static let recoveryFields = Set(CodingKeys.allCases.map(\.stringValue))
    private enum CodingKeys: String, CodingKey, CaseIterable {
        case pid, startedAt, startedAtMicros, bootSession
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decode(Int32.self, forKey: .pid)
        if let sec = try c.decodeIfPresent(Int64.self, forKey: .startedAt),
           let micros = try c.decodeIfPresent(Int32.self, forKey: .startedAtMicros),
           let boot = try c.decodeIfPresent(String.self, forKey: .bootSession) {
            identity = ProcessIdentity(startedAt: sec, startedAtMicros: micros, bootSession: boot)
        } else {
            identity = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pid, forKey: .pid)
        if let identity {
            try c.encode(identity.startedAt, forKey: .startedAt)
            try c.encode(identity.startedAtMicros, forKey: .startedAtMicros)
            try c.encode(identity.bootSession, forKey: .bootSession)
        }
    }
}

/// One agent app whose `NSAppSleepDisabled` Insomnia set to YES for the
/// session (spec section 5), and the value the key had in that domain
/// before: nil when it was absent, so the restore deletes the key. Flat
/// keys so backstop.sh can read them with plutil; `previous` is left out
/// of the JSON when nil.
struct AppNapOverride: Codable, Equatable, Hashable, Sendable {
    let bundleId: String
    let previous: Bool?

    static let recoveryFields = Set(CodingKeys.allCases.map(\.stringValue))
    private enum CodingKeys: String, CodingKey, CaseIterable { case bundleId, previous }

    init(bundleId: String, previous: Bool?) {
        self.bundleId = bundleId
        self.previous = previous
    }
}

/// One output device lid close muted, and its volume and mute before
/// (spec section 4). Restored on that device only, never on another
/// output; kept while the device is not connected. `name` is for the
/// warning that names a device still waiting, and left out of the JSON
/// when it could not be read. A device without a settable volume, which
/// lid close still mutes, has `volume` nil: written as 0 with
/// `noVolume: true`, so a build or script that requires a number still
/// reads the journal. `saveID` is drawn afresh by each lid close
/// that writes an entry, so a later save for the same device, with the
/// same values or not, is never taken for this one, whichever copy of the
/// app wrote it. nil, and left out of the JSON, in an entry written
/// before entries had one. Flat keys so backstop.sh can check them with
/// plutil.
struct SavedAudioOutput: Codable, Equatable, Hashable, Sendable {
    let deviceUID: String
    let name: String?
    let volume: Float?
    let muted: Bool
    let saveID: String?

    init(deviceUID: String, name: String?, volume: Float?, muted: Bool, saveID: String?) {
        self.deviceUID = deviceUID
        self.name = name
        self.volume = volume
        self.muted = muted
        self.saveID = saveID
    }

    static let recoveryFields = Set(CodingKeys.allCases.map(\.stringValue))
    private enum CodingKeys: String, CodingKey, CaseIterable {
        case deviceUID, name, volume, noVolume, muted, saveID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceUID = try c.decode(String.self, forKey: .deviceUID)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        let volume = try c.decode(Float.self, forKey: .volume)
        self.volume = try c.decodeIfPresent(Bool.self, forKey: .noVolume) == true ? nil : volume
        muted = try c.decode(Bool.self, forKey: .muted)
        saveID = try c.decodeIfPresent(String.self, forKey: .saveID)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deviceUID, forKey: .deviceUID)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(volume ?? 0, forKey: .volume)
        if volume == nil { try c.encode(true, forKey: .noVolume) }
        try c.encode(muted, forKey: .muted)
        try c.encodeIfPresent(saveID, forKey: .saveID)
    }

    /// The name, or the UID when the name could not be read.
    var label: String { name ?? deviceUID }
}

/// A physical close stays closed at a desk. Only a close caused by
/// disconnecting the last display can be reversed by reconnecting it.
enum LidPosition: Sendable {
    case open, closed, displayLoss
}

/// Everything Insomnia has changed on the machine and must undo.
/// Written to disk *before* each change is made and undone from disk, never
/// from memory (spec section 8 invariants).
struct RuntimeState: Codable, Equatable, Sendable {
    var sleepDisabledByUs: Bool = false {
        didSet {
            sleepRestorePendingVerification = false
            if !sleepDisabledByUs {
                lidSessionID = nil
                lidClosedByDisplayLoss = nil
            }
        }
    }
    // These are session metadata, never undo entries. An identified session
    // with no close is open even if older audio devices still need a restore.
    private var lidSessionID: String?
    private var lidClosedByDisplayLoss: Bool?

    mutating func recordLid(_ position: LidPosition, for id: UUID) {
        lidSessionID = id.uuidString
        lidClosedByDisplayLoss = position == .open ? nil : position == .displayLoss
    }

    func lidPosition(for id: UUID?) -> LidPosition {
        guard let lidSessionID else {
            // Older journals have no cause or owner. Keep the conservative
            // baseline for actions that may still be in effect.
            return hasLidActions ? .closed : .open
        }
        guard id?.uuidString == lidSessionID, let lidClosedByDisplayLoss else { return .open }
        return lidClosedByDisplayLoss ? .displayLoss : .closed
    }
    /// The restore command succeeded. Retry only the read until zero is confirmed.
    var sleepRestorePendingVerification = false
    var lowPowerSetByUs: Bool = false
    var frozenProcesses: [FrozenProcess] = []
    /// Output devices lid close muted, one entry per device, each restored
    /// on its own device. Empty when mute is off or nothing is owed.
    var savedAudioOutputs: [SavedAudioOutput] = []
    /// The entry an earlier build wrote, without the device: restored on
    /// the default output, as that build did. Never written by a lid close
    /// now; nil once restored.
    var savedOutputVolume: Float? = nil
    var savedMuted: Bool? = nil
    /// Built-in display brightness (0...1) before the lid close set it to 0;
    /// nil when darkening is off or the lid is open.
    var savedDisplayBrightness: Float? = nil
    /// Built-in keyboard backlight (0...1) before the lid close set it to 0;
    /// nil when darkening is off, there is no backlight, or the lid is open.
    var savedKeyboardBrightness: Float? = nil
    /// The private-call guard refused the restore of the saved display
    /// brightness on this Mac (spec section 4). The value stays journaled
    /// for a build or macOS that can make the call; this flag only takes
    /// it out of `isDirty`, since no retry, backstop run or end on this
    /// build can restore it. Cleared once the device answers again.
    var displayRestoreRefused: Bool = false
    /// The same for the saved keyboard backlight.
    var keyboardRestoreRefused: Bool = false
    /// A display or keyboard brightness is journaled for the open to
    /// restore, refused or not. Lid open and reconcile wake the display
    /// only then, so lid close asks the display to sleep only then too.
    var brightnessJournaled: Bool { savedDisplayBrightness != nil || savedKeyboardBrightness != nil }
    /// A saved brightness kept only because the guard refused its restore.
    var hasRefusedBrightness: Bool {
        (savedDisplayBrightness != nil && displayRestoreRefused)
            || (savedKeyboardBrightness != nil && keyboardRestoreRefused)
    }
    /// A display brightness restored on lid open while `lowPowerSetByUs`:
    /// written once more right after Insomnia switches the mode off, since
    /// the mode's end rescales the panel (spec section 4). Not something
    /// to undo, so it counts neither as dirty nor as a lid action; the
    /// backstop ignores it and keeps it, and the app drops it if it finds
    /// the mode cleared by someone else.
    var displayRestoredUnderLowPower: Float? = nil
    /// A display brightness kept after a refused restore that Insomnia's
    /// own Low Power Mode was, or may have been, on over: one a run of the
    /// app journaled with the mode on at some point, or after it switched
    /// off a claim on the mode. The saved value, and the boot session
    /// (`kern.bootsessionuuid`) of that run. Once the mode is off
    /// the panel comes back over a time nobody has measured, and the app
    /// can be relaunched meanwhile, so no reading above 0 decides that
    /// entry in that boot, in any run (`SessionManager.keptDisplayReadDoubt`).
    /// Only for the entry with that value and its flag: the journal write
    /// that settles, replaces or unflags it, or finds the record from an
    /// earlier boot with `lowPowerSetByUs` cleared, drops it
    /// (`noteLowPowerOverKeptDisplay`). While `lowPowerSetByUs` is still
    /// set the record keeps its boot, so a later run can tell that claim is
    /// from before the Mac last started (`lowPowerClaimFromEarlierBoot`).
    /// A record with no boot session to compare holds, and the next write
    /// that knows the boot gives it that one. Not something to undo; the
    /// scripts check it and keep it for the app. backstop.sh gives the
    /// record its own boot (empty if it cannot read it) before it switches
    /// the mode off and clears `lowPowerSetByUs`: the mode may have been on
    /// in that boot until then, before Insomnia launched in it. It
    /// publishes that boot on its own first, so a journal it fails to
    /// write after the switch-off still shows the claim with a record from
    /// this boot, and it leaves the mode on if that publish fails. Left
    /// out of the JSON when nil.
    var keptDisplayUnderLowPower: Float? = nil
    var keptDisplayUnderLowPowerBoot: String? = nil
    /// A display brightness kept after a refused restore that read above 0
    /// with the lid known open and the panel awake, by a reading taken
    /// under `SessionManager.keptDisplayReadDoubt` and so not adopted: the
    /// saved value. That reading shows the close's darkening undone, so a
    /// later 0 may be a level the user set, and the kept value is not
    /// written over it, in this run or a later one, after a restart too:
    /// a restart does not darken the panel again. That 0 is not taken as
    /// the user's level either, since macOS may still hold the panel at
    /// it: the entry waits until the panel reads above 0. Only for the
    /// entry with that value and its flag: the journal write that settles,
    /// replaces or unflags it drops it (`dropKeptDisplayReadLitUnlessKept`).
    /// Not something to undo; the scripts check it and keep it for the
    /// app. Left out of the JSON when nil.
    var keptDisplayReadLit: Float? = nil
    /// Agent apps whose App Nap preference Insomnia set for the session,
    /// each with the value to put back. Not a lid action: restored at
    /// session end, at reconcile, or by the backstop with `defaults`.
    var appNapOverrides: [AppNapOverride] = []

    /// Bare pids of every journaled freeze, for display and de-duplication.
    var frozenPids: [Int32] { frozenProcesses.map(\.pid) }

    /// A state with nothing left to undo.
    static let clean = RuntimeState()

    /// `keptDisplayUnderLowPower` names the display entry as it reads now:
    /// that value, with its flag.
    private var keptDisplayRecordMatches: Bool {
        keptDisplayUnderLowPower != nil && displayRestoreRefused && savedDisplayBrightness == keptDisplayUnderLowPower
    }

    /// `keptDisplayUnderLowPower` is about the entry as it reads now, in
    /// boot session `boot`.
    func keptDisplayReadUnderLowPower(inBoot boot: String) -> Bool {
        guard keptDisplayRecordMatches else { return false }
        let recorded = keptDisplayUnderLowPowerBoot ?? ""
        return recorded == boot || recorded.isEmpty || boot.isEmpty
    }

    /// `lowPowerSetByUs` next to a record of the kept display entry from
    /// another boot than `boot`: the claim was written before the Mac last
    /// started and says nothing about the mode in this boot. The mode may
    /// still be on (a `pmset -b` setting, not known to end with a restart),
    /// long off, or switched off a moment ago, which no read of the mode
    /// tells apart from long off. A record or boot session that is unknown
    /// (empty) gives no such sign, and the claim counts as this boot's.
    func lowPowerClaimFromEarlierBoot(boot: String) -> Bool {
        guard lowPowerSetByUs, keptDisplayRecordMatches else { return false }
        let recorded = keptDisplayUnderLowPowerBoot ?? ""
        return !recorded.isEmpty && !boot.isEmpty && recorded != boot
    }

    /// `keptDisplayReadLit` names the display entry as it reads now.
    var keptDisplayReadLitHolds: Bool {
        keptDisplayReadLit != nil && displayRestoreRefused && savedDisplayBrightness == keptDisplayReadLit
    }

    /// Before each journal write: `keptDisplayReadLit` goes with the entry
    /// it was read for.
    mutating func dropKeptDisplayReadLitUnlessKept() {
        if !keptDisplayReadLitHolds { keptDisplayReadLit = nil }
    }

    /// Before each journal write: a display entry kept after a refused
    /// restore is recorded as one our Low Power Mode was on over while
    /// `ours` (the mode is ours in this boot, or was or may have been in
    /// this run), and a record that is not about the entry as it reads
    /// now, in boot `boot`, is dropped, unless `lowPowerSetByUs` is still
    /// set: then the record keeps its earlier boot, the sign that the
    /// claim is from before the restart (`lowPowerClaimFromEarlierBoot`),
    /// and goes with the claim. A record with no boot session, which may
    /// be from this boot, is taken as this boot's, so it holds until the
    /// next restart and no longer.
    mutating func noteLowPowerOverKeptDisplay(ours: Bool, boot: String) {
        if ours, displayRestoreRefused, let kept = savedDisplayBrightness {
            keptDisplayUnderLowPower = kept
            keptDisplayUnderLowPowerBoot = boot
        } else if lowPowerClaimFromEarlierBoot(boot: boot) {
            // Kept as it is, earlier boot and all, while the claim stays.
        } else if !keptDisplayReadUnderLowPower(inBoot: boot) {
            keptDisplayUnderLowPower = nil
            keptDisplayUnderLowPowerBoot = nil
        } else if (keptDisplayUnderLowPowerBoot ?? "").isEmpty {
            keptDisplayUnderLowPowerBoot = boot
        }
    }

    /// The undo entries alone: the state without
    /// `displayRestoredUnderLowPower`, a write owed after the mode rather
    /// than something to undo, `keptDisplayUnderLowPower` or
    /// `keptDisplayReadLit`. Two states with equal entries owe the same
    /// undos.
    var undoEntries: RuntimeState {
        var entries = self
        entries.displayRestoredUnderLowPower = nil
        entries.keptDisplayUnderLowPower = nil
        entries.keptDisplayUnderLowPowerBoot = nil
        entries.keptDisplayReadLit = nil
        return entries
    }

    /// True when at least one entry still needs undoing.
    var isDirty: Bool {
        sleepDisabledByUs || lowPowerSetByUs || hasLidActions || !appNapOverrides.isEmpty
    }

    /// True when a lid close left something to undo on lid open: freezes,
    /// saved audio, saved display or keyboard brightness
    /// other than one kept after a refused restore.
    var hasLidActions: Bool {
        !frozenProcesses.isEmpty
            || !savedAudioOutputs.isEmpty || savedOutputVolume != nil || savedMuted != nil
            || (savedDisplayBrightness != nil && !displayRestoreRefused)
            || (savedKeyboardBrightness != nil && !keyboardRestoreRefused)
    }

    /// `isDirty` with the saved audio of these output devices left out. A
    /// device that is not connected does not hold up the end of a session:
    /// its entry stays for when it reconnects.
    func isDirty(leavingOutAudioOf devices: Set<String>) -> Bool {
        var rest = self
        rest.savedAudioOutputs.removeAll { devices.contains($0.deviceUID) }
        return rest.isDirty
    }

    /// `isDirty` with every saved output volume, display brightness and
    /// keyboard backlight left out: the recovery agent keeps those but only
    /// the app can restore them (CoreAudio, private frameworks).
    var isDirtyApartFromAppOnlyEntries: Bool {
        var rest = self
        rest.savedAudioOutputs = []
        rest.savedOutputVolume = nil
        rest.savedMuted = nil
        rest.savedDisplayBrightness = nil
        rest.savedKeyboardBrightness = nil
        return rest.isDirty
    }

    static let recoveryFields = Set(CodingKeys.allCases.map(\.stringValue))
    private enum CodingKeys: String, CodingKey, CaseIterable {
        case sleepDisabledByUs, sleepRestorePendingVerification, lowPowerSetByUs, frozenProcesses, frozenPids
        case lidSessionID, lidClosedByDisplayLoss
        case savedAudioOutputs, savedOutputVolume, savedMuted
        case savedDisplayBrightness, savedKeyboardBrightness, displayRestoredUnderLowPower
        case displayRestoreRefused, keyboardRestoreRefused
        case keptDisplayUnderLowPower, keptDisplayUnderLowPowerBoot, keptDisplayReadLit
        case appNapOverrides
    }

    // Tolerate missing keys so a state.json written by an older build, or by
    // backstop.sh, still decodes.
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sleepDisabledByUs = try c.decodeIfPresent(Bool.self, forKey: .sleepDisabledByUs) ?? false
        let pending = try c.decodeIfPresent(Bool.self, forKey: .sleepRestorePendingVerification) ?? false
        sleepRestorePendingVerification = sleepDisabledByUs && pending
        lidSessionID = try c.decodeIfPresent(String.self, forKey: .lidSessionID)
        lidClosedByDisplayLoss = try c.decodeIfPresent(Bool.self, forKey: .lidClosedByDisplayLoss)
        lowPowerSetByUs = try c.decodeIfPresent(Bool.self, forKey: .lowPowerSetByUs) ?? false
        frozenProcesses = try c.decodeIfPresent([FrozenProcess].self, forKey: .frozenProcesses) ?? []
        // Legacy list from an older build: pids without identity.
        let legacy = try c.decodeIfPresent([Int32].self, forKey: .frozenPids) ?? []
        let known = Set(frozenProcesses.map(\.pid))
        for pid in legacy where !known.contains(pid) {
            frozenProcesses.append(FrozenProcess(pid: pid, identity: nil))
        }
        savedAudioOutputs = try c.decodeIfPresent([SavedAudioOutput].self, forKey: .savedAudioOutputs) ?? []
        savedOutputVolume = try c.decodeIfPresent(Float.self, forKey: .savedOutputVolume)
        savedMuted = try c.decodeIfPresent(Bool.self, forKey: .savedMuted)
        savedDisplayBrightness = try c.decodeIfPresent(Float.self, forKey: .savedDisplayBrightness)
        savedKeyboardBrightness = try c.decodeIfPresent(Float.self, forKey: .savedKeyboardBrightness)
        displayRestoredUnderLowPower = try c.decodeIfPresent(Float.self, forKey: .displayRestoredUnderLowPower)
        displayRestoreRefused = try c.decodeIfPresent(Bool.self, forKey: .displayRestoreRefused) ?? false
        keyboardRestoreRefused = try c.decodeIfPresent(Bool.self, forKey: .keyboardRestoreRefused) ?? false
        keptDisplayUnderLowPower = try c.decodeIfPresent(Float.self, forKey: .keptDisplayUnderLowPower)
        keptDisplayUnderLowPowerBoot = try c.decodeIfPresent(String.self, forKey: .keptDisplayUnderLowPowerBoot)
        keptDisplayReadLit = try c.decodeIfPresent(Float.self, forKey: .keptDisplayReadLit)
        appNapOverrides = try c.decodeIfPresent([AppNapOverride].self, forKey: .appNapOverrides) ?? []
    }

    /// `frozenPids` is read for migration only and never written again, so
    /// an older backstop.sh can no longer SIGCONT an unverified pid from it.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sleepDisabledByUs, forKey: .sleepDisabledByUs)
        try c.encodeIfPresent(lidSessionID, forKey: .lidSessionID)
        try c.encodeIfPresent(lidClosedByDisplayLoss, forKey: .lidClosedByDisplayLoss)
        if sleepDisabledByUs && sleepRestorePendingVerification {
            try c.encode(true, forKey: .sleepRestorePendingVerification)
        }
        try c.encode(lowPowerSetByUs, forKey: .lowPowerSetByUs)
        try c.encode(frozenProcesses, forKey: .frozenProcesses)
        try c.encode(savedAudioOutputs, forKey: .savedAudioOutputs)
        try c.encodeIfPresent(savedOutputVolume, forKey: .savedOutputVolume)
        try c.encodeIfPresent(savedMuted, forKey: .savedMuted)
        try c.encodeIfPresent(savedDisplayBrightness, forKey: .savedDisplayBrightness)
        try c.encodeIfPresent(savedKeyboardBrightness, forKey: .savedKeyboardBrightness)
        try c.encodeIfPresent(displayRestoredUnderLowPower, forKey: .displayRestoredUnderLowPower)
        // Written only while set, so a journal without a refusal reads the
        // same to backstop.sh and uninstall.sh as before the flags existed.
        if displayRestoreRefused { try c.encode(true, forKey: .displayRestoreRefused) }
        if keyboardRestoreRefused { try c.encode(true, forKey: .keyboardRestoreRefused) }
        try c.encodeIfPresent(keptDisplayUnderLowPower, forKey: .keptDisplayUnderLowPower)
        try c.encodeIfPresent(keptDisplayUnderLowPowerBoot, forKey: .keptDisplayUnderLowPowerBoot)
        try c.encodeIfPresent(keptDisplayReadLit, forKey: .keptDisplayReadLit)
        try c.encode(appNapOverrides, forKey: .appNapOverrides)
    }
}

/// Shared by Store and the isolated test gate that loads this model alone.
enum RecoveryJSON {
    static let entryFields = [
        "frozenProcesses": FrozenProcess.recoveryFields,
        "appNapOverrides": AppNapOverride.recoveryFields,
        "savedAudioOutputs": SavedAudioOutput.recoveryFields
    ]

    /// JSONDecoder keeps the first occurrence, plutil keeps the last. Walk
    /// the decoded object once, with a separate key set for each journal entry.
    /// Escaped names are compared as decoded strings. Neither diagnostics
    /// nor the seen set ever contain unknown fields or user data.
    static func checkKeys(_ data: Data, fields: Set<String>) throws {
        func invalid() -> DecodingError {
            .dataCorrupted(.init(codingPath: [], debugDescription: "ambiguous recovery object"))
        }
        let bytes = Array(data)
        func whitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d
        }
        // Like the shell readers, require an ordinary UTF-8 JSON object.
        guard bytes.first(where: { !whitespace($0) }) == UInt8(ascii: "{"),
              !bytes.contains(0) else { throw invalid() }
        var seen = Set<String>()
        var entrySeen = Set<String>()
        var entryKeys: Set<String>?
        var depth = 0
        var i = 0
        while i < bytes.count {
            let start = i
            let byte = bytes[i]
            i += 1
            switch byte {
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
                if depth == 3 { entrySeen.removeAll(keepingCapacity: true) }
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            case UInt8(ascii: "\""):
                var escaped = false
                while i < bytes.count && bytes[i] != UInt8(ascii: "\"") {
                    if bytes[i] == UInt8(ascii: "\\") { escaped = true; i += 1 }
                    i += 1
                }
                guard i < bytes.count else { throw invalid() }
                i += 1
                guard depth == 1 || (depth == 3 && entryKeys != nil) else { continue }
                let end = i
                while i < bytes.count && whitespace(bytes[i]) { i += 1 }
                guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { continue }
                let key = escaped
                    ? try JSONDecoder().decode(String.self, from: Data(bytes[start..<end]))
                    : String(decoding: bytes[(start + 1)..<(end - 1)], as: UTF8.self)
                if depth == 1 {
                    entryKeys = fields.contains(key) ? entryFields[key] : nil
                    if fields.contains(key), !seen.insert(key).inserted { throw invalid() }
                } else if entryKeys?.contains(key) == true, !entrySeen.insert(key).inserted {
                    throw invalid()
                }
            default: break
            }
        }
    }
}
